import MetalKit
import SwiftUI

struct CanvasConfiguration: Equatable {
  let rendering: Bool
  let connected: Bool
  let desktopDescription: String
  let menuOpen: Bool
  let touchMode: DesktopTouchMode
  let showKeyboard: Bool
  let fitGeneration: Int
  let resizeToWindow: Bool
  let canResize: Bool
  let displayZoom: CGFloat
  var onExternalDisplay = false
}

extension CanvasConfiguration {
  @MainActor init(session: SessionModel) {
    rendering = session.viewerVisible && session.status == .connected
    connected = rendering && session.desktopReady
    desktopDescription = session.display.desktopAccessibilityValue
    menuOpen = session.controlsVisible
    touchMode = session.desktopTouchMode
    showKeyboard = session.showKeyboard
    fitGeneration = session.display.fitGeneration
    resizeToWindow = session.display.resizeToWindow
    canResize = session.display.canResize
    displayZoom = session.display.displayZoom
    onExternalDisplay = session.externalDisplay.surface != nil
  }
}

struct DesktopCanvas: UIViewControllerRepresentable {
  let session: SessionModel
  let configuration: CanvasConfiguration
  func makeUIViewController(context: Context) -> CanvasController {
    CanvasController(session: session, configuration: configuration)
  }
  func updateUIViewController(_ controller: CanvasController, context: Context) {
    controller.canvas.update(configuration: configuration)
  }
}

/// UIKit can publish the new hinge and keyboard before it changes the view bounds.
final class CanvasController: UIViewController {
  let canvas: CanvasContainer

  init(session: SessionModel, configuration: CanvasConfiguration) {
    canvas = CanvasContainer(session: session, configuration: configuration)
    super.init(nibName: nil, bundle: nil)
    session.externalDisplay.register(with: self)
  }

  required init?(coder: NSCoder) { nil }
  override func loadView() { view = canvas }

  override func viewWillTransition(
    to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator
  ) {
    let transition = canvas.beginTransition(to: size)
    super.viewWillTransition(to: size, with: coordinator)
    let registered = coordinator.animate(
      alongsideTransition: { [weak canvas] _ in
        canvas?.layoutDestination(transition)
      },
      completion: { [weak canvas] _ in
        canvas?.finishTransition(transition)
      })
    if !registered { canvas.finishTransition(transition) }
  }
}

@MainActor
final class CanvasContainer: UIView {
  private let desktop = DesktopSurface()
  private let input = InputSurface()
  private let trackpad = InputSurface()
  private let banner = InputModeBanner()
  private let externalHint = UILabel()
  /// The view that shows the desktop, on the phone or on a connected display.
  private weak var shownSurface: DesktopSurface?
  private lazy var fileDrop = FileDropTarget(session: session) { [weak self] in
    self?.input.target
  }
  private let keyboard = DesktopKeyboard()
  private lazy var arrows = KeyboardArrows(session: session) { [weak self] symbol in
    self?.typed()
    self?.session.sendKeystroke(symbol)
  }
  private var laptopMode: LaptopInputMode?
  private var transition = CanvasTransition()
  private var settling: Task<Void, Never>?
  private var lift = DesktopLift()
  private var typing = TypingFollow()
  private lazy var typingPan = SmoothPan { [weak self] step in
    self?.pan(by: step)
    self?.moveDesktop()
  }
  /// The window without the trackpad. The docked keyboard can cover its bottom.
  private var desktopPane = CGRect.zero
  private let session: SessionModel
  private var configuration: CanvasConfiguration
  private var renderer: DesktopRenderer?
  private var fitGeneration = 0
  private var focusUpdate: Task<Void, Never>?
  private struct KeyboardAnimation {
    let endTime: TimeInterval
    let options: UIView.AnimationOptions
  }
  private var keyboardAnimation: KeyboardAnimation?

  init(session: SessionModel, configuration: CanvasConfiguration) {
    self.session = session
    self.configuration = configuration
    super.init(frame: .zero)
    clipsToBounds = true
    desktop.isHidden = !configuration.rendering
    input.isHidden = !configuration.connected
    backgroundColor = .clear
    // iOS replaces it with the Picture in Picture window when the app is hidden.
    addSubview(session.pictureInPicture.view)
    addSubview(desktop)
    addSubview(input)
    addSubview(trackpad)
    addSubview(banner)
    addSubview(keyboard)
    keyboard.session = session
    keyboard.typed = { [weak self] in self?.typed() }
    addInteraction(
      UIHingeInteraction { [weak self] _, update in
        self?.hingeChanged(closed: update.hinge.map { $0.status == .closed })
      })
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardWillMove(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    // The docked keyboard moves the desktop without changing this container's
    // bounds. Follow the keyboard's layout pass.
    keyboard.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      keyboard.leadingAnchor.constraint(equalTo: keyboardLayoutGuide.leadingAnchor),
      keyboard.trailingAnchor.constraint(equalTo: keyboardLayoutGuide.trailingAnchor),
      keyboard.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
      keyboard.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.bottomAnchor),
    ])
    trackpad.accessibilityIdentifier = "remote-trackpad"
    trackpad.backgroundColor = .secondarySystemBackground
    trackpad.mode = .separateTrackpad
    externalHint.text = String(localized: "The Mac is on the connected display.")
    externalHint.font = .preferredFont(forTextStyle: .footnote)
    externalHint.adjustsFontForContentSizeCategory = true
    externalHint.textColor = .secondaryLabel
    externalHint.textAlignment = .center
    externalHint.numberOfLines = 0
    trackpad.addSubview(externalHint)
    session.externalDisplay.layoutChanged = { [weak self] in self?.setNeedsLayout() }
    input.mode = configuration.touchMode == .trackpad ? .desktopTrackpad : .direct
    input.accessibilityIdentifier = "remote-input-surface"
    input.accessibilityValue = configuration.desktopDescription
    input.session = session
    trackpad.session = session
    input.addInteraction(UIDropInteraction(delegate: fileDrop))
    input.visibleArea = { [weak self] in
      guard let self else { return .zero }
      return CGRect(
        x: 0, y: lift.offset, width: desktopPane.width, height: lift.visibleHeight)
    }
    input.touchModeSwitched = { [weak self] mode in
      guard let self else { return }
      banner.show(
        mode,
        in: CGRect(
          x: desktopPane.minX, y: desktopPane.minY, width: desktopPane.width,
          height: lift.visibleHeight))
    }
    for surface in [input, trackpad] {
      surface.pointerMoved = { [weak self] in self?.revealPointer() }
      surface.pointerInWindow = { [weak self] in
        guard let self, session.externalDisplay.surface == nil, let pointerFrame
        else { return nil }
        return input.convert(pointerFrame.origin, to: nil)
      }
      surface.panned = { [weak self] translation in
        self?.typingPan.stop()
        self?.pan(by: translation)
        self?.moveDesktop()
      }
    }
    do {
      let renderer = try session.attachCanvas(self, view: desktop)
      self.renderer = renderer
      shownSurface = desktop
      fitGeneration = configuration.fitGeneration
      #if REMOTE_MEASUREMENT
        if ClickLatency.enabled {
          renderer.latency.report = { [weak input] result in input?.accessibilityValue = result }
        }
        if ProcessInfo.processInfo.arguments.contains("--measure-first-presentation") {
          renderer.latency.firstMarker = { [weak input] point in input?.measureFirstClick(at: point)
          }
        }
      #endif
      renderer.textChanged = { [weak self] change in
        self?.followTyping(change, at: CACurrentMediaTime())
      }
      input.renderer = renderer
      trackpad.renderer = renderer
    } catch {
      let label = UILabel()
      label.text = SessionFailure(error).message
      label.textColor = .white
      label.numberOfLines = 0
      label.translatesAutoresizingMaskIntoConstraints = false
      addSubview(label)
      NSLayoutConstraint.activate([
        label.centerXAnchor.constraint(equalTo: centerXAnchor),
        label.centerYAnchor.constraint(equalTo: centerYAnchor),
        label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
      ])
    }
  }

  required init?(coder: NSCoder) { nil }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    // Folding can move this canvas between windows mid-transition. Keep the
    // coordinator and the last confirmed keyboard until the new layout arrives.
    if window == nil {
      transition.detach()
      keyboardAnimation = nil
      typingPan.stop()
    }
    renderer?.setActive(window != nil && configuration.rendering)
    scheduleFocusUpdate()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let division = reservedRegions(kind: .division).first?.frame
    guard window != nil, transition.hasDestination, CanvasLayout.accepts(division, in: bounds)
    else { return }
    let regions = CanvasLayout.regions(in: bounds, division: division)
    let lower = regions.trackpad.flatMap { $0.minY >= regions.desktop.maxY ? $0 : nil }
    if lower != nil, configuration.connected {
      if laptopMode == nil { setLaptopMode(session.laptopInput ?? .keyboard) }
    } else {
      if lower == nil, session.viewerVisible, !bounds.isEmpty, renderer != nil {
        session.laptopInput = nil
      }
      if laptopMode != nil { setLaptopMode(nil) }
    }
    let keyboardFrame = session.showKeyboard && lower == nil ? dockedKeyboard : nil
    let visible = visibleDesktop(regions.desktop, keyboard: keyboardFrame)
    let showArrows =
      visible.height < regions.desktop.height
      && (keyboardFrame?.minY ?? visible.maxY) - visible.maxY >= KeyboardArrows.height
    let external = session.externalDisplay.surface
    showDesktop(on: external ?? desktop)
    if external == nil {
      trackpad.isHidden =
        !configuration.connected || regions.trackpad == nil || laptopMode == .keyboard
      if let region = regions.trackpad { trackpad.frame = region }
    } else {
      // The whole phone is the trackpad, except for the keyboard.
      trackpad.isHidden = !configuration.connected
      trackpad.frame =
        laptopMode == .keyboard ? regions.desktop : keyboardFrame == nil ? bounds : visible
    }
    if trackpad.isHidden { trackpad.endPointerMotion() }
    placeExternalHint(shown: external != nil)
    if let external {
      guard !external.bounds.isEmpty, !trackpad.bounds.isEmpty else { return }
      updatePane(size: external.bounds.size, on: external)
      desktopPane = external.bounds
      // A small trackpad has to cross a large display.
      trackpad.pointerGain = min(2, max(1, external.bounds.width / trackpad.bounds.width))
      lift.layout(pane: desktopPane.size, visibleHeight: desktopPane.height, pointer: 0)
      addArrows(above: visible, from: regions.desktop.maxY, shown: showArrows)
      if showArrows { arrows.frame.origin.y = visible.maxY }
      return
    }
    trackpad.pointerGain = 1
    // Opening the keyboard never changes the pane, so the Mac keeps its display.
    updatePane(size: regions.desktop.size, on: self)
    desktopPane = regions.desktop
    if lift.layout(
      pane: desktopPane.size, visibleHeight: visible.height, pointer: pointerFrame?.midY ?? 0),
      let pointerFrame
    {
      reveal(pointerFrame)
    }
    input.coveredByKeyboard = lift.hiddenHeight > 0
    placeDesktop(above: visible, showArrows: showArrows)
  }

  /// UIKit reports the bottom safe area when no keyboard is docked.
  private var dockedKeyboard: CGRect? {
    let guide = keyboardLayoutGuide.layoutFrame
    return guide.height > safeAreaInsets.bottom + 1 ? guide : nil
  }

  private var desktopFrame: CGRect { desktopPane.offsetBy(dx: 0, dy: -lift.offset) }

  /// The Mac pointer in the pane's coordinates, before any slide.
  private var pointerFrame: CGRect? {
    guard let viewport = renderer?.viewport else { return nil }
    let rect = viewport.desktopRect
    let pointer = session.pointer.position(in: viewport)
    return CGRect(
      x: rect.minX + pointer.x * viewport.pointScale,
      y: rect.minY + pointer.y * viewport.pointScale, width: 0, height: 0)
  }

  /// Keep the pointer on screen and above the keyboard while a finger moves it.
  private func revealPointer() {
    guard let pointerFrame else { return }
    typingPan.stop()
    reveal(pointerFrame)
    moveDesktop()
  }

  func typed() {
    typing.pressed()
    renderer?.expectTyping()
  }

  /// Show the edited text once it has left the view. It can be far from the pointer.
  func followTyping(_ change: DesktopChange, at time: TimeInterval) {
    guard keyboard.isFirstResponder, let rect = renderer?.viewport.desktopRect, !rect.isEmpty
    else { return }
    let visible = CGRect(x: 0, y: lift.offset, width: desktopPane.width, height: lift.visibleHeight)
    let area = visible.insetBy(
      dx: TypingFollow.edge(visible.width), dy: TypingFollow.edge(visible.height))
    let fraction = CGRect(
      x: (area.minX - rect.minX) / rect.width, y: (area.minY - rect.minY) / rect.height,
      width: area.width / rect.width, height: area.height / rect.height)
    guard let line = typing.lineToShow(change, visible: fraction, at: time) else { return }
    typingPan.move(
      by: TypingFollow.translation(
        toShow: CGRect(
          x: rect.minX + line.minX * rect.width, y: rect.minY + line.minY * rect.height,
          width: line.width * rect.width, height: line.height * rect.height),
        in: visible))
  }

  /// Move by the shortest distance that shows this part of the pane.
  private func reveal(_ frame: CGRect) {
    func distance(_ low: CGFloat, _ high: CGFloat, _ length: CGFloat) -> CGFloat {
      let margin = min(DesktopLift.margin, length / 4)
      if high > length - margin { return length - margin - high }
      return low < margin ? min(margin - low, length - margin - high) : 0
    }
    pan(
      by: CGPoint(
        x: distance(frame.minX, frame.maxX, desktopPane.width),
        y: distance(frame.minY - lift.offset, frame.maxY - lift.offset, lift.visibleHeight)))
  }

  /// Upward, pan a magnified picture first, then the part behind the keyboard.
  /// The way back runs in reverse.
  private func pan(by translation: CGPoint) {
    guard let renderer else { return }
    var rest = translation
    if rest.y > 0 {
      let offset = lift.offset
      lift.pan(by: rest.y)
      rest.y -= offset - lift.offset
    }
    let start = renderer.viewport.desktopRect.minY
    renderer.viewport.pan(by: rest)
    if rest.y < 0 { lift.pan(by: rest.y - (renderer.viewport.desktopRect.minY - start)) }
  }

  /// Moves the picture to a connected display and back.
  private func showDesktop(on surface: DesktopSurface) {
    guard let renderer, shownSurface !== surface else { return }
    shownSurface = surface
    renderer.attach(to: surface)
    renderer.setActive(window != nil && configuration.rendering)
    updateVisibility()
  }

  private func updateVisibility() {
    let external = session.externalDisplay.surface != nil
    desktop.isHidden = !configuration.rendering || external
    input.isHidden = !configuration.connected || external
  }

  private func placeExternalHint(shown: Bool) {
    externalHint.isHidden = !shown
    guard shown else { return }
    let area = trackpad.bounds.insetBy(dx: 40, dy: 24)
    let height = externalHint.sizeThatFits(CGSize(width: area.width, height: .infinity)).height
    externalHint.frame = CGRect(
      x: area.minX, y: area.midY - height / 2, width: area.width, height: height)
  }

  private func moveDesktop() {
    guard session.externalDisplay.surface == nil else { return }
    guard desktop.frame != desktopFrame else { return }
    desktop.frame = desktopFrame
    session.pictureInPicture.view.frame = desktopFrame
    input.frame = desktopFrame
  }

  private func addArrows(above visible: CGRect, from start: CGFloat, shown: Bool) {
    if shown, arrows.superview == nil {
      // The first keyboard frame begins below the visible desktop. Giving
      // UIKit a real starting frame avoids flying in from the origin.
      UIView.performWithoutAnimation {
        arrows.frame = CGRect(
          x: visible.minX, y: start, width: visible.width, height: KeyboardArrows.height)
        addSubview(arrows)
        arrows.layoutIfNeeded()
      }
    }
    if !shown { arrows.removeFromSuperview() }
  }

  private func placeDesktop(above visible: CGRect, showArrows: Bool) {
    let frame = desktopFrame
    addArrows(above: visible, from: desktopPane.maxY, shown: showArrows)
    let layout = {
      if showArrows {
        self.arrows.frame = CGRect(
          x: visible.minX, y: visible.maxY, width: visible.width, height: KeyboardArrows.height)
      }
      self.desktop.frame = frame
      self.session.pictureInPicture.view.frame = frame
      self.input.frame = frame
      // Commit both bounds in the same UIKit transaction, including a reversal.
      self.desktop.layoutIfNeeded()
    }
    let moves = frame != desktop.frame || showArrows && arrows.frame.minY != visible.maxY
    guard moves, frame.size == desktop.frame.size,
      UIView.inheritedAnimationDuration == 0, !UIAccessibility.isReduceMotionEnabled,
      let animation = keyboardAnimation, animation.endTime > CACurrentMediaTime()
    else {
      layout()
      return
    }
    UIView.animate(
      withDuration: max(0, animation.endTime - CACurrentMediaTime()), delay: 0,
      options: animation.options, animations: layout)
  }

  private func visibleDesktop(_ pane: CGRect, keyboard: CGRect?) -> CGRect {
    guard let keyboard,
      keyboard.minY > pane.minY, keyboard.intersects(pane)
    else { return pane }
    let available = keyboard.minY - pane.minY
    let height = available > KeyboardArrows.height ? available - KeyboardArrows.height : available
    return CGRect(origin: pane.origin, size: CGSize(width: pane.width, height: height))
  }

  func hingeChanged(closed: Bool?) {
    transition.hingeChanged(closed: closed)
    if !transition.hasDestination {
      session.display.beginLayoutChange()
      if settling == nil { limitTransition() }
    }
    setNeedsLayout()
  }

  /// A phone folded while the app is hidden can report its hinge after the
  /// window already has its new size. That fold has no transition to wait for.
  func visibilityChanged() {
    transition.detach()
    setNeedsLayout()
  }

  /// The Mac gets no display request while a layout is pending. Without a limit,
  /// a fold that never resizes this window would keep a new session from opening.
  private func limitTransition() {
    settling?.cancel()
    settling = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
      guard let self else { return }
      settling = nil
      guard !transition.hasDestination else { return }
      transition.settle()
      setNeedsLayout()
    }
  }

  func beginTransition(to size: CGSize) -> UUID {
    keyboardAnimation = nil
    session.display.beginLayoutChange()
    limitTransition()
    return transition.begin(to: size)
  }

  func layoutDestination(_ id: UUID) {
    transition.layout(id, bounds: bounds.size)
    setNeedsLayout()
    layoutIfNeeded()
  }

  func finishTransition(_ id: UUID) {
    transition.finish(id)
    setNeedsLayout()
  }

  @objc private func keyboardWillMove(_ notification: Notification) {
    guard let screen = notification.object as? UIScreen, screen === window?.windowScene?.screen,
      let info = notification.userInfo,
      let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval,
      let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt
    else { return }
    // The guide remains the source of geometry. Use only the system's timing
    // when its layout pass arrives outside the keyboard animation transaction.
    keyboardAnimation = KeyboardAnimation(
      endTime: CACurrentMediaTime() + duration,
      options: [.beginFromCurrentState, .allowUserInteraction, .init(rawValue: curve << 16)])
  }

  func setLaptopMode(_ mode: LaptopInputMode?) {
    guard laptopMode != mode else { return }
    laptopMode = mode
    if let mode { session.laptopInput = mode }
    for surface in [input, trackpad] { surface.inLaptopPosture = mode != nil }
    setNeedsLayout()
    scheduleFocusUpdate()
  }

  func toggleKeyboard() {
    if let laptopMode {
      setLaptopMode(laptopMode == .keyboard ? .trackpad : .keyboard)
    } else {
      session.showKeyboard.toggle()
      setNeedsLayout()
      // This action runs on the main actor outside a representable update.
      // Start the keyboard transition in the tap that requested it.
      if session.showKeyboard {
        keyboard.becomeFirstResponder()
      } else {
        input.becomeFirstResponder()
      }
    }
  }

  func update(configuration: CanvasConfiguration) {
    let focusChanged =
      configuration.connected != self.configuration.connected
      || configuration.showKeyboard != self.configuration.showKeyboard
      || configuration.menuOpen != self.configuration.menuOpen
    if self.configuration.desktopDescription != configuration.desktopDescription {
      #if REMOTE_MEASUREMENT
        if !ClickLatency.enabled { input.accessibilityValue = configuration.desktopDescription }
      #else
        input.accessibilityValue = configuration.desktopDescription
      #endif
      // The same pointer can be at another height on a resized desktop.
      revealPointer()
    }
    if configuration.touchMode != self.configuration.touchMode {
      input.mode = configuration.touchMode == .trackpad ? .desktopTrackpad : .direct
    }
    if configuration.menuOpen && !self.configuration.menuOpen && keyboard.isFirstResponder {
      keyboard.releasePressedKeys()
    }
    self.configuration = configuration
    updateVisibility()
    setNeedsLayout()
    renderer?.setActive(window != nil && configuration.rendering)
    if focusChanged { scheduleFocusUpdate() }
  }

  private func updatePane(size: CGSize, on view: UIView) {
    let headroom = view.window?.windowScene?.screen.potentialEDRHeadroom ?? 1
    guard let renderer,
      let current = DesktopPane(
        size: size, nativeScale: view.traitCollection.displayScale,
        singleHEVCPicture: session.usesMacMedia, showsHDR: headroom > 1)
    else { return }
    if fitGeneration != configuration.fitGeneration {
      renderer.viewport.fit()
      fitGeneration = configuration.fitGeneration
    }
    session.display.layout(current)
  }

  // UIKit focus changes can re-enter SwiftUI. Run them after the current
  // representable update and coalesce superseded connection or keyboard states.
  private func scheduleFocusUpdate() {
    focusUpdate?.cancel()
    guard window != nil, renderer != nil else { return }
    focusUpdate = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled, self.window != nil else { return }
      self.updateFocus()
    }
  }

  private func updateFocus() {
    if !configuration.connected {
      releaseFocus()
    } else if configuration.menuOpen && laptopMode != nil {
      // The laptop drawer uses the lower pane occupied by the keyboard.
      releaseFocus()
    } else if configuration.menuOpen {
      // Preserve the docked keyboard and its desktop mode while the drawer is open.
      if input.isFirstResponder { _ = input.resignFirstResponder() }
    } else if laptopMode.map({ $0 == .keyboard }) ?? configuration.showKeyboard {
      if !keyboard.isFirstResponder { keyboard.becomeFirstResponder() }
    } else if !input.isFirstResponder {
      input.becomeFirstResponder()
    }
  }

  func detachCanvas() {
    focusUpdate?.cancel()
    isUserInteractionEnabled = false
    input.endPointerMotion()
    input.renderer = nil
    trackpad.endPointerMotion()
    trackpad.renderer = nil
    renderer = nil
  }

  func releaseFocus() {
    if keyboard.isFirstResponder { _ = keyboard.resignFirstResponder() }
    if input.isFirstResponder { _ = input.resignFirstResponder() }
  }

}

enum LaptopInputMode: Int {
  case keyboard, trackpad
}

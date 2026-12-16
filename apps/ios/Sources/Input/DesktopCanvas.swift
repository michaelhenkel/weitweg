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
  private let keyboard = DesktopKeyboard()
  private lazy var arrows = KeyboardArrows { [weak session] symbol in
    session?.sendKeystroke(symbol)
  }
  private var laptopMode: LaptopInputMode?
  private var transition = CanvasTransition()
  private var lift = DesktopLift()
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
    addSubview(desktop)
    addSubview(input)
    addSubview(trackpad)
    addSubview(keyboard)
    keyboard.session = session
    addInteraction(
      UIHingeInteraction { [weak self] _, update in
        guard let self else { return }
        transition.hingeChanged(closed: update.hinge.map { $0.status == .closed })
        if !transition.hasDestination { session.display.beginLayoutChange() }
        setNeedsLayout()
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
    input.mode = configuration.touchMode == .trackpad ? .desktopTrackpad : .direct
    input.accessibilityIdentifier = "remote-input-surface"
    input.accessibilityValue = configuration.desktopDescription
    input.session = session
    trackpad.session = session
    for surface in [input, trackpad] {
      surface.pointerMoved = { [weak self] in self?.revealPointer() }
      surface.panned = { [weak self] translation in self?.pan(by: translation) }
    }
    do {
      let renderer = try session.attachCanvas(self, view: desktop)
      self.renderer = renderer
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
    trackpad.isHidden =
      !configuration.connected || regions.trackpad == nil || laptopMode == .keyboard
    if trackpad.isHidden { trackpad.endPointerMotion() }
    if let region = regions.trackpad { trackpad.frame = region }
    // Opening the keyboard never changes the pane, so the Mac keeps its display.
    update(size: regions.desktop.size)
    desktopPane = regions.desktop
    lift.layout(
      pane: desktopPane.size, visibleHeight: visible.height, pointer: pointerHeight ?? 0)
    placeDesktop(above: visible, showArrows: showArrows)
  }

  /// UIKit reports the bottom safe area when no keyboard is docked.
  private var dockedKeyboard: CGRect? {
    let guide = keyboardLayoutGuide.layoutFrame
    return guide.height > safeAreaInsets.bottom + 1 ? guide : nil
  }

  private var desktopFrame: CGRect { desktopPane.offsetBy(dx: 0, dy: -lift.offset) }

  private var pointerHeight: CGFloat? {
    guard let viewport = renderer?.inputViewport else { return nil }
    let pointer = session.pointer.position(in: viewport)
    return viewport.desktopRect.minY + pointer.y * viewport.pointScale
  }

  /// Keep the pointer above the keyboard while a finger moves it.
  private func revealPointer() {
    guard let pointerHeight else { return }
    lift.reveal(pointerHeight)
    moveDesktop()
  }

  /// Pan a magnified picture first, then the part behind the keyboard.
  private func pan(by translation: CGPoint) {
    guard let renderer else { return }
    let start = renderer.viewport.desktopRect.minY
    renderer.viewport.pan(by: translation)
    lift.pan(by: translation.y - (renderer.viewport.desktopRect.minY - start))
    moveDesktop()
  }

  private func moveDesktop() {
    guard desktop.frame != desktopFrame else { return }
    desktop.frame = desktopFrame
    input.frame = desktopFrame
  }

  private func placeDesktop(above visible: CGRect, showArrows: Bool) {
    let frame = desktopFrame
    if showArrows, arrows.superview == nil {
      // The first keyboard frame begins below the visible desktop. Giving
      // UIKit a real starting frame avoids flying in from the origin.
      UIView.performWithoutAnimation {
        arrows.frame = CGRect(
          x: visible.minX, y: desktopPane.maxY, width: visible.width,
          height: KeyboardArrows.height)
        addSubview(arrows)
        arrows.layoutIfNeeded()
      }
    }
    if !showArrows { arrows.removeFromSuperview() }
    let layout = {
      if showArrows {
        self.arrows.frame = CGRect(
          x: visible.minX, y: visible.maxY, width: visible.width, height: KeyboardArrows.height)
      }
      self.desktop.frame = frame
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

  func beginTransition(to size: CGSize) -> UUID {
    keyboardAnimation = nil
    session.display.beginLayoutChange()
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
    desktop.isHidden = !configuration.rendering
    input.isHidden = !configuration.connected
    setNeedsLayout()
    renderer?.setActive(window != nil && configuration.rendering)
    if focusChanged { scheduleFocusUpdate() }
  }

  private func update(size: CGSize) {
    guard let renderer,
      let current = DesktopPane(
        size: size, nativeScale: traitCollection.displayScale,
        singleHEVCPicture: session.profile?.usesMacMedia == true)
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

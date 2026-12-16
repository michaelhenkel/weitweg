import GameController
import MetalKit
import SwiftUI

extension UIInterfaceOrientation {
  private var quarterTurns: Int? {
    switch self {
    case .portrait: 0
    case .landscapeRight: 1
    case .portraitUpsideDown: 2
    case .landscapeLeft: 3
    default: nil
    }
  }

  func rotation(to destination: UIInterfaceOrientation) -> CGAffineTransform {
    guard let from = quarterTurns, let to = destination.quarterTurns else { return .identity }
    switch (to - from + 4) % 4 {
    case 1: return CGAffineTransform(rotationAngle: .pi / 2)
    case 2: return CGAffineTransform(rotationAngle: .pi)
    case 3: return CGAffineTransform(rotationAngle: -.pi / 2)
    default: return .identity
    }
  }
}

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
    let transition = canvas.beginTransition(to: size, transform: coordinator.targetTransform)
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
  private var lastLayout: (size: CGSize, orientation: UIInterfaceOrientation)?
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
      self, selector: #selector(keyboardDidMove(_:)),
      name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardDidMove(_:)),
      name: UIResponder.keyboardDidShowNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardWillShow(_:)),
      name: UIResponder.keyboardWillShowNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(keyboardWillMove(_:)),
      name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    NotificationCenter.default.addObserver(
      self, selector: #selector(hardwareKeyboardConnected),
      name: .GCKeyboardDidConnect, object: nil)
    // A change to the docked keyboard can resize the visible desktop without
    // changing this container's bounds. Follow the keyboard's layout pass.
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
      lastLayout = nil
      desktop.rotation = nil
      transition.detach()
      keyboardAnimation = nil
    }
    renderer?.setActive(window != nil && configuration.rendering)
    scheduleFocusUpdate()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let division = reservedRegions(kind: .division).first?.frame
    guard let scene = window?.windowScene, transition.hasDestination,
      CanvasLayout.accepts(division, in: bounds)
    else { return }
    // A hosted controller can receive an identity transform even when its
    // scene turns. Compare only layouts admitted by the same window.
    let orientation = scene.effectiveGeometry.interfaceOrientation
    if let id = transition.active, desktop.rotation == nil, let lastLayout {
      desktop.rotation = DesktopRotation(
        id: id, from: lastLayout.size, to: bounds.size,
        transform: lastLayout.orientation.rotation(to: orientation))
    }
    if orientation != .unknown, !bounds.isEmpty { lastLayout = (bounds.size, orientation) }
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
    let keyboardExpected = session.showKeyboard && lower == nil
    let guide = keyboardLayoutGuide.layoutFrame
    let keyboardFrame = transition.keyboardFrame(
      expected: keyboardExpected, guide: guide, bounds: bounds,
      bottomInset: safeAreaInsets.bottom)
    let upper = desktopFrame(regions.desktop, keyboard: keyboardFrame)
    let keyboardConstrained = upper.height < regions.desktop.height
    let showArrows =
      keyboardConstrained
      && (keyboardFrame?.minY ?? upper.maxY) - upper.maxY >= KeyboardArrows.height
    trackpad.isHidden =
      !configuration.connected || regions.trackpad == nil || laptopMode == .keyboard
    if trackpad.isHidden { trackpad.endPointerMotion() }
    if let region = regions.trackpad { trackpad.frame = region }
    let ready = transition.canCommit(
      keyboardExpected: keyboardExpected, keyboardConstrained: keyboardConstrained,
      guide: guide, bounds: bounds, window: window.map { convert($0.bounds, from: $0) })
    if desktop.rotation != nil { desktop.targetPane = upper }
    update(size: upper.size, keyboardConstrained: keyboardConstrained, previewOnly: !ready)
    placeDesktop(in: upper, showArrows: showArrows)
  }

  private func placeDesktop(in frame: CGRect, showArrows: Bool) {
    if showArrows, arrows.superview == nil {
      // The first keyboard frame begins below the visible desktop. Giving
      // UIKit a real starting frame avoids flying in from the origin.
      UIView.performWithoutAnimation {
        let start = desktop.layer.presentation()?.frame ?? desktop.frame
        arrows.frame = CGRect(
          x: frame.minX, y: start.maxY, width: frame.width, height: KeyboardArrows.height)
        addSubview(arrows)
        arrows.layoutIfNeeded()
      }
    }
    if !showArrows { arrows.removeFromSuperview() }
    let layout = {
      if showArrows {
        self.arrows.frame = CGRect(
          x: frame.minX, y: frame.maxY, width: frame.width, height: KeyboardArrows.height)
      }
      self.desktop.frame = frame
      self.input.frame = frame
      // Commit both bounds in the same UIKit transaction, including a reversal.
      if self.desktop.rotation != nil { self.desktop.setNeedsLayout() }
      self.desktop.layoutIfNeeded()
    }
    guard frame != desktop.frame, frame.width == desktop.frame.width,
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

  private func desktopFrame(_ pane: CGRect, keyboard: CGRect?) -> CGRect {
    guard let keyboard,
      keyboard.minY > pane.minY, keyboard.intersects(pane)
    else { return pane }
    let available = keyboard.minY - pane.minY
    let height = available > KeyboardArrows.height ? available - KeyboardArrows.height : available
    return CGRect(origin: pane.origin, size: CGSize(width: pane.width, height: height))
  }

  func beginTransition(to size: CGSize, transform: CGAffineTransform) -> UUID {
    keyboardAnimation = nil
    session.display.beginLayoutChange()
    let id = transition.begin(to: size)
    desktop.targetPane = nil
    desktop.rotation = DesktopRotation(id: id, from: bounds.size, to: size, transform: transform)
    desktop.setNeedsLayout()
    return id
  }

  func layoutDestination(_ id: UUID) {
    transition.layout(id, bounds: bounds.size)
    setNeedsLayout()
    layoutIfNeeded()
  }

  func finishTransition(_ id: UUID) {
    if desktop.rotation?.id == id { desktop.rotation = nil }
    transition.finish(id)
    setNeedsLayout()
  }

  private func keyboardFrame(_ notification: Notification) -> CGRect? {
    guard let screen = notification.object as? UIScreen, screen === window?.windowScene?.screen,
      let end = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
      keyboard.isFirstResponder, end.height > safeAreaInsets.bottom + 1
    else { return nil }
    return screen.coordinateSpace.convert(end, to: self)
  }

  @objc private func keyboardWillShow(_ notification: Notification) {
    guard keyboardFrame(notification) != nil else { return }
    transition.keyboardOpening()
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

  @objc private func keyboardDidMove(_ notification: Notification) {
    guard let rect = keyboardFrame(notification) else { return }
    transition.keyboardArrived(
      rect, guide: keyboardLayoutGuide.layoutFrame, bounds: bounds,
      didShow: notification.name == UIResponder.keyboardDidShowNotification)
    setNeedsLayout()
  }

  @objc private func hardwareKeyboardConnected() {
    transition.resetKeyboard()
    setNeedsLayout()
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

  private func update(size: CGSize, keyboardConstrained: Bool, previewOnly: Bool) {
    guard let renderer,
      let current = DesktopPane(
        size: size, nativeScale: traitCollection.displayScale,
        singleHEVCPicture: session.profile?.usesMacMedia == true,
        keyboardConstrained: keyboardConstrained)
    else { return }
    if fitGeneration != configuration.fitGeneration {
      renderer.viewport.fit()
      fitGeneration = configuration.fitGeneration
    }
    session.display.layout(current, previewOnly: previewOnly)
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

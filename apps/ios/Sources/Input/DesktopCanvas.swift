import MetalKit
import SwiftUI

struct CanvasConfiguration: Equatable {
  let rendering: Bool
  let connected: Bool
  let desktopDescription: String
  let menuOpen: Bool
  let showKeyboard: Bool
  let fitGeneration: Int
  let resizeToWindow: Bool
  let canResize: Bool
  let displayZoom: CGFloat

  @MainActor init(session: SessionModel) {
    rendering = session.viewerVisible && session.status == .connected
    connected = rendering && session.desktopReady
    desktopDescription = session.desktopAccessibilityValue
    menuOpen = session.controlsVisible
    showKeyboard = session.showKeyboard
    fitGeneration = session.fitGeneration
    resizeToWindow = session.resizeToWindow
    canResize = session.canResize
    displayZoom = session.displayZoom
  }
}

struct DesktopCanvas: UIViewRepresentable {
  let session: SessionModel
  let configuration: CanvasConfiguration
  func makeUIView(context: Context) -> CanvasContainer {
    CanvasContainer(session: session, configuration: configuration)
  }
  func updateUIView(_ view: CanvasContainer, context: Context) {
    view.update(configuration: configuration)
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
  private let session: SessionModel
  private var configuration: CanvasConfiguration
  private var renderer: DesktopRenderer?
  private var fitGeneration = 0
  private var focusUpdate: Task<Void, Never>?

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
    trackpad.relative = true
    trackpad.accessibilityLabel = "Trackpad"
    trackpad.accessibilityHint =
      "Slide to move the pointer. Hold and drag to grab. Swipe with two fingers to scroll."
    input.accessibilityIdentifier = "remote-input-surface"
    input.accessibilityValue = configuration.desktopDescription
    input.session = session
    trackpad.session = session
    do {
      let renderer = try session.attachCanvas(self, view: desktop)
      self.renderer = renderer
      fitGeneration = configuration.fitGeneration
      #if REMOTE_MEASUREMENT
        renderer.latency.report = { [weak input] result in input?.accessibilityValue = result }
        if ProcessInfo.processInfo.arguments.contains("--measure-first-presentation") {
          renderer.latency.firstMarker = { [weak input] point in input?.measureFirstClick(at: point)
          }
        }
      #endif
      input.renderer = renderer
      trackpad.renderer = renderer
    } catch {
      let label = UILabel()
      label.text = error.localizedDescription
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
    renderer?.setActive(window != nil && configuration.rendering)
    scheduleFocusUpdate()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let division = reservedRegions(kind: .division).first?.frame
    let regions = CanvasLayout.regions(in: bounds, division: division)
    let lower = regions.trackpad.flatMap { $0.minY >= regions.desktop.maxY ? $0 : nil }
    if lower != nil, configuration.connected {
      if laptopMode == nil { setLaptopMode(session.laptopInput ?? .keyboard) }
    } else {
      if lower == nil, session.viewerVisible, !bounds.isEmpty, window != nil, renderer != nil {
        session.laptopInput = nil
      }
      if laptopMode != nil { setLaptopMode(nil) }
    }
    var upper = regions.desktop
    let keyboardRect = keyboardLayoutGuide.layoutFrame
    var arrowFrame: CGRect?
    if lower == nil, keyboard.isFirstResponder, keyboardRect.height > safeAreaInsets.bottom,
      keyboardRect.minY > upper.minY, keyboardRect.intersects(upper)
    {
      upper.size.height = keyboardRect.minY - upper.minY
      // Reserve both the keyboard and its navigation row in this layout pass.
      // A separate input accessory makes UIKit announce two desktop heights.
      if upper.height > KeyboardArrows.height {
        upper.size.height -= KeyboardArrows.height
        arrowFrame = CGRect(
          x: upper.minX, y: upper.maxY, width: upper.width, height: KeyboardArrows.height)
      }
    }
    if let arrowFrame {
      arrows.frame = arrowFrame
      if arrows.superview == nil { addSubview(arrows) }
    } else {
      arrows.removeFromSuperview()
    }
    desktop.frame = upper
    input.frame = upper
    trackpad.isHidden =
      !configuration.connected || regions.trackpad == nil || laptopMode == .keyboard
    if trackpad.isHidden { trackpad.endPointerMotion() }
    if let region = regions.trackpad { trackpad.frame = region }
    update()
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
    }
  }

  func update(configuration: CanvasConfiguration) {
    let focusChanged =
      configuration.connected != self.configuration.connected
      || configuration.showKeyboard != self.configuration.showKeyboard
      || configuration.menuOpen != self.configuration.menuOpen
    if self.configuration.desktopDescription != configuration.desktopDescription {
      input.accessibilityValue = configuration.desktopDescription
    }
    self.configuration = configuration
    desktop.isHidden = !configuration.rendering
    input.isHidden = !configuration.connected
    if focusChanged { setNeedsLayout() }
    update()
    renderer?.setActive(window != nil && configuration.rendering)
    if focusChanged { scheduleFocusUpdate() }
  }

  private func update() {
    guard let renderer,
      let pane = DesktopPane(
        size: desktop.bounds.size, nativeScale: traitCollection.displayScale,
        singleHEVCPicture: session.profile?.usesMacMedia == true)
    else { return }
    if fitGeneration != configuration.fitGeneration {
      renderer.viewport.fit()
      fitGeneration = configuration.fitGeneration
    }
    session.updateDisplay(pane)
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
    if !configuration.connected || configuration.menuOpen {
      releaseFocus()
    } else if laptopMode.map({ $0 == .keyboard }) ?? configuration.showKeyboard {
      if !keyboard.isFirstResponder { keyboard.becomeFirstResponder() }
    } else if !input.isFirstResponder {
      input.becomeFirstResponder()
    }
  }

  func detachCanvas() {
    focusUpdate?.cancel()
    isUserInteractionEnabled = false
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

@MainActor
class RemoteKeyResponder: UIView {
  weak var session: SessionModel?
  override var canBecomeFirstResponder: Bool { true }
  private var pressedKeys: [UIKeyboardHIDUsage: UInt32] = [:]
  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    for press in presses {
      guard let key = press.key, let symbol = KeyMap.keysym(key) else { continue }
      pressedKeys[key.keyCode] = symbol
      session?.send(.key(keysym: symbol, pressed: true))
    }
  }
  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    for press in presses {
      if let key = press.key, let symbol = pressedKeys.removeValue(forKey: key.keyCode) {
        session?.send(.key(keysym: symbol, pressed: false))
      }
    }
  }
  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    pressesEnded(presses, with: event)
  }
  override func resignFirstResponder() -> Bool {
    session?.send(.releaseInput)
    pressedKeys.removeAll()
    return super.resignFirstResponder()
  }
}

@MainActor
final class InputSurface: RemoteKeyResponder, UIGestureRecognizerDelegate {
  weak var renderer: DesktopRenderer?
  var relative = false
  #if REMOTE_MEASUREMENT
    private let measuringResume = ProcessInfo.processInfo.arguments.contains("--measure-app-switch")
    override var accessibilityValue: String? {
      get {
        guard measuringResume, let session, let renderer else { return super.accessibilityValue }
        return
          "\(session.measurementConnectionID) \(renderer.resumeCount) \(renderer.presentedAfterResume ? "live" : "waiting")"
      }
      set { super.accessibilityValue = newValue }
    }
  #endif
  private var pointer: CGPoint {
    guard let viewport = renderer?.inputViewport else { return .zero }
    return session?.pointer.position(in: viewport) ?? .zero
  }
  private var movingPointer = false
  func endPointerMotion() {
    guard movingPointer else { return }
    session?.send(.pointerControl(active: false))
    movingPointer = false
  }
  private var edgeSwipe = false
  private var pansMagnifiedDesktop = false
  private var pinchMidpoint: CGPoint?
  private var hold: HeldPointer?
  private var scrollRemainder = CGPoint.zero
  private let toggleControlsTap = UITapGestureRecognizer()
  private var lastHover: CGPoint?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
    isAccessibilityElement = true
    accessibilityLabel = "Remote desktop"
    accessibilityHint =
      "Tap to click. Pinch to zoom, then drag one finger to pan. Swipe with two fingers to scroll. Swipe in from the right for the session menu."
    let touch = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
    let mouse = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
    let tap = DesktopTapRecognizer(target: self, action: #selector(tap(_:)))
    tap.contactBegan = { [weak self] in self?.session?.prepareForInput() }
    let secondaryClick = UITapGestureRecognizer(target: self, action: #selector(secondaryClick(_:)))
    secondaryClick.allowedTouchTypes = mouse
    secondaryClick.buttonMaskRequired = .secondary
    let hold = DesktopHoldRecognizer(target: self, action: #selector(held(_:)))
    hold.allowedTouchTypes = touch
    hold.minimumPressDuration = 0.35
    let swipe = DesktopPanRecognizer(target: self, action: #selector(swipe(_:)))
    swipe.allowedTouchTypes = touch
    swipe.maximumNumberOfTouches = 1
    let scroll = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
    scroll.allowedTouchTypes = touch
    scroll.minimumNumberOfTouches = 2
    scroll.maximumNumberOfTouches = 2
    let wheel = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
    wheel.delegate = self
    wheel.allowedTouchTypes = []
    wheel.allowedScrollTypesMask = .all
    let drag = UIPanGestureRecognizer(target: self, action: #selector(mouseDrag(_:)))
    drag.allowedTouchTypes = mouse
    let pan = UIPanGestureRecognizer(target: self, action: #selector(panView(_:)))
    pan.allowedTouchTypes = touch
    pan.minimumNumberOfTouches = 3
    pan.maximumNumberOfTouches = 3
    let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
    let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
    toggleControlsTap.numberOfTouchesRequired = 2
    toggleControlsTap.allowedTouchTypes = touch
    toggleControlsTap.addTarget(self, action: #selector(toggleControls))
    for recognizer in [
      tap, secondaryClick, hold, swipe, scroll, wheel, drag, pan, pinch, hover,
      toggleControlsTap,
    ] {
      addGestureRecognizer(recognizer)
    }
    let click = UIAccessibilityCustomAction(
      name: "Click", target: self, selector: #selector(accessibleClick))
    let context = UIAccessibilityCustomAction(
      name: "Right-click", target: self, selector: #selector(accessibleRightClick))
    accessibilityCustomActions = [
      click, context,
      UIAccessibilityCustomAction(name: "Session controls") { [weak self] _ in
        self?.toggleControls() ?? false
      },
    ]
  }

  @objc private func toggleControls() -> Bool {
    guard let session else { return false }
    session.controlsVisible.toggle()
    return true
  }

  override func accessibilityPerformEscape() -> Bool {
    guard let session else { return super.accessibilityPerformEscape() }
    session.controlsVisible = true
    return true
  }

  required init?(coder: NSCoder) { nil }

  // The wheel recognizer handles scroll events only. A finger pan belongs
  // to the relative pointer or to direct-touch desktop scrolling.
  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch)
    -> Bool
  {
    false
  }

  override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    if let pan = recognizer as? DesktopPanRecognizer, pan.origin.x >= bounds.maxX - 22 {
      return true
    }
    if recognizer !== toggleControlsTap, renderer?.presentedViewport == nil { return false }
    if recognizer !== toggleControlsTap, !relative, let renderer,
      !renderer.inputViewport.desktopRect.contains(recognizer.location(in: self))
    {
      return false
    }
    return super.gestureRecognizerShouldBegin(recognizer)
  }

  private func point(_ point: CGPoint) -> CGPoint {
    guard !relative, let renderer else { return pointer }
    return renderer.inputViewport.remotePoint(point)
  }
  private func serverPoint(_ point: CGPoint) -> (x: UInt16, y: UInt16)? {
    guard let renderer, let session else { return nil }
    session.pointer.record(point, in: renderer.inputViewport.remoteSize)
    guard let target = session.pointer.position(in: session.remoteSize) else { return nil }
    return (UInt16(target.x.rounded()), UInt16(target.y.rounded()))
  }
  private func sendPointer(_ point: CGPoint, buttons: UInt8) {
    guard let target = serverPoint(point) else { return }
    session?.send(.pointer(x: target.x, y: target.y, buttons: buttons))
  }
  private func click(_ point: CGPoint, button: UInt8) {
    guard let target = serverPoint(point) else { return }
    session?.send(.click(x: target.x, y: target.y, button: button))
  }
  @objc private func tap(_ gesture: DesktopTapRecognizer) {
    #if REMOTE_MEASUREMENT
      renderer?.latency.touch(
        at: point(gesture.location(in: self)), down: gesture.startTime, up: gesture.endTime)
    #endif
    click(point(gesture.location(in: self)), button: 1)
  }
  #if REMOTE_MEASUREMENT
    func measureFirstClick(at point: CGPoint) {
      let now = CACurrentMediaTime()
      renderer?.latency.touch(at: point, down: now, up: now)
      click(point, button: 1)
    }
  #endif
  @objc private func held(_ gesture: DesktopHoldRecognizer) {
    let location = gesture.location(in: self)
    switch gesture.state {
    case .began:
      hold = HeldPointer(start: location, anchor: point(gesture.origin))
      UISelectionFeedbackGenerator(view: self).selectionChanged()
    case .changed, .ended:
      guard var hold, let renderer else { return }
      let scale = renderer.inputViewport.pointScale
      let destination =
        relative
        ? CGPoint(
          x: hold.anchor.x + (location.x - hold.start.x) / scale,
          y: hold.anchor.y + (location.y - hold.start.y) / scale)
        : point(location)
      if hold.beginDrag(at: location) { sendPointer(hold.anchor, buttons: 1) }
      if hold.dragging {
        sendPointer(destination, buttons: 1)
        if gesture.state == .ended { sendPointer(destination, buttons: 0) }
      } else if gesture.state == .ended {
        click(hold.anchor, button: 4)
      }
      self.hold = gesture.state == .ended ? nil : hold
    case .cancelled, .failed:
      if hold?.dragging == true { sendPointer(pointer, buttons: 0) }
      hold = nil
    default: break
    }
  }
  @objc private func secondaryClick(_ gesture: UITapGestureRecognizer) {
    click(point(gesture.location(in: self)), button: 4)
  }
  @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
    guard !mouseDragging, hold?.dragging != true else { return }
    let location = gesture.location(in: self)
    defer { lastHover = gesture.state == .ended || gesture.state == .cancelled ? nil : location }
    if relative {
      guard let lastHover, let renderer else { return }
      let scale = renderer.inputViewport.pointScale
      sendPointer(
        CGPoint(
          x: pointer.x + (location.x - lastHover.x) / scale,
          y: pointer.y + (location.y - lastHover.y) / scale),
        buttons: 0)
    } else {
      sendPointer(point(location), buttons: 0)
    }
  }

  private var mouseDragging = false
  @objc private func mouseDrag(_ gesture: UIPanGestureRecognizer) {
    let location = gesture.location(in: self)
    if gesture.state == .began {
      let travel = gesture.translation(in: self)
      let origin = point(CGPoint(x: location.x - travel.x, y: location.y - travel.y))
      sendPointer(origin, buttons: 1)
      mouseDragging = true
    }
    guard mouseDragging else { return }
    mouseDragging = gesture.state == .began || gesture.state == .changed
    if relative, let renderer {
      let delta = gesture.translation(in: self)
      let scale = renderer.inputViewport.pointScale
      sendPointer(
        CGPoint(
          x: pointer.x + delta.x / scale,
          y: pointer.y + delta.y / scale),
        buttons: mouseDragging ? 1 : 0)
      gesture.setTranslation(.zero, in: self)
    } else {
      sendPointer(point(location), buttons: mouseDragging ? 1 : 0)
    }
  }

  @objc private func swipe(_ gesture: DesktopPanRecognizer) {
    if gesture.state == .began {
      edgeSwipe = gesture.origin.x >= bounds.maxX - 22
      pansMagnifiedDesktop = !relative && renderer?.viewport.isMagnified == true
    }
    if edgeSwipe {
      let location = gesture.location(in: self)
      let dx = gesture.origin.x - location.x
      let dy = abs(gesture.origin.y - location.y)
      if dx >= 22 && dx > dy {
        session?.controlsVisible = true
        return
      }
      // Direction can still be unknown when UIKit begins a pan. Decide
      // from total travel, which survives translation resets during scrolling.
      if dy < 8 || dx > dy { return }
      edgeSwipe = false
    }
    if relative, let renderer {
      if !movingPointer && (gesture.state == .began || gesture.state == .changed) {
        session?.send(.pointerControl(active: true))
        movingPointer = true
      }
      defer {
        if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
          endPointerMotion()
        }
      }
      let travel = gesture.translation(in: self)
      let scale = renderer.inputViewport.pointScale
      sendPointer(
        CGPoint(
          x: pointer.x + travel.x / scale,
          y: pointer.y + travel.y / scale), buttons: 0)
      gesture.setTranslation(.zero, in: self)
    } else if pansMagnifiedDesktop {
      if gesture.state == .began {
        let location = gesture.location(in: self)
        gesture.setTranslation(
          CGPoint(x: location.x - gesture.origin.x, y: location.y - gesture.origin.y), in: self)
      }
      panView(gesture)
    } else {
      scroll(gesture)
    }
  }

  @objc private func panView(_ gesture: UIPanGestureRecognizer) {
    renderer?.viewport.pan(by: gesture.translation(in: self))
    gesture.setTranslation(.zero, in: self)
  }

  @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
    let delta = gesture.translation(in: self)
    gesture.setTranslation(.zero, in: self)
    let phase: ScrollPhase
    switch gesture.state {
    case .began:
      phase = .began
      let location = gesture.location(in: self)
      let anchor = point(CGPoint(x: location.x - delta.x, y: location.y - delta.y))
      sendPointer(anchor, buttons: 0)
      scrollRemainder = .zero
    case .ended: phase = .ended
    case .cancelled, .failed: phase = .cancelled
    case .changed: phase = .changed
    default: return
    }
    let scale = relative ? 1 : renderer?.inputViewport.pointScale ?? 1
    scrollRemainder.x += delta.x / scale
    scrollRemainder.y += delta.y / scale
    let dx = Int16(clamping: Int(scrollRemainder.x))
    let dy = Int16(clamping: Int(scrollRemainder.y))
    scrollRemainder.x -= CGFloat(dx)
    scrollRemainder.y -= CGFloat(dy)
    if phase == .changed && dx == 0 && dy == 0 { return }
    guard let target = serverPoint(pointer) else { return }
    session?.send(.scroll(x: target.x, y: target.y, deltaX: dx, deltaY: dy, phase: phase))
  }
  @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
    switch gesture.state {
    case .began, .changed:
      guard gesture.numberOfTouches == 2 else { return }
      let midpoint = gesture.location(in: self)
      renderer?.viewport.magnify(
        by: gesture.scale, at: pinchMidpoint ?? midpoint, movingTo: midpoint)
      pinchMidpoint = midpoint
      gesture.scale = 1
    default:
      // UIKit's location can jump to the remaining finger as its partner lifts.
      pinchMidpoint = nil
    }
  }
  @objc private func accessibleClick() -> Bool {
    guard renderer?.presentedViewport != nil else { return false }
    click(pointer, button: 1)
    return true
  }
  @objc private func accessibleRightClick() -> Bool {
    guard renderer?.presentedViewport != nil else { return false }
    click(pointer, button: 4)
    return true
  }

}

final class DesktopPanRecognizer: UIPanGestureRecognizer {
  private(set) var origin = CGPoint.zero
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if let touch = touches.first { origin = touch.location(in: view) }
    super.touchesBegan(touches, with: event)
  }
}

final class DesktopHoldRecognizer: UILongPressGestureRecognizer {
  private(set) var origin = CGPoint.zero
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .possible, let touch = touches.first { origin = touch.location(in: view) }
    super.touchesBegan(touches, with: event)
  }
}

/// A stationary hold becomes a context click on release. Crossing the touch
/// tolerance starts one primary drag at the original remote pixel.
struct HeldPointer {
  let start: CGPoint
  let anchor: CGPoint
  private(set) var dragging = false

  mutating func beginDrag(at point: CGPoint) -> Bool {
    guard !dragging, hypot(point.x - start.x, point.y - start.y) >= 3 else { return false }
    dragging = true
    return true
  }
}

/// UIKit creates a text input session only while the remote keyboard is open.
@MainActor
final class DesktopKeyboard: RemoteKeyResponder, UIKeyInput, UITextInputTraits {
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
  override func layoutSubviews() {
    super.layoutSubviews()
    superview?.setNeedsLayout()
  }
  var hasText: Bool { true }
  var autocorrectionType: UITextAutocorrectionType = .no
  var autocapitalizationType: UITextAutocapitalizationType = .none
  var spellCheckingType: UITextSpellCheckingType = .no
  var smartQuotesType: UITextSmartQuotesType = .no
  var smartDashesType: UITextSmartDashesType = .no

  func insertText(_ text: String) {
    session?.send(.insertText(text: text))
  }
  func deleteBackward() {
    session?.sendKeystroke(0xff08)
  }
}

@MainActor enum KeyMap {
  static func keysym(_ key: UIKey) -> UInt32? {
    switch key.keyCode {
    case .keyboardLeftGUI: return 0xffe7
    case .keyboardRightGUI: return 0xffe8
    case .keyboardLeftAlt: return 0xffe9
    case .keyboardRightAlt: return 0xffea
    case .keyboardLeftControl: return 0xffe3
    case .keyboardRightControl: return 0xffe4
    case .keyboardLeftShift: return 0xffe1
    case .keyboardRightShift: return 0xffe2
    case .keyboardReturnOrEnter: return 0xff0d
    case .keyboardEscape: return 0xff1b
    case .keyboardDeleteOrBackspace: return 0xff08
    case .keyboardTab: return 0xff09
    case .keyboardUpArrow: return DesktopArrow.up.keysym
    case .keyboardDownArrow: return DesktopArrow.down.keysym
    case .keyboardLeftArrow: return DesktopArrow.left.keysym
    case .keyboardRightArrow: return DesktopArrow.right.keysym
    case .keyboardHome: return 0xff50
    case .keyboardEnd: return 0xff57
    case .keyboardPageUp: return 0xff55
    case .keyboardPageDown: return 0xff56
    case .keyboardDeleteForward: return 0xffff
    default:
      guard let scalar = key.charactersIgnoringModifiers.unicodeScalars.first else { return nil }
      return scalar.value <= 255 ? scalar.value : 0x0100_0000 | scalar.value
    }
  }
}

final class DesktopTapRecognizer: UITapGestureRecognizer {
  var contactBegan: (() -> Void)?
  #if REMOTE_MEASUREMENT
    private(set) var startTime: TimeInterval = 0
    private(set) var endTime: TimeInterval = 0
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      endTime = touches.first?.timestamp ?? event.timestamp
      super.touchesEnded(touches, with: event)
    }
  #endif
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    #if REMOTE_MEASUREMENT
      startTime = touches.first?.timestamp ?? event.timestamp
    #endif
    contactBegan?()
    super.touchesBegan(touches, with: event)
  }
}

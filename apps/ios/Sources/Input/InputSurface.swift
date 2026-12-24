import UIKit

@MainActor
final class InputSurface: RemoteKeyResponder, UIGestureRecognizerDelegate {
  weak var renderer: DesktopRenderer?
  /// A relative gesture moved the Mac pointer.
  var pointerMoved: (() -> Void)?
  var panned: ((CGPoint) -> Void)?
  var coveredByKeyboard = false
  /// Distance of the pointer for each point that a finger slides.
  var pointerGain: CGFloat = 1
  /// The Mac pointer in window coordinates.
  var pointerInWindow: (() -> CGPoint?)?
  /// The part of this surface that is on screen and above the keyboard.
  var visibleArea: (() -> CGRect)?
  /// The lower pane switches between the keyboard and a trackpad.
  var inLaptopPosture = false
  var touchModeSwitched: ((DesktopTouchMode) -> Void)?
  enum Mode { case direct, desktopTrackpad, separateTrackpad }

  var mode: Mode = .direct {
    willSet {
      guard mode != newValue else { return }
      // Cancel in the coordinate system where the gesture began.
      for recognizer in gestureRecognizers ?? [] where recognizer.isEnabled {
        recognizer.isEnabled = false
        recognizer.isEnabled = true
      }
      endPointerMotion()
      lastHover = nil
    }
    didSet {
      if mode != oldValue { updateAccessibility() }
    }
  }

  private var relative: Bool { mode != .direct }
  private func updateAccessibility() {
    accessibilityLabel =
      relative ? String(localized: "Trackpad") : String(localized: "Remote desktop")
    accessibilityHint =
      relative
      ? String(
        localized: "Slide to move the pointer. Tap to click. Swipe with two fingers to scroll.")
      : String(
        localized:
          "Tap to click. Pinch to zoom, then drag one finger to pan. Swipe with two fingers to scroll. Swipe in from the right for the session menu."
      )
  }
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
  var target: RemotePointerTarget? {
    guard let session, let renderer else { return nil }
    return RemotePointerTarget(
      session: session, viewport: renderer.inputViewport, relative: relative)
  }
  private var pointer: CGPoint { target?.position ?? .zero }

  private var movingPointer = false
  func endPointerMotion() {
    guard movingPointer else { return }
    session?.send(.pointerControl(active: false))
    movingPointer = false
  }
  private var swipeRoute = DesktopSwipe()
  private var edgeHandled = false
  private var spaceSwipe: SpaceSwipe?
  private var pinchMidpoint: CGPoint?
  private var hold: HeldPointer?
  private var scrollRemainder = CGPoint.zero
  private let toggleControlsTap = UITapGestureRecognizer()
  private var lastHover: CGPoint?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isMultipleTouchEnabled = true
    isAccessibilityElement = true
    updateAccessibility()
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
    let pan = UIPanGestureRecognizer(target: self, action: #selector(threeFingers(_:)))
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
      name: String(localized: "Click"), target: self, selector: #selector(accessibleClick))
    let context = UIAccessibilityCustomAction(
      name: String(localized: "Right-click"), target: self,
      selector: #selector(accessibleRightClick))
    accessibilityCustomActions = [
      click, context,
      UIAccessibilityCustomAction(name: String(localized: "Session controls")) { [weak self] _ in
        self?.toggleControls() ?? false
      },
      UIAccessibilityCustomAction(name: String(localized: "Show or hide keyboard")) {
        [weak self] _ in self?.toggleKeyboard() ?? false
      },
    ]
  }

  @objc private func toggleControls() -> Bool {
    guard let session else { return false }
    session.controlsVisible.toggle()
    return true
  }

  @discardableResult private func toggleKeyboard() -> Bool {
    guard let session else { return false }
    guard session.status == .connected else {
      session.controlsVisible = true
      return true
    }
    session.toggleKeyboard()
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

  private func edgeAction(at origin: CGPoint) -> DesktopSwipe.Destination? {
    var actions = DesktopSwipe.EdgeActions()
    if mode != .separateTrackpad { actions.upperLeft = .touchMode }
    if inLaptopPosture {
      // The separate trackpad is the lower half of the whole screen.
      if mode == .separateTrackpad { actions.upperLeft = .keyboard }
      actions.lowerLeft = .keyboard
    }
    return actions.action(at: origin, in: bounds, visible: visibleArea?() ?? bounds)
  }

  override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
    if let pan = recognizer as? DesktopPanRecognizer,
      edgeAction(at: pan.origin) != nil
    {
      return true
    }
    if recognizer !== toggleControlsTap, renderer?.presentedViewport == nil { return false }
    if recognizer !== toggleControlsTap, !relative, let renderer,
      !renderer.inputViewport.acceptsTouch(at: recognizer.location(in: self))
    {
      return false
    }
    return super.gestureRecognizerShouldBegin(recognizer)
  }

  /// Under a direct touch the desktop stays where the finger expects it.
  private func followPointer() {
    if relative { pointerMoved?() }
  }

  /// Follows a drag on the Mac. The finger holds the item only in direct touch.
  private func dragItem(to destination: CGPoint, finger: CGPoint?) {
    target?.move(destination, buttons: .primaryOnly)
    session?.files.dragMoved(to: finger.map { convert($0, to: nil) } ?? pointerInWindow?())
  }
  private func dropItem(at destination: CGPoint) {
    if session?.files.isOverSaveArea == true { session?.saveDraggedFiles() }
    target?.move(destination, buttons: .released)
  }

  private func point(_ location: CGPoint) -> CGPoint { target?.point(at: location) ?? .zero }
  private func mousePoint(_ location: CGPoint) -> CGPoint {
    mode == .separateTrackpad ? pointer : renderer?.inputViewport.remotePoint(location) ?? .zero
  }
  @objc private func tap(_ gesture: DesktopTapRecognizer) {
    let location = gesture.location(in: self)
    let destination = gesture.fromMouse ? mousePoint(location) : point(location)
    #if REMOTE_MEASUREMENT
      renderer?.latency.touch(
        at: destination, down: gesture.startTime, up: gesture.endTime)
    #endif
    target?.click(destination, button: .primary)
    followPointer()
  }
  #if REMOTE_MEASUREMENT
    func measureFirstClick(at point: CGPoint) {
      let now = CACurrentMediaTime()
      renderer?.latency.touch(at: point, down: now, up: now)
      target?.click(point, button: .primary)
    }
  #endif
  @objc private func held(_ gesture: DesktopHoldRecognizer) {
    // A relative drag can slide this surface under the finger.
    let location = gesture.location(in: relative ? superview : self)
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
          x: hold.anchor.x + (location.x - hold.start.x) * pointerGain / scale,
          y: hold.anchor.y + (location.y - hold.start.y) * pointerGain / scale)
        : point(location)
      if hold.beginDrag(at: location) { target?.move(hold.anchor, buttons: .primaryOnly) }
      if hold.dragging {
        dragItem(to: destination, finger: relative ? nil : location)
        if gesture.state == .ended { dropItem(at: destination) }
        followPointer()
      } else if gesture.state == .ended {
        target?.click(hold.anchor, button: .secondary)
      }
      self.hold = gesture.state == .ended ? nil : hold
    case .cancelled, .failed:
      if hold?.dragging == true { target?.move(pointer, buttons: .released) }
      hold = nil
    default: break
    }
  }
  @objc private func secondaryClick(_ gesture: UITapGestureRecognizer) {
    target?.click(mousePoint(gesture.location(in: self)), button: .secondary)
  }
  @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
    guard !mouseDragging, hold?.dragging != true else { return }
    let location = gesture.location(in: self)
    defer { lastHover = gesture.state == .ended || gesture.state == .cancelled ? nil : location }
    if mode == .separateTrackpad {
      guard let lastHover, let renderer else { return }
      let scale = renderer.inputViewport.pointScale
      target?.move(
        CGPoint(
          x: pointer.x + (location.x - lastHover.x) / scale,
          y: pointer.y + (location.y - lastHover.y) / scale),
        buttons: .released)
      followPointer()
    } else {
      target?.move(mousePoint(location), buttons: .released)
    }
  }

  private var mouseDragging = false
  @objc private func mouseDrag(_ gesture: UIPanGestureRecognizer) {
    let location = gesture.location(in: self)
    if gesture.state == .began {
      let travel = gesture.translation(in: self)
      let origin = mousePoint(CGPoint(x: location.x - travel.x, y: location.y - travel.y))
      target?.move(origin, buttons: .primaryOnly)
      mouseDragging = true
    }
    guard mouseDragging else { return }
    mouseDragging = gesture.state == .began || gesture.state == .changed
    if mode == .separateTrackpad, let renderer {
      let delta = gesture.translation(in: self)
      let scale = renderer.inputViewport.pointScale
      dragMouse(
        to: CGPoint(x: pointer.x + delta.x / scale, y: pointer.y + delta.y / scale), finger: nil)
      gesture.setTranslation(.zero, in: self)
      followPointer()
    } else {
      dragMouse(to: mousePoint(location), finger: location)
    }
  }
  private func dragMouse(to destination: CGPoint, finger: CGPoint?) {
    dragItem(to: destination, finger: finger)
    if !mouseDragging { dropItem(at: destination) }
  }

  @objc private func swipe(_ gesture: DesktopPanRecognizer) {
    if gesture.state == .began {
      swipeRoute.begin(
        at: gesture.origin, in: bounds, edge: edgeAction(at: gesture.origin), relative: relative,
        magnified: coveredByKeyboard || renderer?.viewport.isMagnified == true)
    }
    let finished = [.ended, .cancelled, .failed].contains(gesture.state)
    defer {
      if finished {
        endPointerMotion()
        swipeRoute = DesktopSwipe()
        edgeHandled = false
      }
    }
    switch swipeRoute.route(to: gesture.location(in: self)) {
    case .undecided: return
    case .menu:
      session?.controlsVisible = true
    case .keyboard:
      // The swipe keeps reporting while the keyboard opens.
      guard !edgeHandled else { return }
      edgeHandled = true
      toggleKeyboard()
    case .touchMode:
      guard !edgeHandled, let session else { return }
      edgeHandled = true
      let mode = session.desktopTouchMode == .trackpad ? DesktopTouchMode.direct : .trackpad
      session.desktopTouchMode = mode
      touchModeSwitched?(mode)
    case .pointer:
      guard let renderer else { return }
      if !movingPointer && (gesture.state == .began || gesture.state == .changed) {
        // UIKit starts reporting pan translation after the recognition threshold.
        // Include the travel from touch-down when moving the remote cursor.
        let location = gesture.location(in: self)
        gesture.setTranslation(
          CGPoint(x: location.x - gesture.origin.x, y: location.y - gesture.origin.y), in: self)
        session?.send(.pointerControl(active: true))
        movingPointer = true
      }
      let travel = gesture.translation(in: self)
      let scale = renderer.inputViewport.pointScale
      target?.move(
        CGPoint(
          x: pointer.x + travel.x * pointerGain / scale,
          y: pointer.y + travel.y * pointerGain / scale), buttons: .released)
      gesture.setTranslation(.zero, in: self)
      followPointer()
    case .pan:
      if gesture.state == .began {
        let location = gesture.location(in: self)
        gesture.setTranslation(
          CGPoint(x: location.x - gesture.origin.x, y: location.y - gesture.origin.y), in: self)
      }
      panView(gesture)
    case .scroll:
      scroll(gesture)
    }
  }

  /// Three fingers move a desktop that extends past the screen. One that fits
  /// has nothing to move, so they reach Mission Control and Spaces instead.
  @objc private func threeFingers(_ gesture: UIPanGestureRecognizer) {
    if gesture.state == .began {
      let fits = !coveredByKeyboard && renderer?.viewport.isMagnified != true
      spaceSwipe = fits && session?.profile?.security == .apple ? SpaceSwipe() : nil
    }
    guard spaceSwipe != nil else {
      panView(gesture)
      return
    }
    if let arrow = spaceSwipe?.arrow(for: gesture.translation(in: self)) {
      session?.press([DesktopModifier.control.keysym, arrow.keysym])
    }
  }

  private func panView(_ gesture: UIPanGestureRecognizer) {
    panned?(gesture.translation(in: self))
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
      let origin = CGPoint(x: location.x - delta.x, y: location.y - delta.y)
      let anchor = gesture.allowedScrollTypesMask.isEmpty ? point(origin) : mousePoint(origin)
      target?.move(anchor, buttons: .released)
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
    target?.scroll(dx: dx, dy: dy, phase: phase)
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
    target?.click(pointer, button: .primary)
    return true
  }
  @objc private func accessibleRightClick() -> Bool {
    guard renderer?.presentedViewport != nil else { return false }
    target?.click(pointer, button: .secondary)
    return true
  }

}

extension PointerButtons {
  static let primaryOnly = Self(primary: true, middle: false, secondary: false)
  static let released = Self(primary: false, middle: false, secondary: false)
}

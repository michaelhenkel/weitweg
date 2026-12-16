import UIKit
import XCTest

/// Uses a saved computer. Input tests require the corresponding Mac fixture.
@MainActor
final class DesktopInteractionTests: XCTestCase {
  private func configureSimulatorProfile(in app: XCUIApplication) {
    if ProcessInfo.processInfo.environment["REMOTE_MEDIA_DIAGNOSTICS"] == "1" {
      app.launchEnvironment["REMOTE_MEDIA_DIAGNOSTICS"] = "1"
    }
    #if targetEnvironment(simulator)
      if let profile = ProcessInfo.processInfo.environment["REMOTE_TEST_PROFILE_DATA"] {
        app.launchArguments += ["-remote.computers", "<" + profile + ">"]
      }
    #endif
  }

  #if REMOTE_MEASUREMENT
    /// Terminate the app with a bookmarked Mac. Open that Mac on a separate
    /// viewer, then interrupt its route once the phone reports the refusal.
    func testRestoredDesktopWaitsForMediaOnItsFirstConnection() throws {
      try XCTSkipUnless(
        ProcessInfo.processInfo.environment["REMOTE_TEST_OCCUPIED"] == "1",
        "Requires a separate High Performance viewer on the selected Mac.")
      continueAfterFailure = false
      let app = XCUIApplication()
      configureSimulatorProfile(in: app)
      app.launchArguments.append("--measure-app-switch")
      let start = ContinuousClock.now
      app.launch()
      let busy = app.descendants(matching: .any)["waiting-for-media"]
      XCTAssertTrue(busy.waitForExistence(timeout: 15))
      let desktop = app.descendants(matching: .any)["remote-input-surface"]
      XCTAssertFalse(desktop.isHittable)
      let refused = ContinuousClock.now
      print("DUO_STREAM occupied")
      let live = XCTNSPredicateExpectation(
        predicate: NSPredicate(
          format: "exists == YES AND hittable == YES AND value ENDSWITH ' live'"),
        object: desktop)
      XCTAssertEqual(XCTWaiter.wait(for: [live], timeout: 90), .completed)
      let presented = ContinuousClock.now
      let fields = try XCTUnwrap(desktop.value as? String).split(separator: " ")
      XCTAssertEqual(fields.count, 3)
      XCTAssertTrue(fields[0].hasSuffix("/1"))
      XCTAssertFalse(busy.exists)
      print(
        "DUO_STREAM firstLogin=true wait=\(refused.duration(to: presented)) total=\(start.duration(to: presented))"
      )
      try revealControls(in: app, surface: desktop)
      tapDisconnect(in: app)
      XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 10))
    }

    func testAppSwitchKeepsTheAuthenticatedDesktop() throws {
      continueAfterFailure = false
      let app = XCUIApplication()
      configureSimulatorProfile(in: app)
      app.launchArguments.append("--measure-app-switch")
      app.launch()
      try connectSavedMac(in: app, revealControls: false)
      let desktop = app.descendants(matching: .any)["remote-input-surface"]
      func waitForPicture() throws -> (connection: Substring, resumes: UInt64) {
        let live = XCTNSPredicateExpectation(
          predicate: NSPredicate(format: "exists == YES AND value ENDSWITH ' live'"),
          object: desktop)
        XCTAssertEqual(XCTWaiter.wait(for: [live], timeout: 18), .completed)
        let fields = try XCTUnwrap(desktop.value as? String).split(separator: " ")
        XCTAssertEqual(fields.count, 3)
        return (fields[0], try XCTUnwrap(UInt64(fields[1])))
      }
      var previous = try waitForPicture()
      let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
      for longSwitch in [false, true] {
        XCUIDevice.shared.press(.home)
        settings.activate()
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
        if longSwitch {
          print("DUO_AWAY Settings foreground for 45 seconds")
          XCTAssertFalse(settings.wait(for: .notRunning, timeout: 45))
          XCTAssertEqual(settings.state, .runningForeground)
        }
        app.activate()
        let resumed = try waitForPicture()
        XCTAssertEqual(resumed.connection, previous.connection)
        XCTAssertGreaterThan(resumed.resumes, previous.resumes)
        previous = resumed
        print("DUO_APP_SWITCH sameSession=true freshPicture=true")
      }
      try revealControls(in: app)
      tapDisconnect(in: app)
      XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 10))
    }
  #endif

  func testRelaunchRestoresDesktopUnlessDisconnected() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let ready = NSPredicate(format: "exists == YES AND hittable == YES")
    func waitForDesktop() {
      let desktop = XCTNSPredicateExpectation(predicate: ready, object: surface)
      XCTAssertEqual(XCTWaiter.wait(for: [desktop], timeout: 25), .completed)
    }

    func background() {
      let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
      settings.activate()
      XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 10))
      let backgroundState = NSPredicate(
        format: "state IN %@",
        [
          XCUIApplication.State.runningBackground.rawValue,
          XCUIApplication.State.runningBackgroundSuspended.rawValue,
        ])
      let hidden = XCTNSPredicateExpectation(predicate: backgroundState, object: app)
      XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 10), .completed)
    }

    waitForDesktop()
    background()
    app.activate()
    waitForDesktop()
    print("DUO_WINDOW resumed")
    background()
    app.terminate()
    app.launch()
    waitForDesktop()
    print("DUO_WINDOW restored after termination")
    try revealControls(in: app, surface: surface, timeout: 25)
    tapDisconnect(in: app)
    XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 10))
    background()
    app.terminate()
    app.launch()
    let saved = app.descendants(matching: .any).matching(identifier: "saved-computer").firstMatch
    XCTAssertTrue(saved.waitForExistence(timeout: 10))
    XCTAssertTrue(saved.isHittable)
    XCTAssertFalse(surface.isHittable)
    print("DUO_WINDOW saved computers after disconnect")
  }

  func testSessionDrawerKeepsControlsAndDetailsInOnePane() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let desktop = app.descendants(matching: .any)["remote-input-surface"]
    XCTAssertTrue(desktop.waitForExistence(timeout: 15))
    let desktopFrame = desktop.frame
    try revealControls(in: app)
    let drawer = app.descendants(matching: .any)["session-drawer"].firstMatch
    XCTAssertTrue(drawer.waitForExistence(timeout: 5))
    let close = app.buttons["Close menu"]
    let disconnect = app.buttons["Disconnect"]
    let top = close.frame.minY
    XCTAssertGreaterThanOrEqual(close.frame.height + 0.001, 44)
    XCTAssertGreaterThanOrEqual(disconnect.frame.height + 0.001, 44)
    let zoom = app.sliders["desktop-zoom"]
    XCTAssertTrue(zoom.isHittable)
    XCTAssertTrue(app.buttons["Fit desktop"].isHittable)
    XCTAssertTrue(app.buttons["Disconnect"].isHittable)
    XCTAssertTrue(app.buttons["Keyboard"].exists || app.buttons["Hide keyboard"].exists)
    let laptop = app.buttons["Trackpad"].exists
    if ProcessInfo.processInfo.environment["REMOTE_TEST_LAPTOP"] == "1" { XCTAssertTrue(laptop) }
    if laptop {
      XCTAssertGreaterThanOrEqual(top, desktopFrame.maxY)
    }
    print(
      "DUO_DRAWER desktop=\(desktopFrame) header=\(close.frame) footer=\(disconnect.frame) laptop=\(app.buttons["Trackpad"].exists)"
    )
    #if targetEnvironment(simulator)
      let originalZoom = zoom.normalizedSliderPosition
      zoom.adjust(toNormalizedSliderPosition: 0.5)
      let beforeDrag = try XCTUnwrap(zoom.value as? String)
      let thumb = zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
      thumb.press(
        forDuration: 0.1,
        thenDragTo: zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
      XCTAssertTrue(zoom.exists)
      XCTAssertNotEqual(zoom.value as? String, beforeDrag)
      zoom.adjust(toNormalizedSliderPosition: originalZoom)
    #endif
    for title in ["Display", "Shortcuts", "Gestures"] {
      let destination = app.buttons[title]
      if !destination.isHittable { drawer.swipeUp() }
      destination.tap()
      let back = app.buttons["Back"]
      XCTAssertTrue(back.waitForExistence(timeout: 5))
      XCTAssertEqual(close.frame.minY, top, accuracy: 1)
      switch title {
      case "Display":
        XCTAssertTrue(app.switches["Match screen size"].exists)
        XCTAssertTrue(app.switches["Show FPS"].exists)
      case "Shortcuts":
        XCTAssertTrue(app.buttons["Escape"].exists)
      default:
        XCTAssertTrue(
          app.staticTexts["Click"].exists
            || app.staticTexts.containing(
              NSPredicate(format: "label CONTAINS[c] 'Right-click'")
            ).firstMatch.exists)
      }
      back.tap()
    }
    if laptop {
      app.buttons["Trackpad"].tap()
      let pad = app.descendants(matching: .any)["remote-trackpad"]
      XCTAssertTrue(pad.waitForExistence(timeout: 5))
      XCTAssertTrue(pad.isHittable)
      XCTAssertEqual(desktop.frame, desktopFrame)
      try revealControls(in: app, surface: pad)
      app.buttons["Keyboard"].tap()
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
      try revealControls(in: app)
    }
    app.buttons["Close menu"].tap()
    XCTAssertTrue(drawer.waitForNonExistence(timeout: 5))
    XCTAssertEqual(desktop.frame, desktopFrame)
    try revealControls(in: app)
    tapDisconnect(in: app)
    XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 10))
  }

  func testDesktopFillsWindowWithControlsHiddenOrVisible() throws {
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    XCTAssertTrue(surface.waitForExistence(timeout: 15))
    let close = app.buttons["Close menu"]
    XCTAssertFalse(close.exists)
    let desktop = surface.frame
    let window = app.windows.firstMatch.frame
    print("DUO_DESKTOP_BOUNDS window=\(window) desktop=\(desktop)")
    XCTAssertEqual(desktop.minX, window.minX, accuracy: 1)
    XCTAssertEqual(desktop.minY, window.minY, accuracy: 1)
    XCTAssertEqual(desktop.width, window.width, accuracy: 1)
    XCTAssertEqual(desktop.height, window.height, accuracy: 1)
    _ = try marker(in: app)
    try assertDesktopEdges(on: .main, bounds: window)
    try revealControls(in: app)
    XCTAssertEqual(surface.frame, desktop)
    app.buttons["Display"].tap()
    XCTAssertTrue(app.staticTexts["desktop-resolution"].waitForExistence(timeout: 5))
    app.buttons["Back"].tap()
    app.buttons["Close menu"].tap()
    XCTAssertFalse(close.exists)
    XCTAssertEqual(surface.frame, desktop)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testLaptopOpensKeyboardAndSwitchesInputWithoutResizingDesktop() throws {
    continueAfterFailure = false
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let desktop = app.descendants(matching: .any)["remote-input-surface"]
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == YES AND hittable == YES"), object: desktop)
    guard XCTWaiter.wait(for: [ready], timeout: 18) == .completed else {
      print(
        "DUO_LAPTOP_NAV computers=\(app.navigationBars["Computers"].exists) reconnect=\(app.buttons["Reconnect"].exists) error=\(app.staticTexts["session-error"].exists)"
      )
      throw MarkerError.missingSurface
    }
    let keyboard = app.keyboards.firstMatch
    let pad = app.descendants(matching: .any)["remote-trackpad"]
    XCTAssertTrue(keyboard.waitForExistence(timeout: 8))
    XCTAssertFalse(app.segmentedControls["laptop-input-mode"].exists)
    XCTAssertFalse(app.buttons["Close menu"].exists)
    let top = desktop.frame
    XCTAssertLessThan(top.maxY, app.windows.firstMatch.frame.midY + 20)
    XCTAssertLessThanOrEqual(top.maxY, keyboard.frame.minY + 1)
    let arrows = app.buttons["Left arrow"]
    XCTAssertFalse(arrows.exists)
    try revealControls(in: app)
    for label in ["Left arrow", "Up arrow", "Down arrow", "Right arrow", "Return"] {
      let key = app.buttons[label]
      XCTAssertTrue(key.isHittable)
      XCTAssertGreaterThanOrEqual(key.frame.minY, top.maxY)
      XCTAssertGreaterThanOrEqual(key.frame.width + 0.001, 44)
      XCTAssertGreaterThanOrEqual(key.frame.height + 0.001, 44)
      #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["REMOTE_TEST_PROFILE_DATA"] != nil { key.tap() }
      #endif
    }
    let menuClose = app.buttons["Close menu"]
    XCTAssertGreaterThanOrEqual(menuClose.frame.minY, top.maxY)
    let settled = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value CONTAINS %@", "×"), object: desktop)
    XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 18), .completed)
    let usesMacMedia = app.switches["mac-sound"].exists
    app.buttons["Display"].tap()
    let pixels = app.staticTexts[usesMacMedia ? "desktop-video-pixels" : "desktop-resolution"]
    XCTAssertTrue(pixels.waitForExistence(timeout: 8))
    print("DUO_LAPTOP_DETAIL desktop=\(desktop.value ?? "") video=\(pixels.label) pane=\(top.size)")
    app.buttons["Back"].tap()
    app.buttons["Trackpad"].tap()
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
    XCTAssertFalse(arrows.exists)
    XCTAssertTrue(pad.isHittable)
    XCTAssertGreaterThanOrEqual(pad.frame.minY, top.maxY)
    XCTAssertEqual(desktop.frame, top)
    XCTAssertFalse(app.buttons["Close menu"].exists)
    if ProcessInfo.processInfo.environment["REMOTE_TEST_TRACKPAD"] == "1" {
      let settled = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "value CONTAINS %@", "×"), object: desktop)
      XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 18), .completed)
      let original = try marker(in: app, clicked: false, pointerFixture: true)
      let start = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.45))
      let dx: CGFloat = original.point.x <= top.midX ? 84 : -84
      start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: dx, dy: 0)))
      let moved = try marker(
        in: app, clicked: false,
        rightOf: dx > 0 ? original.point.x + 18 : nil,
        leftOf: dx < 0 ? original.point.x - 18 : nil, pointerFixture: true)
      start.tap()
      let clicked = try marker(in: app, clicked: true, pointerFixture: true)
      start.press(forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: -dx, dy: 0)))
      let returned = try marker(
        in: app, clicked: true,
        rightOf: dx < 0 ? clicked.point.x + 18 : nil, leftOf: dx > 0 ? clicked.point.x - 18 : nil,
        pointerFixture: true)
      print(
        "DUO_TRACKPAD before=\(original.point) moved=\(moved.point) clicked=\(clicked.point) returned=\(returned.point)"
      )
    }
    try revealControls(in: app, surface: pad)
    app.buttons["Keyboard"].tap()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    XCTAssertFalse(arrows.exists)
    XCTAssertFalse(pad.exists)
    XCTAssertEqual(desktop.frame, top)
    XCTAssertFalse(app.buttons["Close menu"].exists)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  /// Run ClickTarget --trackpad on the Mac with the phone open flat.
  func testFullScreenTrackpadMovesAndClicksAtThePointer() throws {
    try checkFullScreenTrackpad(in: .landscapeLeft)
  }

  func testPortraitTrackpadMovesAndClicksAtThePointer() throws {
    try checkFullScreenTrackpad(in: .portrait)
  }

  private func checkFullScreenTrackpad(in orientation: UIDeviceOrientation) throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_TEST_TRACKPAD"] == "1")
    continueAfterFailure = false
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    XCTAssertTrue(surface.waitForExistence(timeout: 15))
    let frame = surface.frame
    XCTAssertEqual(frame.width > frame.height, orientation.isLandscape)
    XCTAssertEqual(surface.label, "Trackpad")
    let before = try marker(in: app, clicked: false, pointerFixture: true)
    let finger = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.55))
    let delta: CGFloat = before.point.x <= frame.midX ? 90 : -90
    finger.press(forDuration: 0, thenDragTo: finger.withOffset(CGVector(dx: delta, dy: 0)))
    _ = try marker(
      in: app, clicked: false, rightOf: delta > 0 ? before.point.x + 15 : nil,
      leftOf: delta < 0 ? before.point.x - 15 : nil, pointerFixture: true)
    let nextFinger = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.25))
    nextFinger.press(forDuration: 0, thenDragTo: nextFinger.withOffset(CGVector(dx: -delta, dy: 0)))
    let returned = try marker(in: app, clicked: false, near: before.point, pointerFixture: true)
    surface.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.78)).tap()
    _ = try marker(in: app, clicked: true, near: returned.point, pointerFixture: true)
    try revealControls(in: app)
    app.buttons["Use direct touch"].tap()
    XCTAssertEqual(surface.label, "Remote desktop")
    XCTAssertEqual(surface.frame, frame)
    try revealControls(in: app)
    app.buttons["Use screen as trackpad"].tap()
    XCTAssertEqual(surface.label, "Trackpad")
    XCTAssertEqual(surface.frame, frame)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testKeyboardArrowsMoveTheMacCaret() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_TEST_ARROWS"] == "1")
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let desktop = app.descendants(matching: .any)["remote-input-surface"]
    XCTAssertTrue(desktop.waitForExistence(timeout: 18))
    // Screen Sharing can change the key window when it creates the virtual display.
    let target = try marker(in: app, clicked: false)
    target.coordinate.tap()
    let keyboard = app.keyboards.firstMatch
    let left = app.buttons["Left arrow"]
    var laptop = false
    if !left.waitForExistence(timeout: 3) {
      try revealControls(in: app)
      laptop = app.buttons["Trackpad"].exists
      if !laptop { app.buttons["Keyboard"].tap() }
    }
    if !laptop { XCTAssertTrue(keyboard.waitForExistence(timeout: 8)) }
    let up = app.buttons["Up arrow"]
    let down = app.buttons["Down arrow"]
    let right = app.buttons["Right arrow"]
    for key in [left, up, down, right] {
      XCTAssertTrue(key.waitForExistence(timeout: 5))
      XCTAssertTrue(key.isHittable)
      XCTAssertGreaterThanOrEqual(key.frame.height + 0.001, 44)
      XCTAssertGreaterThanOrEqual(key.frame.width + 0.001, 44)
      XCTAssertGreaterThanOrEqual(key.frame.minY + 1, desktop.frame.maxY)
    }
    let origin = try marker(in: app, clicked: false).point
    left.tap()
    let previous = try marker(in: app, clicked: false, leftOf: origin.x - 7).point
    XCTAssertEqual(previous.y, origin.y, accuracy: 5)
    right.tap()
    _ = try marker(in: app, clicked: false, near: origin)
    up.tap()
    let above = try marker(in: app, clicked: false, above: origin.y - 7).point
    XCTAssertEqual(above.x, origin.x, accuracy: 5)
    down.tap()
    _ = try marker(in: app, clicked: false, near: origin)
    down.press(forDuration: 1.2)
    let held = try marker(in: app, clicked: false, below: origin.y + 1.5 * (origin.y - above.y))
    up.tap()
    _ = try marker(in: app, clicked: false, above: held.point.y - 7)
    print("DUO_ARROWS desktop=\(desktop.frame) key=\(left.frame) laptop=\(laptop)")
    if !laptop {
      XCTAssertTrue(keyboard.isHittable)
      try revealControls(in: app)
      XCTAssertTrue(left.waitForNonExistence(timeout: 5))
    }
    tapDisconnect(in: app)
  }

  func testTwoFingerTapRevealsAndHidesControls() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["REMOTE_TEST_EXTERNAL_TOUCH"] == "1",
      "This test needs two contacts on the active Duo display.")
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let desktop = app.descendants(matching: .any)["remote-input-surface"]
    let close = app.buttons["Close menu"]
    XCTAssertTrue(desktop.waitForExistence(timeout: 15))
    XCTAssertFalse(close.exists)
    for visible in [true, false] {
      let frame = desktop.frame
      print(
        "DUO_TWO_FINGER x=\(Int(frame.minX + frame.width * 0.3)) y=\(Int(frame.minY + frame.height * 0.4)) visible=\(visible)"
      )
      let state = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == %@", NSNumber(value: visible)), object: close)
      XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 20), .completed)
    }
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  /// Run ClickTarget with --gestures on the Mac. The marker changes only
  /// after a native scroll view moves or receives a click.
  func testMoveWindowAndScroll() throws {
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    configureSimulatorProfile(in: app)
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let original = try marker(in: app, clicked: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let screenFactor = surface.frame.width / 640
    let resolved = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value MATCHES %@", "[0-9]{2,5} × [0-9]{2,5}"), object: surface
    )
    XCTAssertEqual(XCTWaiter.wait(for: [resolved], timeout: 18), .completed)
    let desktopWidth = try XCTUnwrap(
      (surface.value as? String)?.components(separatedBy: " × ").first.flatMap(Double.init))
    XCTAssertGreaterThan(desktopWidth, 0)
    let macPoint = surface.frame.width / desktopWidth
    // Keep the Mac pointer clear of the color boundary used to locate the window.
    let title = original.coordinate.withOffset(
      CGVector(dx: 35 * screenFactor, dy: -14 * screenFactor))
    let movement = CGVector(dx: 56, dy: 24)
    title.press(forDuration: 0.55, thenDragTo: title.withOffset(movement))
    let destination = CGPoint(x: original.point.x + movement.dx, y: original.point.y + movement.dy)
    let moved = try marker(in: app, clicked: false, near: destination)
    let dx = moved.point.x - original.point.x
    let dy = moved.point.y - original.point.y
    print("DUO_WINDOW_MOVED dx=\(dx) dy=\(dy)")
    XCTAssertEqual(dx, movement.dx, accuracy: 6)
    XCTAssertEqual(dy, movement.dy, accuracy: 6)
    let start = moved.coordinate.withOffset(CGVector(dx: 8 * macPoint, dy: 68 * macPoint))
    start.press(
      forDuration: 0, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -60 * macPoint)))
    _ = try marker(in: app, clicked: true)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testOneFingerPansAfterPinchAndTwoFingersScrollTheMac() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["REMOTE_TEST_PAN"] == "1",
      "Run the Mac scroll target and issue the two-finger swipes at the prompts.")
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    app.launchArguments += ["-remote.displayZoom", "3"]
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let original = try marker(in: app, clicked: false)
    func requestScroll(_ direction: String, at point: CGPoint) {
      print("DUO_PAN_SCROLL \(direction) x=\(Int(point.x)) y=\(Int(point.y + 28))")
    }
    requestScroll("up", at: original.point)
    _ = try marker(in: app, clicked: true)
    surface.pinch(withScale: 1.65, velocity: 2)
    let enlarged = try marker(in: app, clicked: true)
    let delta = CGVector(dx: 48, dy: 32)
    let drag = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
    drag.press(forDuration: 0, thenDragTo: drag.withOffset(delta))
    let destination = CGPoint(x: enlarged.point.x + delta.dx, y: enlarged.point.y + delta.dy)
    let moved = try marker(in: app, clicked: true, near: destination)
    print(
      "DUO_DESKTOP_PAN dx=\(moved.point.x - enlarged.point.x) dy=\(moved.point.y - enlarged.point.y)"
    )
    requestScroll("down", at: moved.point)
    _ = try marker(in: app, clicked: false, near: moved.point)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  private func revealControls(
    in app: XCUIApplication, surface input: XCUIElement? = nil, timeout: TimeInterval = 15
  ) throws {
    let close = app.buttons["Close menu"]
    if close.exists { return }
    let surface = input ?? app.descendants(matching: .any)["remote-input-surface"]
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == YES AND hittable == YES"), object: surface)
    guard XCTWaiter.wait(for: [ready], timeout: timeout) == .completed else {
      print(
        "DUO_VIEWER_STATE surface=\(surface.exists) opening=\(app.staticTexts["Opening desktop…"].exists) reconnect=\(app.buttons["Reconnect"].exists) sidebar=\(app.buttons["Add computer"].exists)"
      )
      let failure = app.staticTexts["session-error"]
      if failure.exists { print("DUO_VIEWER_ERROR \(failure.label)") }
      throw MarkerError.missingSurface
    }
    let edge = surface.coordinate(
      withNormalizedOffset: CGVector(dx: 1 - 12 / surface.frame.width, dy: 0.65))
    let inside = surface.coordinate(withNormalizedOffset: CGVector(dx: 0.84, dy: 0.65))
    edge.press(forDuration: 0, thenDragTo: inside)
    guard close.waitForExistence(timeout: 5) else {
      let status = app.staticTexts["session-error"]
      if status.exists { print("DUO_VIEWER_ERROR \(status.label)") }
      print(
        "DUO_CONTROLS surface=\(surface.exists) hittable=\(surface.isHittable) connecting=\(app.progressIndicators.firstMatch.exists)"
      )
      throw MarkerError.missingControls
    }
  }

  private func tapDisconnect(in app: XCUIApplication) {
    let button = app.buttons["Disconnect"]
    guard button.waitForExistence(timeout: 3) else {
      XCTFail("Disconnect is missing from the session drawer")
      return
    }
    button.tap()
  }

  private func connectSavedMac(in app: XCUIApplication, revealControls: Bool = true) throws {
    let rows = app.descendants(matching: .any).matching(identifier: "saved-computer")
    let saved: XCUIElement
    if let host = ProcessInfo.processInfo.environment["REMOTE_TEST_HOST"] {
      saved = rows.matching(NSPredicate(format: "label CONTAINS[c] %@", host)).firstMatch
    } else {
      saved = rows.firstMatch
    }
    if !saved.waitForExistence(timeout: 3) {
      let sidebar = app.buttons.matching(
        NSPredicate(format: "label CONTAINS[c] 'sidebar' OR identifier CONTAINS[c] 'sidebar'")
      ).firstMatch
      if sidebar.exists { sidebar.tap() }
    }
    guard saved.waitForExistence(timeout: 10) else {
      print(
        "DUO_NAV computers=\(app.navigationBars["Computers"].exists) options=\(app.buttons["Close menu"].exists) reconnect=\(app.buttons["Reconnect"].exists) add=\(app.buttons["Add computer"].exists) alerts=\(app.alerts.count) springboardAlerts=\(XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.count)"
      )
      throw MarkerError.missingSavedMac
    }
    saved.tap()
    if revealControls { try self.revealControls(in: app) }
  }

  func testClickBeforeAndAfterReconnect() throws {
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    #if REMOTE_MEASUREMENT
      app.launchArguments += ["--measure-taps", "-remote.muteAudio", "NO"]
    #endif
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    for connection in 1...2 {
      let initial = try marker(in: app)
      var state = initial.clicked
      for sample in 1...5 {
        initial.coordinate.tap()
        state.toggle()
        #if REMOTE_MEASUREMENT
          let input = app.descendants(matching: .any)["remote-input-surface"]
          let value = try measurement(input, sample: sample)
          print("DUO_SAMPLE connection=\(connection) sample=\(sample) metrics=\(value)")
        #endif
        _ = try marker(in: app, clicked: state)
      }
      try revealControls(in: app)
      tapDisconnect(in: app)
      let reconnect = app.buttons["Reconnect"]
      XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
      if connection == 1 { reconnect.tap() }
    }
  }

  /// Run ClickTarget --edges with an undivided Duo in landscape.
  func testLandscapeKeyboardKeepsMacWindowGeometry() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_TEST_EDGES"] == "1")
    continueAfterFailure = false
    let initialOrientation = XCUIDevice.shared.orientation
    defer {
      if initialOrientation != .unknown { XCUIDevice.shared.orientation = initialOrientation }
    }
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launchArguments += ["-remote.displayZoom", "4"]
    app.launch()
    XCUIDevice.shared.orientation = .landscapeLeft
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(surface.waitForExistence(timeout: 20))
    let landscape = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        MainActor.assumeIsolated { surface.frame.width > surface.frame.height }
      }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 10), .completed)
    let full = surface.frame
    XCTAssertGreaterThan(full.width, full.height)
    func settled(_ phase: String, minimumHeight: Int = 1) throws -> String {
      let matches = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            let size = surface.frame.size
            let pixels =
              (surface.value as? String)?.components(separatedBy: " × ").compactMap(Int.init) ?? []
            guard pixels.count == 2, pixels[1] >= minimumHeight, size.height > 0 else {
              return false
            }
            let aspect = size.width / size.height
            return abs(CGFloat(pixels[0]) - CGFloat(pixels[1]) * aspect) <= 1 + aspect
          }
        }, object: nil)
      let result = XCTWaiter.wait(for: [matches], timeout: 18)
      let resolution = try XCTUnwrap(surface.value as? String)
      print("DUO_KEYBOARD \(phase) pane=\(surface.frame.size) desktop=\(resolution)")
      XCTAssertEqual(result, .completed, "\(phase) desktop \(resolution) in \(surface.frame.size)")
      try checkMacCorners(on: surface)
      _ = try checkMacCircle(on: surface)
      return resolution
    }
    let original = try settled("connected")
    try revealControls(in: app)
    app.buttons["Keyboard"].tap()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    XCTAssertLessThan(surface.frame.maxY, full.maxY)
    _ = try settled("open", minimumHeight: 600)
    let contracted = surface.frame
    try revealControls(in: app)
    XCTAssertTrue(keyboard.exists)
    XCTAssertEqual(surface.frame, contracted)
    app.buttons["Hide keyboard"].tap()
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
    XCTAssertEqual(try settled("closed"), original)
    XCTAssertEqual(surface.frame, full)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  /// The Mac can substitute a mode while the keyboard is open. On dismissal
  /// the original full desktop must return, including its actual window edges.
  func testDismissingKeyboardRestoresMacEdgesAtSavedZoom() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_TEST_EDGES"] == "1")
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let keyboard = app.keyboards.firstMatch
    let resolution = NSPredicate(format: "value MATCHES %@", "[0-9]+ × [0-9]+")
    XCTAssertEqual(
      XCTWaiter.wait(
        for: [XCTNSPredicateExpectation(predicate: resolution, object: surface)],
        timeout: 20), .completed)
    let original = try XCTUnwrap(surface.value as? String)
    let full = surface.frame
    try checkMacCorners(on: surface)
    try revealControls(in: app)
    app.buttons["Keyboard"].tap()
    XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
    let contracted = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        MainActor.assumeIsolated {
          surface.frame.height < full.height && resolution.evaluate(with: surface)
            && surface.value as? String != original
        }
      }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [contracted], timeout: 15), .completed)
    try revealControls(in: app)
    app.buttons["Hide keyboard"].tap()
    XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
    let restored = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", original), object: surface)
    XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
    XCTAssertEqual(surface.frame, full)
    try checkMacCorners(on: surface)
    _ = try checkMacCircle(on: surface)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testKeyboardReturnsToTheOriginalDesktop() throws {
    try checkKeyboard(rotate: false)
  }

  func testRotationAndKeyboardReturnToTheOriginalDesktop() throws {
    try checkKeyboard(rotate: true)
  }

  func testMagnifiedRotationAndKeyboardReturnToTheOriginalDesktop() throws {
    try checkKeyboard(rotate: true, zoom: 4)
  }

  private func checkKeyboard(rotate: Bool, zoom: Int? = nil) throws {
    try XCTSkipUnless(
      !rotate || ProcessInfo.processInfo.environment["REMOTE_TEST_ROTATION"] == "1",
      "Turn the Duo or use Simulator’s rotation controls at the two DUO_TURN prompts.")
    continueAfterFailure = false
    let app = XCUIApplication()
    if let zoom { app.launchArguments += ["-remote.displayZoom", String(zoom)] }
    configureSimulatorProfile(in: app)
    app.launch()
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    if app.descendants(matching: .any)["saved-computer"].firstMatch.waitForExistence(timeout: 3) {
      try connectSavedMac(in: app, revealControls: false)
    }
    XCTAssertTrue(surface.waitForExistence(timeout: 25))
    defer {
      if surface.isHittable, (try? revealControls(in: app)) != nil { tapDisconnect(in: app) }
    }
    func check(_ label: String, landscape: Bool? = nil, typing: Bool = false) throws -> CGSize {
      let matching = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            let pane = surface.frame.size
            guard surface.isHittable, pane.height > 0,
              typing || landscape == nil || (pane.width > pane.height) == landscape,
              app.keyboards.firstMatch.exists == typing,
              let size = (surface.value as? String)?.components(separatedBy: " × ").compactMap(
                Int.init),
              size.count == 2
            else { return false }
            let aspect = pane.width / pane.height
            return abs(CGFloat(size[0]) - CGFloat(size[1]) * aspect) <= 1 + aspect
          }
        }, object: nil)
      let result = XCTWaiter.wait(for: [matching], timeout: 45)
      let pane = surface.frame.size
      print("DUO_UI_TRANSITION \(label) pane=\(pane) matched=\(result == .completed)")
      guard result == .completed else { throw MarkerError.missingSurface }
      return pane
    }
    let original = try check("start")
    let wide = original.width > original.height
    if rotate { print("DUO_TURN rotate") }
    let rotated = rotate ? try check("rotate", landscape: !wide) : original
    let landscape = rotated.width > rotated.height
    try revealControls(in: app)
    app.buttons["Keyboard"].tap()
    let typing = try check("show", landscape: landscape, typing: true)
    XCTAssertLessThan(typing.height, rotated.height)
    try revealControls(in: app)
    app.buttons["Hide keyboard"].tap()
    XCTAssertEqual(try check("hide", landscape: landscape), rotated)
    if rotate {
      print("DUO_TURN return")
      XCTAssertEqual(try check("return", landscape: wide), original)
    }
  }

  func testMatchedDesktopAfterInterfaceRotation() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["REMOTE_TEST_ROTATION"] == "1",
      "Rotate the selected Duo at the prompts to run the interface rotation test.")
    continueAfterFailure = false
    let app = XCUIApplication()
    configureSimulatorProfile(in: app)
    app.launchArguments += ["-remote.displayZoom", "4"]
    app.launch()
    try connectSavedMac(in: app, revealControls: false)
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    XCTAssertTrue(surface.waitForExistence(timeout: 30))
    let scale = surface.screenshot().image.scale / 4
    let checkEdges = ProcessInfo.processInfo.environment["REMOTE_TEST_EDGES"] == "1"
    var previous: CGSize?
    var previousDiameter: CGFloat = 0
    for phase in ["initial", "rotate", "restore"] {
      print("DUO_CHECK_PANE \(phase)")
      let prior = previous
      if checkEdges, let prior {
        let changed = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in MainActor.assumeIsolated { surface.frame.size != prior }
          },
          object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 20), .completed)
        XCTAssertTrue(surface.isHittable)
        let diameter = try checkMacCircle(on: surface, transitioning: true)
        let size = surface.frame.size
        let fill = max(size.width / prior.width, size.height / prior.height)
        XCTAssertLessThanOrEqual(diameter, previousDiameter * fill + 3)
      }
      let fitted = NSPredicate { _, _ in
        MainActor.assumeIsolated {
          let size = surface.frame.size
          guard size != prior, size.width > 0, size.height > 0,
            let dimensions = (surface.value as? String)?.components(separatedBy: " × ").compactMap(
              Int.init),
            dimensions.count == 2
          else { return false }
          return abs(CGFloat(dimensions[0]) - size.width * scale) <= 1
            && abs(CGFloat(dimensions[1]) - size.height * scale) <= 1
        }
      }
      let ready = XCTNSPredicateExpectation(predicate: fitted, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
      if checkEdges {
        previousDiameter = try checkMacCircle(on: surface)
        try checkMacCorners(on: surface)
      }
      previous = surface.frame.size
      print(
        "DUO_ROTATED_DESKTOP pane=\(surface.frame.size) desktop=\(surface.value as? String ?? "")")
    }
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testMacSoundControlAndReconnect() throws {
    let app = XCUIApplication()
    app.launch()
    try connectSavedMac(in: app)
    let sound = app.switches["mac-sound"]
    XCTAssertTrue(sound.waitForExistence(timeout: 5))
    let original = try XCTUnwrap(sound.value as? String)
    XCTAssertTrue(["0", "1"].contains(original))
    let opposite = original == "1" ? "0" : "1"
    sound.tap()
    XCTAssertEqual(sound.value as? String, opposite)
    tapDisconnect(in: app)
    let reconnect = app.buttons["Reconnect"]
    XCTAssertTrue(reconnect.waitForExistence(timeout: 10))
    reconnect.tap()
    try revealControls(in: app, timeout: 30)
    XCTAssertEqual(sound.value as? String, opposite)
    sound.tap()
    XCTAssertEqual(sound.value as? String, original)
    tapDisconnect(in: app)
  }

  func testFPSAndMatchDuoResolution() throws {
    let app = XCUIApplication()
    app.launch()
    try connectSavedMac(in: app)
    let close = app.buttons["Close menu"]
    XCTAssertTrue(close.waitForExistence(timeout: 10))
    let fps = app.staticTexts["desktop-fps"]
    let wasOn = fps.exists
    for enabled in [!wasOn, wasOn] {
      app.buttons["Display"].tap()
      app.switches["Show FPS"].tap()
      app.buttons["Back"].tap()
      let state = XCTNSPredicateExpectation(
        predicate: NSPredicate(format: "exists == %@", NSNumber(value: enabled)), object: fps)
      XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 5), .completed)
    }
    app.buttons["Fit desktop"].tap()
    let fit = app.buttons["Fit desktop"]
    let surface = app.descendants(matching: .any)["remote-input-surface"]

    var previous: String?
    for layout in 0...1 {
      if layout == 1 {
        app.buttons["Show computers"].tap()
        XCTAssertTrue(app.buttons["Add computer"].waitForExistence(timeout: 5))
        try revealControls(in: app)
      }
      let fitted = NSPredicate { _, _ in
        MainActor.assumeIsolated {
          guard fit.exists else { return false }
          let dims = fit.matchedResolution.components(separatedBy: " × ").compactMap(Int.init)
          let size = surface.frame.size
          let scale = min(
            XCUIScreen.main.screenshot().image.scale, 4096 / max(size.width, size.height))
          return dims.count == 2 && abs(CGFloat(dims[0]) - size.width * scale) <= 3
            && abs(CGFloat(dims[1]) - size.height * scale) <= 3
        }
      }
      guard
        XCTWaiter.wait(
          for: [XCTNSPredicateExpectation(predicate: fitted, object: nil)], timeout: 12)
          == .completed
      else {
        let size = surface.frame.size
        print(
          "DUO_SIZE_MISMATCH canvas=\(size) scale=\(XCUIScreen.main.screenshot().image.scale) confirmed=\(fit.exists ? fit.matchedResolution : "unavailable")"
        )
        XCTFail("The Mac did not match the visible Duo canvas")
        return
      }
      previous = fit.matchedResolution
      print("DUO_MATCHED_CANVAS layout=\(layout) confirmed=\(fit.matchedResolution)")
    }
    app.buttons["Display"].tap()
    app.switches["Match screen size"].tap()
    app.buttons["Back"].tap()
    XCTAssertTrue(fit.matchedResolution.isEmpty)
    app.buttons["Display"].tap()
    app.switches["Match screen size"].tap()
    app.buttons["Back"].tap()
    let matched = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "value == %@", try XCTUnwrap(previous)), object: fit)
    XCTAssertEqual(XCTWaiter.wait(for: [matched], timeout: 8), .completed)
    app.buttons["Hide computers"].tap()
    try revealControls(in: app)
    tapDisconnect(in: app)
    let reconnect = app.buttons["Reconnect"]
    XCTAssertTrue(reconnect.waitForExistence(timeout: 10))
    reconnect.tap()
    _ = try marker(in: app)
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  /// Run the Mac target with --orientation. Its four corners are red, green,
  /// blue and yellow in reading order.
  func testMacDesktopStaysUprightWhenZoomChanges() throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["REMOTE_TEST_ORIENTATION"] == "1")
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    app.launch()
    try connectSavedMac(in: app)
    let fit = app.buttons["Fit desktop"]
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let slider = app.sliders["desktop-zoom"]
    func checkCorners() throws {
      let resolution = fit.matchedResolution
      app.buttons["Close menu"].tap()
      try checkMacCorners(on: surface)
      print("DUO_ORIENTATION desktop=\(resolution)")
    }
    fit.tap()
    let native = XCUIScreen.main.screenshot().image.scale
    func settled(atZoom zoom: CGFloat) -> Bool {
      let dimensions = fit.matchedResolution.components(separatedBy: " × ").compactMap(Double.init)
      guard dimensions.count == 2 else { return false }
      let pane = surface.frame.size
      let scale =
        min(
          native, 4096 / max(pane.width, pane.height),
          sqrt(8_912_896 / (pane.width * pane.height))) / zoom
      return zip(dimensions, [pane.width * scale, pane.height * scale]).allSatisfy {
        abs($0 - $1) <= 1 + 0.006 * $1
      }
    }
    func waitForZoom(_ zoom: CGFloat) throws {
      let expected = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated { settled(atZoom: zoom) }
        }, object: nil)
      guard XCTWaiter.wait(for: [expected], timeout: 18) == .completed else {
        XCTFail("The virtual desktop did not reach the selected zoom.")
        throw MarkerError.missingResolution
      }
    }
    try waitForZoom(1)
    let original = fit.matchedResolution
    try checkCorners()
    try revealControls(in: app)
    slider.adjust(toNormalizedSliderPosition: 0.8)
    let spoken = try XCTUnwrap(slider.value as? String)
    let percent = try XCTUnwrap(Double(spoken.filter(\.isNumber)))
    try waitForZoom(percent / 100)
    XCTAssertNotEqual(fit.matchedResolution, original)
    try checkCorners()
    let target = try marker(in: app)
    target.coordinate.tap()
    _ = try marker(in: app, clicked: !target.clicked)
    try revealControls(in: app)
    fit.tap()
    try waitForZoom(1)
    XCTAssertEqual(fit.matchedResolution, original)
    try checkCorners()
    try revealControls(in: app)
    tapDisconnect(in: app)
  }

  func testZoomInCurrentPane() throws {
    let app = XCUIApplication()
    app.launchArguments += ["-remote.desktopTouchMode", "direct"]
    app.launch()
    try connectSavedMac(in: app)
    let close = app.buttons["Close menu"]
    XCTAssertTrue(close.waitForExistence(timeout: 10))
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let fit = app.buttons["Fit desktop"]
    let screen = XCUIScreen.main
    let slider = app.sliders["desktop-zoom"]
    func sliderPercent() throws -> Double {
      let value = try XCTUnwrap(slider.value as? String)
      return try XCTUnwrap(Double(value.filter { $0.isNumber }))
    }
    let savedPercent = try sliderPercent()
    let savedPosition = slider.normalizedSliderPosition
    defer {
      if close.exists {
        if savedPercent == 100 {
          fit.tap()
        } else {
          slider.adjust(toNormalizedSliderPosition: savedPercent == 500 ? 1 : savedPosition)
        }
        tapDisconnect(in: app)
      }
    }
    fit.tap()
    let bounds = surface.frame
    let native = min(screen.screenshot().image.scale, 4096 / max(bounds.width, bounds.height))
    func confirmed(density: CGFloat, tolerance: CGFloat = 0) throws -> String {
      let matches = NSPredicate { _, _ in
        MainActor.assumeIsolated {
          guard fit.exists else { return false }
          let pixels = fit.matchedResolution.components(separatedBy: " × ").compactMap(Int.init)
          return pixels.count == 2
            && abs(CGFloat(pixels[0]) - bounds.width * density) <= 3 + bounds.width * density
              * tolerance
            && abs(CGFloat(pixels[1]) - bounds.height * density) <= 3 + bounds.height * density
              * tolerance
        }
      }
      guard
        XCTWaiter.wait(
          for: [XCTNSPredicateExpectation(predicate: matches, object: nil)], timeout: 15)
          == .completed
      else {
        XCTFail(
          "Expected pane \(bounds.size) at density \(density), received \(fit.exists ? fit.matchedResolution : "no size")"
        )
        throw MarkerError.missingResolution
      }
      return fit.matchedResolution
    }
    let fullSize = try confirmed(density: native)
    slider.adjust(toNormalizedSliderPosition: 1)
    XCTAssertEqual(try sliderPercent(), 500)
    let enlarged = try confirmed(density: native / 5)
    XCTAssertNotEqual(fullSize, enlarged)
    close.tap()
    let initial = try marker(in: app)
    initial.coordinate.tap()
    _ = try marker(in: app, clicked: !initial.clicked)
    try assertDesktopEdges(on: screen, bounds: bounds)
    try revealControls(in: app)
    slider.adjust(toNormalizedSliderPosition: 0.45)
    let percent = try sliderPercent()
    // The slider's accessibility value rounds to a whole percent.
    let intermediate = try confirmed(
      density: native * 100 / percent,
      tolerance: 0.5 / percent)
    slider.adjust(toNormalizedSliderPosition: 0)
    let lowestPercent = try sliderPercent()
    let wider = try confirmed(density: native * 100 / lowestPercent, tolerance: 0.5 / lowestPercent)
    print(
      "DUO_ZOOM pane=\(bounds.size) native=\(fullSize) middle=\(intermediate) zoomIn=\(enlarged) zoomOut=\(wider)"
    )
    app.buttons["Fit desktop"].tap()
    _ = try confirmed(density: native)
  }

  /// Change the selected physical device's pose in Device Hub at each prompt.
  func testZoomAcrossDevicePoses() throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["REMOTE_TEST_POSES"] == "1",
      "Set TEST_RUNNER_REMOTE_TEST_POSES=1 to run the live hinge test.")
    let app = XCUIApplication()
    app.launch()
    try connectSavedMac(in: app)
    let close = app.buttons["Close menu"]
    XCTAssertTrue(close.waitForExistence(timeout: 15))
    let slider = app.sliders["desktop-zoom"]
    slider.adjust(toNormalizedSliderPosition: 0.45)
    let label = try XCTUnwrap(slider.value as? String)
    let percent = try XCTUnwrap(Double(label.filter { $0.isNumber }))
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let fit = app.buttons["Fit desktop"]
    let native = XCUIScreen.main.screenshot().image.scale
    var previous: CGSize?
    for pose in ["starting", "closed", "partially open", "open"] {
      let before = previous
      print("DUO_POSE_WAIT \(pose)")
      let confirmed = NSPredicate { _, _ in
        MainActor.assumeIsolated {
          guard surface.exists, fit.exists else { return false }
          let size = surface.frame.size
          if let before, abs(before.width - size.width) < 8 && abs(before.height - size.height) < 8
          {
            return false
          }
          let pixels = fit.matchedResolution.components(separatedBy: " × ").compactMap(Int.init)
          guard pixels.count == 2, min(size.width, size.height) > 0 else { return false }
          let limit = 4096 / max(size.width, size.height)
          let base = min(limit, native)
          let density = min(limit, base / (percent / 100))
          return abs(CGFloat(pixels[0]) - size.width * density) <= size.width * density * 0.006 + 1
            && abs(CGFloat(pixels[1]) - size.height * density) <= size.height * density * 0.006 + 1
        }
      }
      guard
        XCTWaiter.wait(
          for: [XCTNSPredicateExpectation(predicate: confirmed, object: nil)], timeout: 55)
          == .completed
      else {
        XCTFail("Missing confirmed desktop after switching to \(pose)")
        return
      }
      previous = surface.frame.size
      print(
        "DUO_POSE_CONFIRMED \(pose) pane=\(surface.frame.size) pixels=\(fit.matchedResolution) zoom=\(label)"
      )
      app.buttons["Close menu"].tap()
      try assertDesktopEdges(on: .main, bounds: surface.frame)
      try revealControls(in: app)
    }
    app.buttons["Fit desktop"].tap()
    tapDisconnect(in: app)
    XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 12))
  }

  // Sample the opaque Mac fixture at all four edges. The Mac menu bar
  // and Duo controls occupy the corners, so sample inside each edge.
  private func checkMacCircle(on surface: XCUIElement, transitioning: Bool = false) throws
    -> CGFloat
  {
    // The inactive cover can be XCUIScreen.main in a Duo simulator.
    let shot = surface.screenshot()
    let pixels = try DesktopScreenshot(shot.image)
    let circle = try XCTUnwrap(pixels.magentaBounds())
    if !transitioning {
      XCTAssertGreaterThan(circle.width, min(pixels.size.width, pixels.size.height) * 0.08)
    }
    XCTAssertEqual(circle.width, circle.height, accuracy: 3)
    print("DUO_CIRCLE diameter=\(Int(circle.width))×\(Int(circle.height)) screen=\(pixels.size)")
    return circle.width
  }

  private func checkMacCorners(on surface: XCUIElement) throws {
    let pixels = try DesktopScreenshot(surface.screenshot().image)
    // The system status capsule can obscure a single probe near the top-right corner.
    // Each quadrant must have its own expected color at a majority of the sampled points.
    for (top, bottom, left, right, expected) in [
      (0.15, 0.18, 0.12, 0.16, 4), (0.15, 0.18, 0.82, 0.86, 2),
      (0.82, 0.86, 0.12, 0.16, 1), (0.82, 0.86, 0.82, 0.86, 6),
    ] {
      var matches = 0
      for y in [top, bottom] {
        for x in [left, right] {
          let pixel = try pixels.rgb(
            at: CGPoint(x: pixels.size.width * x, y: pixels.size.height * y))
          let mask = (pixel.x > 128 ? 4 : 0) | (pixel.y > 128 ? 2 : 0) | (pixel.z > 128 ? 1 : 0)
          if mask == expected { matches += 1 }
        }
      }
      guard matches >= 3 else {
        XCTFail(
          "Expected quadrant color \(expected) at three or more of four probes, found \(matches)")
        throw MarkerError.orientation
      }
    }
  }

  private func assertDesktopEdges(on screen: XCUIScreen, bounds: CGRect) throws {
    let screenshot = try DesktopScreenshot(screen.screenshot().image)
    for point in [
      CGPoint(x: bounds.minX + 2, y: bounds.midY),
      CGPoint(x: bounds.maxX - 2, y: bounds.midY),
      CGPoint(x: bounds.midX, y: bounds.minY + 2),
      CGPoint(x: bounds.midX, y: bounds.maxY - 2),
    ] {
      let rgb = try screenshot.rgb(at: point)
      XCTAssertGreaterThan(max(rgb[0], rgb[1], rgb[2]), 16, "Empty desktop edge at \(point)")
    }
  }

  func testPresentedFPSDuringMacMotion() async throws {
    try XCTSkipUnless(
      ProcessInfo.processInfo.environment["REMOTE_TEST_MOTION"] == "1",
      "Play a video or run the animated click target on the saved Mac.")
    let app = XCUIApplication()
    app.launch()
    try connectSavedMac(in: app)
    let close = app.buttons["Close menu"]
    XCTAssertTrue(close.waitForExistence(timeout: 15))
    let fps = app.staticTexts["desktop-fps"]
    let enabled = fps.exists
    if !enabled {
      app.buttons["Display"].tap()
      app.switches["Show FPS"].tap()
      app.buttons["Back"].tap()
    }
    defer {
      if !enabled {
        app.buttons["Display"].tap()
        app.switches["Show FPS"].tap()
        app.buttons["Back"].tap()
      }
      tapDisconnect(in: app)
    }
    XCTAssertTrue(fps.waitForExistence(timeout: 5))
    let clock = ContinuousClock()
    let start = clock.now
    var samples: [Int] = []
    for interval in 1...5 {
      try await clock.sleep(until: start + .seconds(interval))
      let count = try XCTUnwrap(Int(fps.label.split(separator: " ").first ?? ""))
      samples.append(count)
    }
    let fit = app.buttons["Fit desktop"]
    print("DUO_MOTION fps=\(samples) pixels=\(fit.exists ? fit.matchedResolution : "fixed")")
    app.buttons["Display"].tap()
    let resolution = app.staticTexts["desktop-resolution"]
    XCTAssertTrue(resolution.waitForExistence(timeout: 5))
    let milliseconds = app.descendants(matching: .any)["desktop-render-time"]
    var times: [String] = []
    for _ in 0..<5 {
      if let value = milliseconds.value as? String, value.hasSuffix(" ms") { times.append(value) }
      try await clock.sleep(for: .seconds(1))
    }
    print("DUO_DISPLAY size=\(resolution.label) frame_to_screen=\(times)")
    app.buttons["Back"].tap()
    XCTAssertFalse(times.isEmpty)
    XCTAssertTrue(samples.allSatisfy { $0 > 0 })
  }

  #if REMOTE_MEASUREMENT
    func testDragPresentsLocalFramesAndCommitsOnce() throws {
      let app = XCUIApplication()
      app.launchArguments.append("--measure-slider")
      configureSimulatorProfile(in: app)
      app.launch()
      try connectSavedMac(in: app)
      let close = app.buttons["Close menu"]
      guard close.waitForExistence(timeout: 15) else {
        let error = app.staticTexts["session-error"]
        XCTFail(error.exists ? error.label : "Desktop did not open")
        return
      }
      app.buttons["Fit desktop"].tap()
      let slider = app.sliders["desktop-zoom"]
      XCTAssertTrue(slider.waitForExistence(timeout: 5))
      for (destination, velocity, increasing) in [
        (0.82, XCUIGestureVelocity.slow, true), (0.18, .fast, false),
      ] {
        let before = try XCTUnwrap(slider.value as? String)
        let thumb = try XCTUnwrap(before.split(separator: " ").last.flatMap { Double($0) })
        let bounds = slider.frame
        print("DUO_TRACK from=\(thumb) to=\(destination) bounds=\(bounds)")
        let start = slider.coordinate(withNormalizedOffset: CGVector(dx: thumb, dy: 0.5))
        let end = slider.coordinate(withNormalizedOffset: CGVector(dx: destination, dy: 0.5))
        start.press(
          forDuration: 0.1, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0.24)
        guard slider.exists else {
          let connected = close.exists
          let failed = app.staticTexts["Connection stopped"].exists
          let reconnect = app.buttons["Reconnect"].exists
          XCTFail(
            "Zoom control disappeared. Connected \(connected), failed \(failed), reconnect \(reconnect)."
          )
          return
        }
        let text = try XCTUnwrap(slider.value as? String)
        let fields = text.split(separator: " ").compactMap { Double($0) }
        print("DUO_SLIDER increasing=\(increasing) counters=\(text)")
        guard fields.count == 8 else {
          XCTFail("Missing gesture measurements")
          return
        }
        XCTAssertGreaterThan(fields[1], 1)
        #if !targetEnvironment(simulator)
          XCTAssertGreaterThan(fields[2], 1)
          XCTAssertTrue(increasing ? fields[5] > 1 : fields[5] < 1)
        #endif
        XCTAssertEqual(fields[3], 0)
        XCTAssertEqual(fields[4], 1)
        XCTAssertGreaterThan(fields[6], 0)
      }
      app.buttons["Fit desktop"].tap()
      tapDisconnect(in: app)
      XCTAssertTrue(app.buttons["Reconnect"].waitForExistence(timeout: 12))
    }

    private func measurement(_ element: XCUIElement, sample: Int) throws -> String {
      let ready = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            guard let text = element.value as? String else { return false }
            let fields = text.split(separator: " ")
            return fields.count == 10 && Int(fields[0]) == sample
              && fields.dropFirst().allSatisfy { Double($0)?.isFinite == true }
          }
        }, object: nil)
      guard XCTWaiter.wait(for: [ready], timeout: 14) == .completed,
        let value = element.value as? String
      else {
        let state = element.value as? String ?? ""
        let fields = state.split(separator: " ")
        if fields.first == "awaiting-change", fields.count == 3, let x = Int(fields[1]),
          let y = Int(fields[2])
        {
          print("DUO_MARKER_TOUCH x=\(x) y=\(y)")
        }
        print(
          "DUO_TIMING_STATE phase=\(["presented", "presented-detail", "presented-dark", "awaiting-change", "awaiting-presentation", "render-queued", "render-completed", "timestamp-unavailable"].contains(state) ? state : "no marker result")"
        )
        throw MarkerError.missingTiming
      }
      return value
    }

    func testClickOnFirstPresentedDesktop() throws {
      let app = XCUIApplication()
      app.launchArguments += ["--measure-first-presentation", "-remote.muteAudio", "NO"]
      app.launch()
      try connectSavedMac(in: app, revealControls: false)
      let attempts = 5
      for attempt in 1...attempts {
        let input = app.descendants(matching: .any)["remote-input-surface"]
        let value = try measurement(input, sample: 1)
        print("DUO_FIRST_PRESENTATION connection=\(attempt) metrics=\(value)")
        try revealControls(in: app)
        tapDisconnect(in: app)
        let reconnect = app.buttons["Reconnect"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 5))
        if attempt < attempts { reconnect.tap() }
      }
    }
  #endif

  private func marker(
    in app: XCUIApplication, clicked: Bool? = nil, near destination: CGPoint? = nil,
    rightOf: CGFloat? = nil, leftOf: CGFloat? = nil, above: CGFloat? = nil, below: CGFloat? = nil,
    pointerFixture: Bool = false
  ) throws -> (
    coordinate: XCUICoordinate, clicked: Bool, point: CGPoint
  ) {
    var match: (CGPoint, Bool)?
    var lastCandidate: CGPoint?
    let surface = app.descendants(matching: .any)["remote-input-surface"]
    let pointerRegion = pointerFixture ? surface.frame : nil
    let visible = NSPredicate { _, _ in
      MainActor.assumeIsolated {
        // The cover display can remain the main screen while the fixture is on the inner display.
        let screens = pointerFixture ? XCUIScreen.screens : [.main]
        for screen in screens {
          let image = screen.screenshot().image
          for state in clicked.map({ [$0] }) ?? [false, true] {
            if let point = Self.findMarker(image, clicked: state, pointerRegion: pointerRegion) {
              lastCandidate = point
              if let rightOf, point.x < rightOf { continue }
              if let leftOf, point.x > leftOf { continue }
              if let above, point.y > above { continue }
              if let below, point.y < below { continue }
              if let destination,
                abs(point.x - destination.x) > 6 || abs(point.y - destination.y) > 6
              {
                continue
              }
              match = (point, state)
              break
            }
          }
          if match != nil { break }
        }
        return match != nil
      }
    }
    let ready = XCTNSPredicateExpectation(predicate: visible, object: nil)
    guard XCTWaiter.wait(for: [ready], timeout: 12) == .completed, let match else {
      if let destination {
        print(
          "DUO_MARKER_POSITION expected=\(destination) observed=\(String(describing: lastCandidate))"
        )
      }
      print(
        "DUO_MARKER_MISSING connected=\(app.buttons["Close menu"].exists) disconnected=\(app.buttons["Reconnect"].exists)"
      )
      let error = app.staticTexts["session-error"]
      if error.exists { print("DUO_VIEWER_ERROR \(error.label)") }
      if pointerFixture {
        print(
          "DUO_POINTER_TARGET last=\(String(describing: lastCandidate)) rightOf=\(String(describing: rightOf)) leftOf=\(String(describing: leftOf))"
        )
      }
      throw MarkerError.missing(clicked: clicked)
    }
    if pointerFixture { print("DUO_POINTER_SAMPLE point=\(match.0) clicked=\(match.1)") }
    let bounds = surface.frame
    guard bounds.contains(match.0) else { throw MarkerError.missing(clicked: clicked) }
    let offset = CGVector(
      dx: (match.0.x - bounds.minX) / bounds.width,
      dy: (match.0.y - bounds.minY) / bounds.height)
    return (surface.coordinate(withNormalizedOffset: offset), match.1, match.0)
  }

  private enum MarkerError: Error {
    case missing(clicked: Bool?)
    case missingSavedMac
    case missingResolution
    case missingSurface, missingControls, orientation
    case missingTiming
  }

  // Match adjacent colored halves with a shared edge. Never persist screenshot data.
  private static func findMarker(_ image: UIImage, clicked: Bool, pointerRegion: CGRect?)
    -> CGPoint?
  {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let size = CGSize(width: 640, height: 640 * image.size.height / image.size.width)
    let normalized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    guard let source = normalized.cgImage else { return nil }
    let width = 640
    let height = width * source.height / source.width
    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let bitmap = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
      let data = bitmap.data?.assumingMemoryBound(to: UInt8.self)
    else { return nil }
    bitmap.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
    func isLeft(_ offset: Int) -> Bool {
      let r = data[offset]
      let g = data[offset + 1]
      let b = data[offset + 2]
      return clicked
        ? (Int(g) - Int(r) > 55 && Int(g) - Int(b) > 45)
        : (Int(r) - Int(g) > 60 && Int(b) - Int(g) > 40)
    }
    func isRight(_ offset: Int) -> Bool {
      let red = Int(data[offset])
      return Int(data[offset + 1]) - red > 50 && Int(data[offset + 2]) - red > 75
    }
    if let pointerRegion {
      // Inspect the desktop in either a full-window or divided layout.
      let scale = CGFloat(width) / image.size.width
      let region = pointerRegion.applying(CGAffineTransform(scaleX: scale, y: scale))
        .intersection(CGRect(x: 0, y: 0, width: width, height: height))
      guard !region.isEmpty else { return nil }
      var left = CGPoint.zero
      var right = CGPoint.zero
      var leftCount = 0
      var rightCount = 0
      for y in stride(from: Int(region.minY), to: Int(region.maxY), by: 2) {
        for x in stride(from: Int(region.minX), to: Int(region.maxX), by: 2) {
          let index = (y * width + x) * 4
          if isLeft(index) {
            left.x += CGFloat(x)
            left.y += CGFloat(y)
            leftCount += 1
          } else if isRight(index) {
            right.x += CGFloat(x)
            right.y += CGFloat(y)
            rightCount += 1
          }
        }
      }
      guard leftCount >= 12, rightCount >= 12 else { return nil }
      return CGPoint(
        x: (left.x / CGFloat(leftCount) + right.x / CGFloat(rightCount)) * image.size.width
          / CGFloat(2 * width),
        y: (left.y / CGFloat(leftCount) + right.y / CGFloat(rightCount)) * image.size.height
          / CGFloat(2 * height))
    }
    for y in stride(from: 3, to: height - 15, by: 3) {
      for x in 4..<(width - 5) {
        let offset = (y * width + x) * 4
        if isLeft(offset - 12), isLeft(offset - 4), isRight(offset + 4),
          isRight(offset + 12), isLeft(offset - 12 + width * 48),
          isRight(offset + 12 + width * 48)
        {
          return CGPoint(
            x: (CGFloat(x) - 2) * image.size.width / CGFloat(width),
            y: CGFloat(y + 7) * image.size.height / CGFloat(height))
        }
      }
    }
    return nil
  }
}

@MainActor
private struct DesktopScreenshot {
  let size: CGSize
  private let image: CGImage
  private let pixel: CGContext

  init(_ screenshot: UIImage) throws {
    // Device screenshots can store landscape content with a rotation tag.
    size = screenshot.size
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      screenshot.draw(at: .zero)
    }
    image = try XCTUnwrap(upright.cgImage)
    let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    pixel = try XCTUnwrap(
      CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
  }

  func magentaBounds() throws -> CGRect? {
    let width = image.width
    let height = image.height
    let colorSpace = try XCTUnwrap(pixel.colorSpace)
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: pixel.bitmapInfo.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let bytes = try XCTUnwrap(context.data?.assumingMemoryBound(to: UInt8.self))
    var left = width
    var right = -1
    var top = height
    var bottom = -1
    for y in 0..<height {
      for x in 0..<width {
        let i = (y * width + x) * 4
        if bytes[i] > 160, bytes[i + 1] < 100, bytes[i + 2] > 160 {
          left = min(left, x)
          right = max(right, x)
          top = min(top, y)
          bottom = max(bottom, y)
        }
      }
    }
    guard left <= right else { return nil }
    return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
  }

  func rgb(at point: CGPoint) throws -> SIMD3<UInt8> {
    let area = CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)
    let sample = try XCTUnwrap(image.cropping(to: area))
    pixel.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let bytes = try XCTUnwrap(pixel.data?.assumingMemoryBound(to: UInt8.self))
    return SIMD3(bytes[0], bytes[1], bytes[2])
  }
}

extension XCUIElement {
  fileprivate var matchedResolution: String { value as? String ?? "" }
}

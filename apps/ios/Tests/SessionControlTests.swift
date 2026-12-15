import UIKit
import XCTest

@testable import Weitweg

final class SessionControlTests: XCTestCase {
  func testResizeConfirmationRequiresTheCurrentRequestAndAnnouncement() {
    var resize = DesktopResizeNegotiator()
    let first = DesktopMode(logical: CGSize(width: 800, height: 600))
    let second = DesktopMode(logical: CGSize(width: 400, height: 300), retina: true)
    resize.request(first, currentSize: .zero)
    resize.accept(first)
    resize.request(second, currentSize: first.pixels)
    resize.accept(second)
    XCTAssertEqual(resize.confirmed, first)
    resize.reject(first)
    XCTAssertEqual(resize.pending, second)
    resize.announce()
    resize.accept(second)
    XCTAssertEqual(resize.confirmed, second)
    XCTAssertNil(resize.pending)
  }

  @MainActor
  func testDisplayRestoresTheOriginalModeAfterHostAcknowledgement() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    display.receivedGeometry(width: 120, height: 80, canResize: true, requested: nil)
    let pane = try XCTUnwrap(DesktopPane(size: CGSize(width: 80, height: 60), nativeScale: 1))
    display.updateDisplay(pane)
    XCTAssertEqual(host.commands, [.resize(width: 80, height: 60)])
    display.receivedGeometry(width: 80, height: 60, canResize: true, requested: nil)
    XCTAssertNotNil(display.pendingMode)
    display.sourcePictureChanged(pane.size)
    XCTAssertNil(display.pendingMode)
    host.displayActivity = .restoring
    display.restore()
    XCTAssertEqual(host.commands.last, .resize(width: 120, height: 80))
    display.receivedGeometry(width: 120, height: 80, canResize: true, requested: nil)
    XCTAssertEqual(host.commands.last, .finish)
    XCTAssertNil(display.pendingMode)
  }

  @MainActor
  func testColdConnectUsesOnlyThisComputersConfirmedDensity() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let profile = UUID()
    let pane = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 951, height: 669), nativeScale: 3, singleHEVCPicture: true))
    let accepted = DesktopMode(logical: pane.pixels(at: 4))
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 4
    preferences.remember(accepted, for: profile)
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    display.connected(to: profile)
    display.updateDisplay(pane)
    XCTAssertEqual(display.initialMode, accepted)
    preferences.rememberCreationMismatch(accepted, for: profile)
    let reopened = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    reopened.host = host
    reopened.connected(to: profile)
    reopened.updateDisplay(pane)
    XCTAssertEqual(reopened.initialMode, DesktopMode(logical: pane.pixels(at: 1)))
    display.connected(to: UUID())
    XCTAssertEqual(display.initialMode, DesktopMode(logical: accepted.logical, retina: true))
  }

  @MainActor
  func testKeyboardAnimationRequestsOnlyItsDestinationAndKeepsTheOldSourceDistinct() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let full = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 600), nativeScale: 1))
    let halfway = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 500), nativeScale: 1))
    let end = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 400), nativeScale: 1))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(full, destination: end)
    display.layout(halfway, destination: end)
    display.layout(end, destination: nil)
    XCTAssertEqual(host.commands, [.resize(width: 800, height: 400)])
    XCTAssertFalse(display.acceptsOpeningPicture(full.size))
    XCTAssertTrue(display.acceptsOpeningPicture(end.size))
    display.receivedGeometry(width: 800, height: 400, canResize: true, requested: nil)
    display.sourcePictureChanged(end.size)
    XCTAssertNil(display.pendingMode)
    XCTAssertEqual(display.sizeBeforeRequest, full.size)
  }

  func testOneFingerSwipeLatchesMenuOrDesktopDestination() {
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
    var swipe = DesktopSwipe()
    swipe.begin(at: CGPoint(x: 315, y: 20), in: bounds, relative: true, magnified: true)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 311, y: 22)), .undecided)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 280, y: 22)), .menu)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 315, y: 55)), .menu)
    swipe.begin(at: CGPoint(x: 315, y: 20), in: bounds, relative: true, magnified: true)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 315, y: 42)), .pointer)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 260, y: 42)), .pointer)
    swipe.begin(at: .zero, in: bounds, relative: false, magnified: true)
    XCTAssertEqual(swipe.route(to: .zero), .pan)
    swipe.begin(at: .zero, in: bounds, relative: false, magnified: false)
    XCTAssertEqual(swipe.route(to: .zero), .scroll)
  }

  @MainActor
  func testTrackpadDefaultsToUndividedLandscapeAndRemembersExplicitChoices() throws {
    let landscape = CGRect(x: 0, y: 0, width: 950, height: 660)
    let portrait = CGRect(x: 0, y: 0, width: 660, height: 950)
    let horizontalHinge = CGRect(x: 0, y: 320, width: 950, height: 12)
    let verticalHinge = CGRect(x: 445, y: 0, width: 12, height: 660)
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let preferences = SessionPreferences(defaults: defaults)
    XCTAssertNil(preferences.touchMode)
    XCTAssertEqual(
      DesktopTouchMode.undivided(in: landscape, division: nil, preferred: nil), .trackpad)
    XCTAssertEqual(DesktopTouchMode.undivided(in: portrait, division: nil, preferred: nil), .direct)
    for mode in [DesktopTouchMode.direct, .trackpad] {
      preferences.touchMode = mode
      let stored = SessionPreferences(defaults: defaults).touchMode
      XCTAssertEqual(
        DesktopTouchMode.undivided(in: landscape, division: nil, preferred: stored), mode)
      XCTAssertEqual(
        DesktopTouchMode.undivided(in: portrait, division: nil, preferred: stored), mode)
      for hinge in [verticalHinge, horizontalHinge] {
        XCTAssertNil(DesktopTouchMode.undivided(in: landscape, division: hinge, preferred: stored))
      }
    }
  }

  func testCommandRejectionAndFatalFailuresKeepTheirCategory() {
    let command = Command.clipboard(text: "界")
    XCTAssertNotNil(Failure.InvalidCommand.notice(for: command))
    XCTAssertEqual(
      Failure.Limit.notice(for: .resize(width: 4000, height: 2000)), Failure.Limit.message)
    XCTAssertEqual(
      Failure.Limit.notice(for: .resizeRetina(logicalSize: .init(width: 4000, height: 2000))),
      Failure.Limit.message)
    XCTAssertNotEqual(Failure.Limit.notice(for: .clipboard(text: "sample")), Failure.Limit.message)
    XCTAssertNotNil(Failure.Backpressure.notice(for: command))
    XCTAssertNil(Failure.Network.notice(for: command))
    XCTAssertNil(Failure.Certificate.notice(for: command))
    XCTAssertEqual(SessionFailure(Failure.Configuration), .connection(.Configuration))
    XCTAssertEqual(SessionFailure(Failure.InvalidCommand), .connection(.InvalidCommand))
    XCTAssertEqual(SessionFailure(RenderError.invalidFrame), .rendering(.invalidFrame))
    XCTAssertEqual(SessionFailure(StoreError.invalidData), .storage(.invalidData))
  }

  @MainActor
  func testPhysicalKeysAndServerShortcuts() {
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF1, characters: ""), 0xffbe)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF12, characters: ""), 0xffc9)
    XCTAssertEqual(KeyMap.keysym(code: .keypadEnter, characters: ""), 0xff8d)
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "ab"))
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "\u{1}"))
    let mac = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: true))
    let generic = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: false))
    XCTAssertEqual(mac["Copy"], [0xffe7, 0x63])
    XCTAssertEqual(generic["Copy"], [0xffe3, 0x63])
    XCTAssertNil(generic["Spotlight"])
  }
}

@MainActor
private final class DisplayHost: DesktopDisplayHost {
  var displayActivity = DisplayActivity.connected
  let viewerVisible = true
  let usesMacMedia = false
  var renderer: DesktopRenderer? { nil }
  var commands: [Command] = []
  func write(_ command: Command) -> Bool {
    commands.append(command)
    return true
  }
  func requestVideoKeyframe() { XCTFail("Standard mode requested a video keyframe") }
  func reportDisplayNotice(_ message: String) { XCTFail(message) }
}

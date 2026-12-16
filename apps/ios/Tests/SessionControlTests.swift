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
  func testLandscapeKeyboardKeepsRoomForDialogsAndRestoresSavedZoom() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 3.61
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    display.host = host
    let full = try XCTUnwrap(DesktopPane(size: CGSize(width: 951, height: 669), nativeScale: 3))
    let compact = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 951, height: 380), nativeScale: 3, keyboardConstrained: true))
    let original = full.pixels(at: preferences.zoom)
    let typing = CGSize(width: 1502, height: 600)
    display.receivedGeometry(
      width: UInt16(original.width), height: UInt16(original.height), canResize: true,
      requested: nil)
    display.layout(full, previewOnly: true)
    display.layout(compact)
    XCTAssertEqual(host.commands, [.resize(width: 1502, height: 600)])
    display.receivedGeometry(width: 1502, height: 600, canResize: true, requested: nil)
    display.sourcePictureChanged(typing)
    XCTAssertEqual(display.logicalSize, typing)
    XCTAssertEqual(display.effectiveZoom, 1.9, accuracy: 0.001)
    XCTAssertEqual(preferences.zoom, 3.61)
    var viewport = Viewport()
    viewport.resize(view: compact.size, remote: typing, displayScale: .resizing)
    let bottomButton = CGPoint(x: typing.width / 2, y: 530)
    let rect = viewport.desktopRect
    let target = CGPoint(
      x: rect.minX + bottomButton.x * viewport.pointScale,
      y: rect.minY + bottomButton.y * viewport.pointScale)
    XCTAssertTrue(CGRect(origin: .zero, size: compact.size).contains(target))
    XCTAssertEqual(viewport.remotePoint(target).y, bottomButton.y, accuracy: 0.001)
    display.layout(compact, previewOnly: true)
    display.layout(full)
    XCTAssertEqual(
      host.commands, [.resize(width: 1502, height: 600), .resize(width: 790, height: 556)])
    XCTAssertEqual(display.effectiveZoom, preferences.zoom)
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
    display.layout(full, previewOnly: true)
    display.layout(halfway, previewOnly: true)
    XCTAssertTrue(host.commands.isEmpty)
    XCTAssertNil(display.initialMode)
    display.layout(end)
    XCTAssertEqual(host.commands, [.resize(width: 800, height: 400)])
    XCTAssertFalse(display.acceptsPicture(full.size))
    XCTAssertFalse(display.acceptsPicture(end.size))
    display.receivedGeometry(width: 800, height: 400, canResize: true, requested: nil)
    display.sourcePictureChanged(end.size)
    XCTAssertNil(display.pendingMode)
    XCTAssertTrue(display.permitsPicture(end.size))
  }

  @MainActor
  func testEveryDuoPanePairSendsOnlyTheFinalMode() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 1

    // Pin the observed modes independently of the production rounding and zoom rules.
    typealias Layout = (pane: DesktopPane, width: UInt16, height: UInt16)
    func layout(_ w: CGFloat, _ h: CGFloat, _ width: UInt16, _ height: UInt16, typing: Bool = false)
      throws -> Layout
    {
      let pane = try XCTUnwrap(
        DesktopPane(
          size: CGSize(width: w, height: h), nativeScale: 3, singleHEVCPicture: true,
          keyboardConstrained: typing))
      return (pane, width, height)
    }
    let layouts = try [
      layout(951, 669, 2854, 2008), layout(669, 951, 2008, 2854),
      layout(951, 394, 2854, 1182, typing: true), layout(669, 592, 2008, 1776, typing: true),
      layout(455, 669, 1366, 2008), layout(669, 455, 2008, 1366),
      layout(466, 678, 1398, 2034), layout(678, 466, 2034, 1398),
      layout(466, 374, 1398, 1122, typing: true), layout(678, 174, 2338, 600, typing: true),
    ]
    for source in layouts {
      for destination in layouts {
        let display = SessionDisplay(preferences: preferences)
        let host = DisplayHost()
        display.host = host
        display.receivedGeometry(
          width: source.width, height: source.height, canResize: true, requested: nil)
        display.layout(source.pane)
        display.layout(layouts[0].pane, previewOnly: true)
        display.resume()
        XCTAssertTrue(host.commands.isEmpty)
        display.layout(destination.pane)
        display.layout(destination.pane)
        display.receivedGeometry(
          width: destination.width, height: destination.height, canResize: true, requested: nil)
        display.sourcePictureChanged(
          CGSize(width: Int(destination.width), height: Int(destination.height)))
        display.layout(destination.pane)
        let resize = Command.resize(width: destination.width, height: destination.height)
        XCTAssertEqual(
          host.commands, source.pane == destination.pane ? [] : [resize],
          "\(source.pane.size) → \(destination.pane.size)")
        XCTAssertNil(display.pendingMode)
      }
    }
  }

  @MainActor
  func testDisablingMatchingRestoresTheHostEvenDuringAPreview() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let pane = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 600), nativeScale: 1))
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    display.layout(pane)
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.sourcePictureChanged(pane.size)
    display.layout(pane, previewOnly: true)
    display.setMatchResolution(false)
    XCTAssertEqual(
      host.commands, [.resize(width: 800, height: 600), .resize(width: 1920, height: 1080)])
  }

  @MainActor
  func testOnlyTheLatestDestinationCanReplaceTheDesktop() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let tall = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 800), nativeScale: 1))
    let compact = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 400), nativeScale: 1))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(tall)
    display.beginLayoutChange()
    XCTAssertFalse(display.acceptsPicture(tall.size))
    display.layout(compact)
    XCTAssertFalse(display.acceptsPicture(tall.size))
    display.receivedGeometry(width: 600, height: 800, canResize: true, requested: nil)
    XCTAssertFalse(display.acceptsPicture(tall.size))
    XCTAssertFalse(display.acceptsPicture(compact.size))
    display.receivedGeometry(width: 800, height: 400, canResize: true, requested: nil)
    display.sourcePictureChanged(compact.size)
    XCTAssertFalse(display.acceptsPicture(tall.size))
    XCTAssertTrue(display.acceptsPicture(compact.size))
    XCTAssertNil(display.pendingMode)
    XCTAssertEqual(
      host.commands, [.resize(width: 600, height: 800), .resize(width: 800, height: 400)])
  }

  @MainActor
  func testOnlyAnAnnouncedDestinationCanReplaceAnExistingDesktop() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let first = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 600), nativeScale: 1))
    let next = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 800), nativeScale: 1))
    display.receivedGeometry(width: 900, height: 600, canResize: true, requested: nil)
    display.layout(first)
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.sourcePictureChanged(first.size)
    XCTAssertTrue(display.permitsPicture(first.size))
    display.beginLayoutChange()
    XCTAssertFalse(display.permitsPicture(first.size))
    display.layout(next)
    XCTAssertFalse(display.acceptsPicture(next.size))
    for width in stride(from: 2, through: 4096, by: 2) where width != 600 {
      display.receivedGeometry(width: UInt16(width), height: 800, canResize: true, requested: nil)
      XCTAssertFalse(display.acceptsPicture(CGSize(width: width, height: 800)))
      XCTAssertFalse(display.permitsPicture(next.size))
    }
    display.receivedGeometry(width: 600, height: 800, canResize: true, requested: nil)
    XCTAssertTrue(display.acceptsPicture(next.size))
    display.sourcePictureChanged(next.size)
    for height in stride(from: 2, through: 4096, by: 2) {
      XCTAssertEqual(display.permitsPicture(CGSize(width: 600, height: height)), height == 800)
    }
    display.layout(first)
    var notices: [String] = []
    host.onNotice = { notices.append($0) }
    display.rejected()
    XCTAssertEqual(notices.count, 1)
    XCTAssertFalse(display.permitsPicture(next.size))
    XCTAssertEqual(host.commands.count, 3)
  }

  @MainActor
  func testStaticPictureWithheldDuringLayoutGetsOneRefreshWhenItWins() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let pane = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 800), nativeScale: 1))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(pane)
    display.beginLayoutChange()
    display.receivedGeometry(width: 600, height: 800, canResize: true, requested: nil)
    XCTAssertFalse(display.acceptsPicture(pane.size))
    display.layout(pane)
    display.layout(pane)
    XCTAssertEqual(host.commands, [.resize(width: 600, height: 800), .refresh])
    XCTAssertTrue(display.acceptsPicture(pane.size))
    display.sourcePictureChanged(pane.size)
    XCTAssertNil(display.pendingMode)
  }

  @MainActor
  func testLateMacAnnouncementCannotCommitAnIntermediatePane() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let wide = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 600), nativeScale: 1))
    let tall = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 800), nativeScale: 1))
    let interim = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 400), nativeScale: 1))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(tall)
    display.layout(wide)
    display.layout(interim, previewOnly: true)
    display.receivedGeometry(width: 600, height: 800, canResize: true, requested: nil)
    display.sourcePictureChanged(tall.size)
    display.resume()
    XCTAssertEqual(host.commands, [.resize(width: 600, height: 800)])
    display.layout(tall)
    display.layout(tall)
    XCTAssertEqual(host.commands, [.resize(width: 600, height: 800)])
    display.layout(wide)
    XCTAssertEqual(host.commands.last, .resize(width: 800, height: 600))
    XCTAssertEqual(host.commands.count, 2)
  }

  @MainActor
  func testSubstitutedDesktopReleasesTheNextResizeUponAnnouncement() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let full = try XCTUnwrap(DesktopPane(size: CGSize(width: 908, height: 638), nativeScale: 1))
    let compact = try XCTUnwrap(DesktopPane(size: CGSize(width: 908, height: 362), nativeScale: 1))
    let substitute = CGSize(width: 800, height: 600)
    display.receivedGeometry(width: 908, height: 638, canResize: true, requested: nil)
    display.layout(compact)
    display.layout(full)
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    XCTAssertEqual(
      host.commands, [.resize(width: 908, height: 362), .resize(width: 908, height: 638)])
    display.sourcePictureChanged(substitute)
    XCTAssertEqual(display.pendingMode?.logical, full.size)
    display.receivedGeometry(width: 908, height: 638, canResize: true, requested: nil)
    display.sourcePictureChanged(full.size)
    XCTAssertNil(display.pendingMode)
  }

  @MainActor
  func testConfirmedSubstituteCompletesARequestAndCanBeTheFirstPicture() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    var notices: [String] = []
    host.onNotice = { notices.append($0) }
    display.host = host
    let full = CGSize(width: 908, height: 638)
    let compact = try XCTUnwrap(DesktopPane(size: CGSize(width: 908, height: 362), nativeScale: 1))
    let substitute = CGSize(width: 800, height: 600)
    display.receivedGeometry(width: 908, height: 638, canResize: true, requested: nil)
    display.layout(compact)
    XCTAssertFalse(display.acceptsPicture(full))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    XCTAssertFalse(display.acceptsPicture(full))
    XCTAssertTrue(display.acceptsPicture(substitute))
    XCTAssertNil(display.pendingMode)
    XCTAssertEqual(notices.count, 1)
    display.layout(compact)
    XCTAssertEqual(host.commands, [.resize(width: 908, height: 362)])
    XCTAssertEqual(display.logicalSize, substitute)
  }

  @MainActor
  func testDeclinedDensityIsNotSavedAsAWorkingMode() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 3
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    display.host = host
    let profile = UUID()
    display.connected(to: profile)
    let full = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 908, height: 638), nativeScale: 3, singleHEVCPicture: true))
    let compact = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 908, height: 362), nativeScale: 3, singleHEVCPicture: true))
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    display.layout(compact)
    display.receivedGeometry(width: 1600, height: 1200, canResize: true, requested: nil)
    display.sourcePictureChanged(CGSize(width: 1600, height: 1200))
    XCTAssertEqual(host.commands.last, .resize(width: 908, height: 362))
    display.layout(full)
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(full)
    display.receivedGeometry(width: 1816, height: 1276, canResize: true, requested: nil)
    display.sourcePictureChanged(CGSize(width: 1816, height: 1276))
    let history = SessionPreferences(defaults: defaults).history(for: profile)
    XCTAssertNotEqual(history, DesktopModeHistory())
    let requested = compact.displayMode(at: preferences.zoom)
    XCTAssertTrue(history.preferred(requested, resizingPane: false).retina)
    XCTAssertNil(display.pendingMode)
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
  func testScreenDefaultsToTrackpadAndRestoresTheSavedTouchMode() throws {
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    XCTAssertEqual(SessionPreferences(defaults: defaults).touchMode, .trackpad)
    for mode in [DesktopTouchMode.direct, .trackpad] {
      SessionPreferences(defaults: defaults).touchMode = mode
      XCTAssertEqual(SessionPreferences(defaults: defaults).touchMode, mode)
    }
  }

  @MainActor
  func testScreenInputModeAppliesImmediatelyAndSurvivesLayout() throws {
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let session = SessionModel(store: ProfileStore(suiteName: name), defaults: defaults)
    let canvas = CanvasContainer(
      session: session, configuration: CanvasConfiguration(session: session))
    let surfaces = canvas.subviews.compactMap { $0 as? InputSurface }
    let screen = try XCTUnwrap(
      surfaces.first { $0.accessibilityIdentifier == "remote-input-surface" })
    let pad = try XCTUnwrap(surfaces.first { $0.accessibilityIdentifier == "remote-trackpad" })
    XCTAssertEqual(screen.mode, .desktopTrackpad)
    for mode in [DesktopTouchMode.direct, .trackpad] {
      session.desktopTouchMode = mode
      canvas.update(configuration: CanvasConfiguration(session: session))
      let expected: InputSurface.Mode = mode == .direct ? .direct : .desktopTrackpad
      XCTAssertEqual(screen.mode, expected)
      for size in [CGSize(width: 360, height: 640), CGSize(width: 640, height: 360)] {
        canvas.frame.size = size
        canvas.layoutIfNeeded()
        XCTAssertEqual(screen.mode, expected)
        XCTAssertEqual(pad.mode, .separateTrackpad)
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
  var onNotice: (String) -> Void = { XCTFail($0) }
  func reportDisplayNotice(_ message: String) { onNotice(message) }
}

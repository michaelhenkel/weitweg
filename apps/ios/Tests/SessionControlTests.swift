import SwiftUI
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
  func testNewDisplayStartsAtStandardDensityAndThenBecomesRetina() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 3.6
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    display.host = host
    display.connected(to: UUID())
    let pane = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 466, height: 678), nativeScale: 3, singleHEVCPicture: true))
    display.updateDisplay(pane)
    XCTAssertEqual(display.initialMode, DesktopMode(logical: CGSize(width: 1398, height: 2034)))
    display.receivedGeometry(width: 1398, height: 2034, canResize: true, requested: nil)
    XCTAssertEqual(
      host.commands, [.resize(width: 800, height: 1164, retina: true)])
    display.receivedGeometry(width: 1600, height: 2328, canResize: true, requested: nil)
    display.sourcePictureChanged(CGSize(width: 1600, height: 2328))
    XCTAssertNil(display.pendingMode)
    XCTAssertEqual(display.logicalSize, CGSize(width: 800, height: 1164))
    // The saved zoom was chosen on a larger pane. This one has no larger zoom.
    XCTAssertEqual(display.effectiveZoom, 1398 / 800, accuracy: 0.001)
    display.commitZoom(4.2)
    XCTAssertEqual(host.commands.count, 1)
  }

  @MainActor
  func testPaneChangeRequestsOnlyItsDestinationAndKeepsTheOldSourceDistinct() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let display = SessionDisplay(preferences: SessionPreferences(defaults: defaults))
    let host = DisplayHost()
    display.host = host
    let full = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 600), nativeScale: 1))
    let end = try XCTUnwrap(DesktopPane(size: CGSize(width: 800, height: 400), nativeScale: 1))
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.updateDisplay(full)
    display.beginLayoutChange()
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
    func layout(_ w: CGFloat, _ h: CGFloat, _ width: UInt16, _ height: UInt16) throws -> Layout {
      let pane = try XCTUnwrap(
        DesktopPane(size: CGSize(width: w, height: h), nativeScale: 3, singleHEVCPicture: true))
      return (pane, width, height)
    }
    let layouts = try [
      layout(951, 669, 2854, 2008), layout(669, 951, 2008, 2854),
      layout(455, 669, 1366, 2008), layout(669, 455, 2008, 1366),
      layout(466, 678, 1398, 2034), layout(678, 466, 2034, 1398),
    ]
    for source in layouts {
      for destination in layouts {
        let display = SessionDisplay(preferences: preferences)
        let host = DisplayHost()
        display.host = host
        display.receivedGeometry(
          width: source.width, height: source.height, canResize: true, requested: nil)
        display.layout(source.pane)
        display.beginLayoutChange()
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
    display.beginLayoutChange()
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
    display.receivedGeometry(width: 800, height: 600, canResize: true, requested: nil)
    display.layout(tall)
    display.layout(wide)
    display.beginLayoutChange()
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
  func testDeclinedRetinaFallsBackOnlyForThisSession() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 3.6
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    display.host = host
    display.connected(to: UUID())
    let pane = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 466, height: 678), nativeScale: 3, singleHEVCPicture: true))
    let retina = Command.resize(width: 800, height: 1164, retina: true)
    let standard = Command.resize(width: 800, height: 1164)
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    display.layout(pane)
    display.receivedGeometry(width: 1344, height: 1956, canResize: true, requested: nil)
    XCTAssertFalse(display.acceptsPicture(CGSize(width: 1344, height: 1956)))
    XCTAssertEqual(host.commands, [retina, standard])
    display.receivedGeometry(width: 800, height: 1164, canResize: true, requested: nil)
    display.sourcePictureChanged(CGSize(width: 800, height: 1164))
    display.layout(pane)
    XCTAssertNil(display.pendingMode)
    XCTAssertEqual(host.commands, [retina, standard])
    display.reset()
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    display.layout(pane)
    XCTAssertEqual(host.commands, [retina, standard, retina])
  }

  func testOneFingerSwipeLatchesMenuOrDesktopDestination() {
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 240)
    var swipe = DesktopSwipe()
    let edge = CGPoint(x: 315, y: 20)
    swipe.begin(at: edge, in: bounds, edge: .menu, relative: true, magnified: true)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 311, y: 22)), .undecided)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 280, y: 22)), .menu)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 315, y: 55)), .menu)
    swipe.begin(at: edge, in: bounds, edge: .menu, relative: true, magnified: true)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 315, y: 42)), .pointer)
    XCTAssertEqual(swipe.route(to: CGPoint(x: 260, y: 42)), .pointer)
    swipe.begin(at: .zero, in: bounds, edge: nil, relative: false, magnified: true)
    XCTAssertEqual(swipe.route(to: .zero), .pan)
    swipe.begin(at: .zero, in: bounds, edge: nil, relative: false, magnified: false)
    XCTAssertEqual(swipe.route(to: .zero), .scroll)
  }

  func testEdgeHalvesFollowTheVisiblePartOfTheDesktop() {
    let pane = CGRect(x: 0, y: 0, width: 466, height: 678)
    // With the keyboard open, the desktop has moved up by 250 points and 320 remain visible.
    let typing = CGRect(x: 0, y: 250, width: 466, height: 320)
    let actions = DesktopSwipe.EdgeActions(upperLeft: .touchMode, lowerLeft: nil)
    let cases: [(visible: CGRect, height: CGFloat, upper: Bool)] = [
      (pane, 100, true), (pane, 330, true), (pane, 345, false), (pane, 670, false),
      (typing, 260, true), (typing, 400, true), (typing, 420, false), (typing, 560, false),
    ]
    for (visible, height, upper) in cases {
      for (x, inward, expected) in [
        (CGFloat(460), CGFloat(-1), upper ? DesktopSwipe.Destination.menu : .keyboard),
        (6, 1, upper ? .touchMode : nil),
      ] {
        let origin = CGPoint(x: x, y: height)
        let edge = actions.action(at: origin, in: pane, visible: visible)
        XCTAssertEqual(edge, expected, "\(origin)")
        for relative in [true, false] {
          let normal = relative ? DesktopSwipe.Destination.pointer : .scroll
          var swipe = DesktopSwipe()
          swipe.begin(at: origin, in: pane, edge: edge, relative: relative, magnified: false)
          XCTAssertEqual(
            swipe.route(to: CGPoint(x: x + 40 * inward, y: height)), expected ?? normal)
          // Crossing into the other half keeps the first choice.
          XCTAssertEqual(
            swipe.route(to: CGPoint(x: x + 160 * inward, y: 678 - height)), expected ?? normal)
          // A vertical stroke along the edge still reaches the Mac.
          swipe.begin(at: origin, in: pane, edge: edge, relative: relative, magnified: false)
          XCTAssertEqual(
            swipe.route(to: CGPoint(x: x + 2 * inward, y: height + 30)), normal)
        }
      }
      XCTAssertNil(
        actions.action(at: CGPoint(x: 233, y: height), in: pane, visible: visible))
    }
  }

  @MainActor
  func testDesktopSwipeTakesPriorityOverNavigationFromTheEdge() throws {
    let surface = InputSurface()
    let container = UIView()
    container.addSubview(surface)
    let back = UIScreenEdgePanGestureRecognizer()
    container.addGestureRecognizer(back)
    let recognizers = try XCTUnwrap(surface.gestureRecognizers)
    let swipe = try XCTUnwrap(recognizers.compactMap { $0 as? DesktopPanRecognizer }.first)
    XCTAssertTrue(swipe.shouldBeRequiredToFail(by: back))
    // Two-finger scrolling and the other desktop gestures stay independent.
    for recognizer in recognizers where recognizer !== swipe {
      XCTAssertFalse(swipe.shouldBeRequiredToFail(by: recognizer))
    }
  }

  func testTappedModifiersApplyToOneKeyOrClick() {
    let option: UInt32 = 0xffe9
    let command: UInt32 = 0xffeb
    let escape: [Command] = [
      .key(keysym: 0xff1b, pressed: true), .key(keysym: 0xff1b, pressed: false),
    ]
    var latch = ModifierLatch()
    XCTAssertEqual(latch.apply(to: escape), escape)
    latch.tap(.option, at: 1)
    latch.tap(.command, at: 1.1)
    XCTAssertEqual(
      latch.apply(to: escape),
      [.key(keysym: option, pressed: true), .key(keysym: command, pressed: true)] + escape
        + [.key(keysym: command, pressed: false), .key(keysym: option, pressed: false)])
    XCTAssertEqual(latch.apply(to: escape), escape)
    // A second tap takes the modifier back.
    latch.tap(.command, at: 2)
    latch.tap(.command, at: 3)
    XCTAssertEqual(latch.apply(toText: "c"), [.insertText(text: "c")])
    latch.tap(.command, at: 4)
    XCTAssertEqual(
      latch.apply(toText: "c"),
      [
        .key(keysym: command, pressed: true), .insertText(text: "c"),
        .key(keysym: command, pressed: false),
      ])
    // Dictated words must not become shortcuts, now or with the next letter.
    latch.tap(.command, at: 5)
    XCTAssertEqual(latch.apply(toText: "hello"), [.insertText(text: "hello")])
    XCTAssertEqual(latch.apply(toText: "w"), [.insertText(text: "w")])
  }

  func testDoubleTapLocksAModifierUntilItIsTappedAgain() {
    let letter: [Command] = [
      .key(keysym: 0xffe3, pressed: true), .insertText(text: "c"),
      .key(keysym: 0xffe3, pressed: false),
    ]
    var latch = ModifierLatch()
    latch.tap(.control, at: 1)
    latch.tap(.control, at: 1.2)
    XCTAssertEqual(latch.locked, [.control])
    latch.tap(.command, at: 1.3)
    XCTAssertEqual(latch.apply(to: []).count, 4)
    XCTAssertEqual(latch.modifiers, [.control])
    XCTAssertEqual(latch.apply(toText: "c"), letter)
    // Dictation stays plain without giving up the lock.
    XCTAssertEqual(latch.apply(toText: "hello"), [.insertText(text: "hello")])
    XCTAssertEqual(latch.apply(toText: "c"), letter)
    latch.tap(.control, at: 9)
    XCTAssertEqual(latch.apply(toText: "c"), [.insertText(text: "c")])
    // Two quick uses of the same modifier are not a double tap.
    latch.tap(.control, at: 10)
    XCTAssertEqual(latch.apply(toText: "c"), letter)
    latch.tap(.control, at: 10.2)
    XCTAssertTrue(latch.locked.isEmpty)
    latch.lock(.option)
    latch.clear()
    XCTAssertTrue(latch.modifiers.isEmpty && latch.locked.isEmpty)
  }

  func testThreeFingerSwipePressesOneArrow() {
    for (travel, expected) in [
      (CGPoint(x: -60, y: 10), DesktopArrow.right), (CGPoint(x: 60, y: 10), .left),
      (CGPoint(x: 10, y: -60), .up), (CGPoint(x: 10, y: 60), .down),
    ] {
      var swipe = SpaceSwipe()
      XCTAssertNil(swipe.arrow(for: CGPoint(x: travel.x / 3, y: travel.y / 3)))
      XCTAssertEqual(swipe.arrow(for: travel), expected)
      XCTAssertNil(swipe.arrow(for: CGPoint(x: -travel.x * 3, y: -travel.y * 3)))
    }
  }

  @MainActor
  func testKeyboardKeysFitTheNarrowestPaneAndReleaseWithTheKeyboard() {
    let session = SessionModel(store: ProfileStore())
    let narrow = CGSize(width: 1, height: 48)
    for (minimum, gap, pane) in [(CGFloat(44), CGFloat(2), CGFloat(466)), (41, 0, 375)] {
      let special = UIHostingController(
        rootView: SpecialKeyRow(session: session, minimumWidth: minimum) { _ in })
      let arrows = UIHostingController(rootView: ArrowKeyRow(minimumWidth: minimum) { _ in })
      let width =
        special.sizeThatFits(in: narrow).width + gap + arrows.sizeThatFits(in: narrow).width
      XCTAssertLessThanOrEqual(width, pane)
      XCTAssertGreaterThanOrEqual(width, 9 * minimum)
    }
    session.modifiers.lock(.command)
    let keyboard = DesktopKeyboard()
    keyboard.session = session
    keyboard.releasePressedKeys()
    XCTAssertTrue(session.modifiers.modifiers.isEmpty)
  }

  @MainActor
  func testKeyboardKeysStayReadableOnAnyDesktop() throws {
    let session = SessionModel(store: ProfileStore())
    for (scheme, desktop) in [(ColorScheme.dark, Color.white), (.light, .black)] {
      let bar = KeyboardKeyBar(session: session) { _ in }
        .frame(width: 667, height: KeyboardArrows.height)
        .background(desktop)
        .environment(\.colorScheme, scheme)
      let image = try XCTUnwrap(ImageRenderer(content: bar).cgImage)
      // Sample above the symbols in the middle of the row.
      let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: 333, y: 6, width: 1, height: 1)))
      var value: UInt8 = 0
      let context = try XCTUnwrap(
        CGContext(
          data: &value, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
      context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      if scheme == .dark { XCTAssertLessThan(value, 80) } else { XCTAssertGreaterThan(value, 200) }
    }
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

  func testNewestCopyWinsInEitherDirection() {
    var order = ClipboardOrder(seen: nil)
    // Text that was already on the Mac must not replace the phone's clipboard.
    XCTAssertFalse(order.received("old", phone: 5, visible: true))
    XCTAssertEqual(order.remote, "old")
    XCTAssertTrue(order.isNewOnPhone(5))
    XCTAssertTrue(order.received("copied now", phone: 5, visible: true))
    order.markSeen(6)
    XCTAssertFalse(order.isNewOnPhone(6))
    // The Mac repeats its contents and this phone's own text.
    XCTAssertFalse(order.received("copied now", phone: 6, visible: true))
    XCTAssertTrue(order.isNewOnPhone(7))
    order.sent("from the phone", phone: 7)
    XCTAssertFalse(order.received("from the phone", phone: 7, visible: true))
    // A picture or a password clears the text that can be copied by hand.
    XCTAssertFalse(order.received("", phone: 7, visible: true))
    XCTAssertEqual(order.remote, "")
  }

  func testCopyWhileHiddenKeepsANewerPhoneClipboard() {
    var order = ClipboardOrder(seen: 3)
    XCTAssertFalse(order.received("first", phone: 4, visible: true))
    for (phone, replaced) in [(4, true), (5, false)] {
      order.hid(phone: 4)
      XCTAssertFalse(order.received("while away \(phone)", phone: 4, visible: false))
      XCTAssertEqual(order.returned(phone: phone), replaced)
      XCTAssertFalse(order.returned(phone: phone))
    }
    // A new connection fills in only for a phone clipboard the Mac already had.
    order.markSeen(8)
    order.connected()
    XCTAssertTrue(order.received("after reconnecting", phone: 8, visible: true))
    order.connected()
    XCTAssertFalse(order.received("after reconnecting again", phone: 9, visible: true))
    order.disconnected()
    XCTAssertEqual(order.remote, "")
    XCTAssertEqual(order.seen, 8)
  }

  func testCopyMadeInAnotherAppReachesTheMacOnce() {
    var order = ClipboardOrder(seen: 3)
    order.connected()
    // Returning without a new copy, or with the Mac's own, reads nothing.
    order.hid(phone: 3)
    order.cameBack(phone: 3)
    XCTAssertFalse(order.received("on the Mac", phone: 3, visible: false))
    XCTAssertFalse(order.shouldRead(phone: 3))
    // After a reconnect, wait until the Mac has reported its clipboard.
    order.hid(phone: 3)
    order.disconnected()
    order.cameBack(phone: 4)
    XCTAssertFalse(order.shouldRead(phone: 4))
    XCTAssertFalse(order.received("on the Mac", phone: 4, visible: true))
    XCTAssertTrue(order.shouldRead(phone: 4))
    XCTAssertFalse(order.shouldRead(phone: 4))
    // The question from iOS hides the app before the text can be sent.
    order.hid(phone: 4)
    order.read("from Notes", phone: 4)
    order.cameBack(phone: 4)
    XCTAssertFalse(order.shouldRead(phone: 4))
    XCTAssertEqual(order.takeWaiting(), "from Notes")
    XCTAssertNil(order.takeWaiting())
    order.sent("from Notes", phone: 4)
    XCTAssertFalse(order.isNewOnPhone(4))
    // iOS reports the next copy only after the return, and only once.
    order.cameBack(phone: 5)
    XCTAssertTrue(order.shouldRead(phone: 5))
    order.cameBack(phone: 5)
    XCTAssertFalse(order.shouldRead(phone: 5))
    // Text that the Mac already has is not sent again.
    order.read("from Notes", phone: 5)
    XCTAssertNil(order.takeWaiting())
    XCTAssertFalse(order.isNewOnPhone(5))
    // A copy on the Mac or another computer discards what was waiting.
    for discard in [
      { (order: inout ClipboardOrder) in order.markSeen(6) }, { $0.forgetPhoneCopy() },
    ] {
      order.hid(phone: 5)
      order.cameBack(phone: 6)
      order.read("too late", phone: 6)
      discard(&order)
      XCTAssertNil(order.takeWaiting())
      XCTAssertFalse(order.shouldRead(phone: 6))
      order.markSeen(5)
    }
  }

  @MainActor
  func testClipboardPreferencesPersistWithoutItsContents() throws {
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let session = SessionModel(store: ProfileStore(suiteName: name), defaults: defaults)
    XCTAssertTrue(session.sharesClipboard)
    session.sharesClipboard = false
    session.clipboard.sent("private text", phone: 12)
    let restored = SessionPreferences(defaults: defaults)
    XCTAssertFalse(restored.sharesClipboard)
    XCTAssertEqual(restored.seenClipboard, 12)
    let saved = defaults.persistentDomain(forName: name) ?? [:]
    XCTAssertFalse(String(describing: saved).contains("private text"))
  }

  func testCommandRejectionAndFatalFailuresKeepTheirCategory() {
    let command = Command.clipboard(text: "界")
    XCTAssertNotNil(Failure.InvalidCommand.notice(for: command))
    XCTAssertEqual(
      Failure.Limit.notice(for: .resize(width: 4000, height: 2000)), Failure.Limit.message)
    XCTAssertEqual(
      Failure.Limit.notice(for: .resize(width: 4000, height: 2000, retina: true)),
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
    XCTAssertEqual(KeyMap.keysym(code: .keyboardLeftGUI, characters: ""), 0xffeb)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardRightGUI, characters: ""), 0xffec)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardLeftAlt, characters: ""), 0xffe9)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF1, characters: ""), 0xffbe)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF12, characters: ""), 0xffc9)
    XCTAssertEqual(KeyMap.keysym(code: .keypadEnter, characters: ""), 0xff8d)
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "ab"))
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "\u{1}"))
    let mac = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: true))
    let generic = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: false))
    XCTAssertEqual(mac["Copy"], [0xffeb, 0x63])
    XCTAssertEqual(mac["Paste"], [0xffeb, 0x76])
    XCTAssertEqual(generic["Copy"], [0xffe3, 0x63])
    XCTAssertNil(generic["Spotlight"])
  }
}

@MainActor
final class DisplayHost: DesktopDisplayHost {
  var displayActivity = DisplayActivity.connected
  let viewerVisible = true
  var usesMacMedia = false
  private(set) var keyframeRequests = 0
  weak var renderer: DesktopRenderer?
  var commands: [Command] = []
  func write(_ command: Command) -> Bool {
    commands.append(command)
    return true
  }
  func requestVideoKeyframe() {
    keyframeRequests += 1
    if !usesMacMedia { XCTFail("Standard mode requested a video keyframe") }
  }
  var onNotice: (String) -> Void = { XCTFail($0) }
  func reportDisplayNotice(_ message: String) { onNotice(message) }
}

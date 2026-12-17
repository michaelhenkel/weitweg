import SwiftUI
import UIKit
import XCTest

@testable import Weitweg

final class ViewportTests: XCTestCase {
  func testKeyboardRevealsThePointerByTheShortestSlide() {
    let pane = CGSize(width: 951, height: 669)
    // A pointer that is already visible keeps the desktop where it is.
    for (pointer, offset) in [(0, 0), (300, 0), (334, 12), (500, 178), (669, 275)] {
      var lift = DesktopLift()
      lift.layout(pane: pane, visibleHeight: 669, pointer: CGFloat(pointer))
      XCTAssertEqual(lift.offset, 0)
      lift.layout(pane: pane, visibleHeight: 394, pointer: CGFloat(pointer))
      XCTAssertEqual(lift.offset, CGFloat(offset))
      XCTAssertTrue((lift.offset...lift.offset + 394).contains(CGFloat(pointer)))
      lift.layout(pane: pane, visibleHeight: 669, pointer: CGFloat(pointer))
      XCTAssertEqual(lift.offset, 0)
    }
  }

  func testDesktopBehindTheKeyboardPansAndFollowsThePointer() {
    let pane = CGSize(width: 678, height: 466)
    var lift = DesktopLift()
    lift.pan(by: -100)
    XCTAssertEqual(lift.offset, 0)
    lift.layout(pane: pane, visibleHeight: 174, pointer: 40)
    XCTAssertEqual(lift.offset, 0)
    lift.pan(by: -1000)
    XCTAssertEqual(lift.offset, 292)
    // Suggestions above the keys must not undo a position chosen by hand.
    lift.layout(pane: pane, visibleHeight: 174, pointer: 40)
    lift.layout(pane: pane, visibleHeight: 130, pointer: 40)
    XCTAssertEqual(lift.offset, 292)
    lift.reveal(40)
    XCTAssertTrue((lift.offset...lift.offset + 130).contains(40))
    lift.pan(by: 1000)
    XCTAssertEqual(lift.offset, 0)
    // A visible pointer stays visible when the keyboard grows over it.
    lift.reveal(120)
    lift.layout(pane: pane, visibleHeight: 90, pointer: 120)
    XCTAssertTrue((lift.offset...lift.offset + 90).contains(120))
    let turned = CGSize(width: 466, height: 678)
    lift.layout(pane: turned, visibleHeight: 374, pointer: 100)
    XCTAssertEqual(lift.offset, 0)
  }

  func testEveryZoomShowsTheWholeDesktopAtASizeMacOSDrawsInRetina() throws {
    for size in [
      CGSize(width: 466, height: 678), CGSize(width: 678, height: 466),
      CGSize(width: 669, height: 951), CGSize(width: 951, height: 669),
      CGSize(width: 669, height: 456), CGSize(width: 335, height: 669),
      CGSize(width: 200, height: 300),
    ] {
      let pane = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3, singleHEVCPicture: true))
      let range = pane.zoomRange
      // The last value is a zoom saved for a larger pane.
      for zoom in Array(stride(from: range.lowerBound, to: range.upperBound, by: 0.05))
        + [range.upperBound, 5]
      {
        let mode = pane.displayMode(at: zoom)
        XCTAssertEqual(mode.logical, pane.pixels(at: zoom))
        XCTAssertEqual(
          mode.logical.width / mode.logical.height, size.width / size.height, accuracy: 0.01)
        if zoom > 1, range.upperBound > 1 {
          XCTAssertGreaterThanOrEqual(mode.logical.width, 800, "\(size) at \(zoom)")
          XCTAssertGreaterThanOrEqual(mode.logical.height, 600, "\(size) at \(zoom)")
          // A single HEVC picture cannot carry Retina detail for a larger desktop.
          let fits = mode.logical.width * mode.logical.height * 4 <= 8_912_896
          XCTAssertEqual(mode.retina, fits, "\(size) at \(zoom)")
        }
      }
    }
  }

  func testOnlyTheLatestTransitionCanPublishGeometry() {
    var transition = CanvasTransition()
    let size = CGSize(width: 669, height: 951)
    let original = transition.begin(to: size)
    let replacement = transition.begin(to: size)
    transition.layout(original, bounds: size)
    transition.finish(original)
    XCTAssertFalse(transition.hasDestination)
    transition.layout(replacement, bounds: CGSize(width: 670, height: 951))
    XCTAssertFalse(transition.hasDestination)
    transition.layout(replacement, bounds: size)
    XCTAssertTrue(transition.hasDestination)
    transition.finish(replacement)
    XCTAssertTrue(transition.hasDestination)
  }

  func testOutgoingCoverCannotPublishItsLayout() {
    var transition = CanvasTransition()
    transition.hingeChanged(closed: true)
    XCTAssertTrue(transition.hasDestination)
    transition.hingeChanged(closed: false)
    XCTAssertFalse(transition.hasDestination)
    let size = CGSize(width: 951, height: 669)
    let id = transition.begin(to: size)
    transition.detach()
    XCTAssertFalse(transition.hasDestination)
    transition.layout(id, bounds: size)
    XCTAssertTrue(transition.hasDestination)
  }

  /// Without a pane the app asks for no display and waits for a picture forever.
  @MainActor func testFoldWithoutAResizeStillRequestsADisplay() async throws {
    let session = SessionModel(store: ProfileStore())
    let canvas = CanvasContainer(
      session: session, configuration: CanvasConfiguration(session: session))
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.addSubview(canvas)
    window.isHidden = false
    defer { window.isHidden = true }
    canvas.frame = window.bounds
    canvas.layoutIfNeeded()
    let mode = try XCTUnwrap(session.display.initialMode)

    // The phone opens while the app is hidden, and the hinge reports it late.
    canvas.hingeChanged(closed: true)
    session.setViewerVisible(false)
    session.setViewerVisible(true)
    canvas.hingeChanged(closed: false)
    canvas.layoutIfNeeded()
    XCTAssertEqual(session.display.initialMode, mode)

    // A fold on the visible screen waits for its transition, but not forever.
    canvas.hingeChanged(closed: true)
    canvas.layoutIfNeeded()
    XCTAssertNil(session.display.initialMode)
    try await Task.sleep(for: .seconds(1.8))
    canvas.layoutIfNeeded()
    XCTAssertEqual(session.display.initialMode, mode)
  }

  /// Type along a line of a magnified desktop while a status line changes too.
  @MainActor func testTypingKeepsTheViewStillUntilTheTextLeavesIt() throws {
    UIView.setAnimationsEnabled(false)
    defer { UIView.setAnimationsEnabled(true) }
    let session = SessionModel(store: ProfileStore())
    let canvas = CanvasContainer(
      session: session, configuration: CanvasConfiguration(session: session))
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.addSubview(canvas)
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    canvas.frame = window.bounds
    canvas.layoutIfNeeded()
    let renderer = try XCTUnwrap(session.renderer)
    let keyboard = try XCTUnwrap(canvas.subviews.first { $0 is DesktopKeyboard })
    XCTAssertTrue(keyboard.becomeFirstResponder())
    canvas.layoutIfNeeded()
    let pane = canvas.bounds.size
    renderer.viewport.resize(
      view: pane, remote: CGSize(width: pane.width * 2, height: pane.height * 2))
    renderer.viewport.magnify(by: 2, at: CGPoint(x: pane.width / 2, y: pane.height / 2))

    var time: TimeInterval = 100
    func origin() -> CGPoint {
      let rect = renderer.viewport.desktopRect
      return CGPoint(x: rect.minX, y: rect.minY + canvas.subviews[0].frame.minY)
    }
    /// Each key first changes the status line, then the text. Returns the moves.
    func type(columns: Range<Int>, row: Int, status: Int?) -> Int {
      var moves = 0
      for column in columns {
        canvas.typed()
        for cell in [status, row * ChangeFinder.side + column].compactMap({ $0 }) {
          let before = origin()
          canvas.followTyping(DesktopChange(cells: [cell]), at: time)
          if origin() != before { moves += 1 }
          time += 0.1
        }
      }
      return moves
    }
    let hiddenStatus = 60 * ChangeFinder.side + 4
    for status in [nil, hiddenStatus] {
      renderer.viewport.pan(by: CGPoint(x: 5000, y: 5000))
      XCTAssertEqual(type(columns: 4..<26, row: 10, status: status), 0)
    }
    // The line runs out of view at the right edge and then begins again at the left.
    renderer.viewport.pan(by: CGPoint(x: 5000, y: 5000))
    XCTAssertEqual(type(columns: 4..<48, row: 10, status: nil), 1)
    let rect = renderer.viewport.desktopRect
    let end = rect.minX + 48 / CGFloat(ChangeFinder.side) * rect.width
    XCTAssertTrue((0...pane.width).contains(end), "\(end)")
    XCTAssertEqual(type(columns: 1..<20, row: 11, status: nil), 1)
    // A clock that changes before the first letter arrives is not the text.
    time += 30
    canvas.typed()
    let before = origin()
    canvas.followTyping(DesktopChange(cells: [hiddenStatus]), at: time)
    canvas.followTyping(DesktopChange(cells: [11 * ChangeFinder.side + 20]), at: time + 0.2)
    XCTAssertEqual(origin(), before)
  }

  func testTypingBehindTheKeyboardIsShownWithRoomForMoreLines() {
    let visible = CGRect(x: 0, y: 0, width: 466, height: 365)
    let hidden = CGRect(x: 100, y: 500, width: 20, height: 20)
    let move = TypingFollow.translation(toShow: hidden, in: visible)
    XCTAssertEqual(move, CGPoint(x: 0, y: 365 - DesktopLift.margin - 520))
    let right = CGRect(x: 600, y: 100, width: 20, height: 20)
    let shown = right.offsetBy(
      dx: TypingFollow.translation(toShow: right, in: visible).x, dy: 0)
    XCTAssertEqual(shown.maxX, 466 * 0.4, accuracy: 0.01)
    // A wide line that is partly in view does not move sideways.
    let wide = CGRect(x: -300, y: 100, width: 900, height: 20)
    XCTAssertEqual(TypingFollow.translation(toShow: wide, in: visible), .zero)
  }

  func testOutgoingHingeCannotDivideTheIncomingCover() {
    let hinge = CGRect(x: 0, y: 455, width: 669, height: 41)
    XCTAssertFalse(CanvasLayout.accepts(hinge, in: CGRect(x: 0, y: 0, width: 466, height: 678)))
    XCTAssertTrue(CanvasLayout.accepts(hinge, in: CGRect(x: 0, y: 0, width: 669, height: 951)))
  }

  func testEveryUnpinchedReflowPreservesAllFourCornersAndTheirInput() {
    let panes = [
      CGSize(width: 466, height: 678), CGSize(width: 678, height: 174),
      CGSize(width: 951, height: 669), CGSize(width: 669, height: 951),
      CGSize(width: 455, height: 669), CGSize(width: 669, height: 455),
      CGSize(width: 951, height: 394), CGSize(width: 466, height: 365),
    ]
    for size in panes {
      let source = CGSize(width: size.width * 2, height: size.height * 2)
      var original = Viewport()
      original.resize(view: size, remote: source, displayScale: .resizing)
      for destination in panes {
        let retained = original.projected(to: destination)
        let rect = retained.desktopRect
        XCTAssertTrue(
          CGRect(origin: .zero, size: destination).insetBy(dx: -0.001, dy: -0.001).contains(rect))
        XCTAssertEqual(rect.width / rect.height, size.width / size.height, accuracy: 0.0001)
        for x in [CGFloat.zero, source.width - 1] {
          for y in [CGFloat.zero, source.height - 1] {
            let touch = CGPoint(
              x: rect.minX + x * retained.pointScale, y: rect.minY + y * retained.pointScale)
            XCTAssertEqual(retained.remotePoint(touch).x, x, accuracy: 0.001)
            XCTAssertEqual(retained.remotePoint(touch).y, y, accuracy: 0.001)
          }
        }
      }
    }
  }

  func testReflowKeepsTheSamePixelsUnderTouchesBeforeTheNewPictureArrives() {
    let original = CGSize(width: 951, height: 669)
    let rotated = CGSize(width: 669, height: 951)
    let remote = CGSize(width: 1428, height: 1004)
    var viewport = Viewport()
    viewport.resize(view: original, remote: remote)
    viewport.magnify(by: 2, at: CGPoint(x: 290, y: 220))
    viewport.pan(by: CGPoint(x: -75, y: 14))
    for size in [rotated, CGSize(width: 669, height: 576), original] {
      let presented = viewport.projected(to: size)
      let layerScale = max(size.width / original.width, size.height / original.height)
      XCTAssertEqual(presented.pointScale, viewport.pointScale * layerScale, accuracy: 0.0001)
      for unit in [CGPoint.zero, CGPoint(x: 0.76, y: 0.31), CGPoint(x: 1, y: 1)] {
        let touch = CGPoint(x: unit.x * size.width, y: unit.y * size.height)
        let source = CGPoint(
          x: original.width / 2 + (touch.x - size.width / 2) / layerScale,
          y: original.height / 2 + (touch.y - size.height / 2) / layerScale)
        let before = viewport.remotePoint(source)
        let after = presented.remotePoint(touch)
        XCTAssertEqual(before.x, after.x, accuracy: 0.001)
        XCTAssertEqual(before.y, after.y, accuracy: 0.001)
      }
    }
    viewport.fit()
    viewport.resize(
      view: rotated, remote: remote,
      displayScale: Viewport.reflowScale(view: rotated, source: remote))
    let rect = viewport.desktopRect
    XCTAssertEqual(rect.width, rotated.width, accuracy: 0.001)
    XCTAssertLessThan(rect.height, rotated.height)
    XCTAssertEqual(rect.width / rect.height, remote.width / remote.height, accuracy: 0.0001)
    let restored = viewport.projected(to: original)
    XCTAssertTrue(restored.drawsFullSource)
    XCTAssertEqual(
      restored.pointScale, max(original.width / remote.width, original.height / remote.height),
      accuracy: 0.0001)
    let anchor = CGPoint(x: 180, y: rotated.height / 2)
    let pixel = viewport.remotePoint(anchor)
    viewport.magnify(by: 1.5, at: anchor)
    XCTAssertEqual(viewport.remotePoint(anchor).x, pixel.x, accuracy: 0.001)
    XCTAssertEqual(viewport.remotePoint(anchor).y, pixel.y, accuracy: 0.001)
  }

  func testKeyboardContractionRetainsTheMenuBarAndPinchAnchor() {
    let source = CGSize(width: 714, height: 502)
    let full = CGSize(width: 951, height: 669)
    var viewport = Viewport()
    viewport.resize(view: full, remote: source, displayScale: .resizing)
    let anchor = CGPoint(x: 320, y: 160)
    for height in [610.0, 522, 380, 450, 600] {
      let pane = CGSize(width: full.width, height: height)
      var retained = viewport.projected(to: pane)
      XCTAssertEqual(retained.desktopRect.minY, 0, accuracy: 0.001)
      XCTAssertGreaterThanOrEqual(retained.desktopRect.maxY, height)
      let pixel = retained.remotePoint(anchor)
      retained.magnify(by: 3.5, at: anchor)
      XCTAssertEqual(retained.remotePoint(anchor).x, pixel.x, accuracy: 0.001)
      XCTAssertEqual(retained.remotePoint(anchor).y, pixel.y, accuracy: 0.001)
    }
  }

  @MainActor
  func testDrawerFitsTheActivePaneAndExpandsForLargerText() throws {
    let window = CGRect(x: 0, y: 0, width: 669, height: 951)
    let hinge = CGRect(x: 0, y: 455, width: 669, height: 40)
    let panes = CanvasLayout.regions(in: window, division: hinge)
    let lower = try XCTUnwrap(panes.trackpad)
    for region in [lower, window, CGRect(x: 480, y: 24, width: 235, height: 360)] {
      let drawer = SessionDrawer.frame(in: region, division: nil, typeSize: .large)
      XCTAssertTrue(region.contains(drawer))
      XCTAssertEqual(drawer.maxX, region.maxX)
      XCTAssertEqual(drawer.height, region.height)
      XCTAssertEqual(
        SessionDrawer.frame(in: region, division: nil, typeSize: .accessibility3), region)
    }
    XCTAssertEqual(SessionDrawer.frame(in: window, division: hinge, typeSize: .large), lower)
  }

  func testRelativePointerStartsInViewAndSurvivesFramebufferChanges() {
    var viewport = Viewport()
    viewport.resize(view: CGSize(width: 400, height: 300), remote: CGSize(width: 800, height: 600))
    var pointer = DesktopPointer()
    XCTAssertEqual(pointer.position(in: viewport), CGPoint(x: 400, y: 300))
    pointer.record(CGPoint(x: 199.75, y: 700), in: viewport.remoteSize)
    viewport.resize(view: viewport.viewSize, remote: CGSize(width: 1601, height: 1201))
    XCTAssertEqual(pointer.position(in: viewport), CGPoint(x: 400, y: 1200))
  }

  func testDesktopLayoutAndBackingDensityAreIndependent() throws {
    let size = CGSize(width: 951, height: 669)
    let native = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3, singleHEVCPicture: true))
    let standard = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3))
    let mode = native.displayMode(at: 3)
    XCTAssertEqual(mode.logical, native.pixels(at: 3))
    XCTAssertEqual(mode.pixels, CGSize(width: 1904, height: 1340))
    XCTAssertFalse(native.displayMode(at: 1).retina)
    XCTAssertFalse(standard.displayMode(at: 3).retina)
    XCTAssertFalse(native.displayMode(at: 1.1).retina)
  }

  func testNativeMediaZoomFitsOneHEVCPictureAcrossPaneShapes() throws {
    for size in [
      CGSize(width: 951, height: 669), CGSize(width: 415, height: 669),
      CGSize(width: 390, height: 844), CGSize(width: 1200, height: 900),
    ] {
      let pane = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3, singleHEVCPicture: true))
      for zoom in [pane.zoomRange.lowerBound, 1, pane.zoomRange.upperBound] {
        let pixels = pane.pixels(at: zoom)
        XCTAssertLessThanOrEqual(pixels.width * pixels.height, 8_912_896)
        XCTAssertLessThanOrEqual(max(pixels.width, pixels.height), 4096)
        XCTAssertEqual(pixels.width / pixels.height, size.width / size.height, accuracy: 0.004)
      }
    }
  }

  func testZoomKeepsAnchorOnSameRemotePixel() {
    var viewport = Viewport()
    viewport.resize(
      view: CGSize(width: 800, height: 600), remote: CGSize(width: 1600, height: 1200))
    let anchor = CGPoint(x: 200, y: 200)
    let before = viewport.remotePoint(anchor)
    viewport.magnify(by: 2, at: anchor)
    let after = viewport.remotePoint(anchor)
    XCTAssertEqual(before.x, after.x, accuracy: 0.001)
    XCTAssertEqual(before.y, after.y, accuracy: 0.001)
  }
  func testResizingPreservesZoomAndBoundsCoordinates() {
    var viewport = Viewport()
    viewport.resize(
      view: CGSize(width: 800, height: 600), remote: CGSize(width: 1600, height: 1200))
    viewport.magnify(by: 3, at: CGPoint(x: 400, y: 300))
    viewport.resize(view: CGSize(width: 400, height: 600), remote: viewport.remoteSize)
    XCTAssertEqual(viewport.zoom, 3)
    XCTAssertEqual(viewport.remotePoint(CGPoint(x: -10000, y: 10000)), CGPoint(x: 0, y: 1199))
  }

  func testMovingPinchKeepsTheDesktopPointUnderBothFingers() {
    var viewport = Viewport()
    viewport.resize(
      view: CGSize(width: 800, height: 600), remote: CGSize(width: 1600, height: 1200))
    var midpoint = CGPoint(x: 370, y: 260)
    let pixel = viewport.remotePoint(midpoint)
    for (factor, next): (CGFloat, CGPoint) in [
      (2, CGPoint(x: 430, y: 315)), (1, CGPoint(x: 505, y: 360)),
      (8, CGPoint(x: 470, y: 310)), (2, CGPoint(x: 390, y: 220)),
    ] {
      viewport.magnify(by: factor, at: midpoint, movingTo: next)
      midpoint = next
      XCTAssertEqual(viewport.remotePoint(next).x, pixel.x, accuracy: 0.001)
      XCTAssertEqual(viewport.remotePoint(next).y, pixel.y, accuracy: 0.001)
    }
    XCTAssertEqual(viewport.zoom, 8)
    viewport.pan(by: CGPoint(x: -10_000, y: 10_000))
    XCTAssertEqual(viewport.desktopRect.maxX, viewport.viewSize.width, accuracy: 0.001)
    XCTAssertEqual(viewport.desktopRect.minY, 0, accuracy: 0.001)
    viewport.fit()
    XCTAssertFalse(viewport.isMagnified)
    viewport.resize(view: viewport.viewSize, remote: viewport.remoteSize, displayScale: .local(2))
    XCTAssertTrue(viewport.isMagnified)
  }
  func testResolutionUsesOneDensityForFoldedUnfoldedAndSplitPanes() throws {
    for size in [
      CGSize(width: 380, height: 790), CGSize(width: 875, height: 605),
      CGSize(width: 410, height: 605), CGSize(width: 875, height: 290),
      CGSize(width: 1400, height: 1100),
    ] {
      let pane = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3))
      var previous = pane.pixels(at: pane.zoomRange.lowerBound)
      for step in 0...40 {
        let zoom =
          pane.zoomRange.lowerBound + (pane.zoomRange.upperBound - pane.zoomRange.lowerBound)
          * CGFloat(step) / 40
        let pixels = pane.pixels(at: zoom)
        XCTAssertLessThanOrEqual(pixels.width, previous.width)
        XCTAssertLessThanOrEqual(pixels.height, previous.height)
        XCTAssertLessThanOrEqual(max(pixels.width, pixels.height), 4096)
        let density = min(3, 4096 / max(size.width, size.height)) / zoom
        XCTAssertEqual(pixels.width, size.width * density, accuracy: 1)
        XCTAssertEqual(pixels.height, size.height * density, accuracy: 1)
        previous = pixels
      }
    }
    XCTAssertNil(DesktopPane(size: .zero, nativeScale: 3))
  }

  func testDrawingAndHitTestingStayEdgeToEdgeDuringModeChanges() throws {
    var viewport = Viewport()
    for view in [CGSize(width: 800, height: 300), CGSize(width: 300, height: 800)] {
      let pane = try XCTUnwrap(DesktopPane(size: view, nativeScale: 3))
      let target = pane.pixels(at: 1.3)
      for remote in [CGSize(width: 1920, height: 1080), target] {
        for mode in [
          DesktopScale.matching(pixelsPerPoint: pane.presentationDensity(at: 1.3)), .local(2),
        ] {
          viewport.resize(view: view, remote: remote, displayScale: mode)
          for offset in [CGFloat(-5000), 0, 5000] {
            viewport.pan(by: CGPoint(x: offset, y: -offset))
            let rect = viewport.desktopRect
            XCTAssertLessThanOrEqual(rect.minX, 0.0001)
            XCTAssertLessThanOrEqual(rect.minY, 0.0001)
            XCTAssertGreaterThanOrEqual(rect.maxX, view.width - 0.0001)
            XCTAssertGreaterThanOrEqual(rect.maxY, view.height - 0.0001)
            let tap = CGPoint(x: view.width * 0.3, y: view.height * 0.7)
            let pixel = viewport.remotePoint(tap)
            XCTAssertEqual(rect.minX + pixel.x * viewport.pointScale, tap.x, accuracy: 0.0001)
            XCTAssertEqual(
              rect.minY + pixel.y * viewport.pointScale, tap.y, accuracy: 0.0001)
          }
        }
      }
    }
  }
  func testZoomPreviewCoversThePaneAtEveryThumbPosition() throws {
    let pane = try XCTUnwrap(DesktopPane(size: CGSize(width: 600, height: 450), nativeScale: 3))
    var viewport = Viewport()
    let original = pane.pixels(at: 1)
    for value: CGFloat in [1.4, 1.15, 0.8, 0.65, 0.9, 1.6] {
      viewport.resize(
        view: pane.size, remote: original,
        displayScale: .matching(pixelsPerPoint: pane.presentationDensity(at: value)))
      XCTAssertEqual(viewport.desktopRect.width / pane.size.width, max(1, value), accuracy: 0.0001)
      XCTAssertEqual(
        viewport.desktopRect.height / pane.size.height, max(1, value), accuracy: 0.0001)
      XCTAssertEqual(viewport.remoteSize, original)
    }
  }

  func testHighZoomResizesTheWholeDesktopAcrossPaneShapes() throws {
    for size in [
      CGSize(width: 951, height: 669), CGSize(width: 380, height: 790),
      CGSize(width: 415, height: 669), CGSize(width: 875, height: 290),
    ] {
      let pane = try XCTUnwrap(DesktopPane(size: size, nativeScale: 3))
      XCTAssertEqual(pane.zoomRange.upperBound, 5)
      var viewport = Viewport()
      var previous = pane.pixels(at: 3)
      for zoom: CGFloat in [3.5, 4, 4.5, 5] {
        let remote = pane.pixels(at: zoom)
        XCTAssertLessThan(remote.width, previous.width)
        XCTAssertLessThan(remote.height, previous.height)
        XCTAssertEqual(remote.width, size.width * 3 / zoom, accuracy: 1)
        XCTAssertEqual(remote.height, size.height * 3 / zoom, accuracy: 1)
        previous = remote
        viewport.resize(
          view: size, remote: remote,
          displayScale: .matching(pixelsPerPoint: pane.presentationDensity(at: zoom)))
        let rect = viewport.desktopRect
        // Rounding each framebuffer axis to an even pixel can trim an edge.
        let rounding =
          viewport.pointScale * (1 + max(size.width / size.height, size.height / size.width))
        XCTAssertEqual(rect.width, size.width, accuracy: rounding)
        XCTAssertEqual(rect.height, size.height, accuracy: rounding)
        let tap = CGPoint(x: size.width / 4, y: size.height / 3)
        let pixel = viewport.remotePoint(tap)
        XCTAssertEqual(rect.minX + pixel.x * viewport.pointScale, tap.x, accuracy: 0.001)
        XCTAssertEqual(rect.minY + pixel.y * viewport.pointScale, tap.y, accuracy: 0.001)
      }
    }
  }

  @MainActor func testTrackingSeparatesPreviewCommitAndCancellation() throws {
    let suite = "ZoomTests." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ProfileStore(suiteName: suite)
    let session = SessionModel(store: store, defaults: defaults)
    let original = session.display.displayZoom
    session.display.beginZoomTracking()
    for value: CGFloat in [1.2, 2, 5, 4.5] {
      session.display.previewZoom(value)
      XCTAssertEqual(session.display.effectiveZoom, value)
      XCTAssertEqual(session.display.displayZoom, original)
    }
    session.display.cancelZoomTracking()
    XCTAssertNil(session.display.trackingZoom)
    XCTAssertEqual(session.display.displayZoom, original)
    session.display.beginZoomTracking()
    session.display.previewZoom(5)
    session.display.commitZoom(5)
    XCTAssertNil(session.display.trackingZoom)
    XCTAssertEqual(session.display.displayZoom, 5)
    XCTAssertEqual(SessionModel(store: store, defaults: defaults).display.effectiveZoom, 5)
    session.display.previewZoom(2)
    XCTAssertEqual(session.display.displayZoom, 5)

    let control = DesktopZoomSlider.TrackingSlider(frame: .zero)
    control.maximumValue = 5
    control.session = session
    session.display.beginZoomTracking()
    session.display.previewZoom(2)
    control.cancelTracking(with: nil)
    control.value = 2
    control.valueChanged()
    XCTAssertNil(session.display.trackingZoom)
    XCTAssertEqual(session.display.displayZoom, 5)
  }

  @MainActor func testTwoFingerControlsAndVoiceOverPreserveTheDesktop() throws {
    let session = SessionModel(store: ProfileStore())
    let input = InputSurface()
    input.session = session
    XCTAssertFalse(session.controlsVisible)
    let tap = try XCTUnwrap(
      input.gestureRecognizers?.compactMap { $0 as? UITapGestureRecognizer }
        .first { $0.numberOfTouchesRequired == 2 })
    XCTAssertTrue(tap.isEnabled)
    let action = try XCTUnwrap(
      input.accessibilityCustomActions?.first { $0.name == "Session controls" })
    let handler = try XCTUnwrap(action.actionHandler)
    XCTAssertTrue(handler(action))
    XCTAssertTrue(session.controlsVisible)
    XCTAssertTrue(handler(action))
    XCTAssertFalse(session.controlsVisible)
    XCTAssertTrue(input.accessibilityPerformEscape())
    XCTAssertTrue(session.controlsVisible)
  }

  func testHeldPointerStartsOneDragAtTheOriginalTouch() {
    let anchor = CGPoint(x: 120, y: 83)
    var press = HeldPointer(start: .zero, anchor: anchor)
    XCTAssertFalse(press.beginDrag(at: CGPoint(x: 1, y: 1)))
    XCTAssertFalse(press.dragging)
    XCTAssertTrue(press.beginDrag(at: CGPoint(x: 0, y: 4)))
    XCTAssertTrue(press.dragging)
    XCTAssertFalse(press.beginDrag(at: CGPoint(x: 20, y: 40)))
    XCTAssertEqual(press.anchor, anchor)
  }

  func testDesktopAndTrackpadAvoidBothFoldDirections() {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
    for division in [
      CGRect(x: 480, y: 0, width: 40, height: 800), CGRect(x: 0, y: 380, width: 1000, height: 40),
    ] {
      let regions = CanvasLayout.regions(in: bounds, division: division)
      XCTAssertFalse(regions.desktop.intersects(division))
      XCTAssertNotNil(regions.trackpad)
      XCTAssertFalse(regions.trackpad?.intersects(division) ?? true)
    }
  }
}

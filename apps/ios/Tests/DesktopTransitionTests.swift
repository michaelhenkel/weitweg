import MetalKit
import XCTest

@testable import Weitweg

final class DesktopTransitionTests: XCTestCase {
  private func viewport(_ size: CGSize) -> Viewport {
    var layout = Viewport()
    layout.resize(view: size, remote: size, displayScale: .resizing)
    return layout
  }

  func testHostedOrientationChangesWithoutACoordinatorTransform() throws {
    let orientations: [UIInterfaceOrientation] = [
      .portrait, .landscapeRight, .portraitUpsideDown, .landscapeLeft,
    ]
    let wide = CGSize(width: 951, height: 669)
    let tall = CGSize(width: 669, height: 951)
    for from in orientations {
      XCTAssertEqual(from.rotation(to: .unknown), .identity)
      XCTAssertEqual(from.rotation(to: from), .identity)
      for to in orientations where from != to {
        let start = from.isLandscape ? wide : tall
        let destination = to.isLandscape ? wide : tall
        let turn = try XCTUnwrap(
          DesktopRotation(
            id: UUID(), from: start, to: destination, transform: from.rotation(to: to)))
        XCTAssertEqual(abs(turn.radians), start == destination ? .pi : .pi / 2, accuracy: 1e-9)
        guard start != destination else { continue }
        let middle = CGRect(x: 0, y: 0, width: 810, height: 810)
        let projection = turn.projection(canvas: middle, paneCenter: CGPoint(x: 405, y: 405))
        let frame = DesktopTransition.frame(
          for: viewport(start), visible: middle.size, projection: projection)
        let size = frame.layout.desktopRect.size
        XCTAssertEqual((size.width + size.height) / sqrt(2), wide.height, accuracy: 1e-6)
      }
    }
  }

  func testLatePictureChangesOnlyOpacityInBothDirections() throws {
    let landscape = CGSize(width: 951, height: 669)
    let portrait = CGSize(width: 669, height: 951)
    let keyboard = CGSize(width: 951, height: 380)
    for (source, pane) in [
      (portrait, landscape), (landscape, portrait),
      (landscape, keyboard), (keyboard, landscape),
    ] {
      let retained = viewport(source).fitted(in: pane)
      let old = DesktopTransition.frame(for: retained, visible: pane)
      let target = DesktopTransition.frame(for: viewport(pane), visible: pane)
      XCTAssertEqual(target.rect, SIMD4(0, 0, 1, 1))
      XCTAssertEqual(old.rect.x * 2 + old.rect.z, 1, accuracy: 1e-6)
      XCTAssertEqual(old.rect.y * 2 + old.rect.w, 1, accuracy: 1e-6)
      XCTAssertEqual(max(old.rect.z, old.rect.w), 1, accuracy: 1e-6)
      for arrival in [0.0, 0.77, 1.6, 4.0] {
        let fade = try XCTUnwrap(DesktopTransition.Dissolve(from: retained, to: pane, at: arrival))
        var previous: Float = 1
        for sample in 1...12 {
          let time = arrival + Double(sample) / 120
          XCTAssertLessThan(fade.opacity(at: time), previous)
          XCTAssertEqual(fade.fit, old.rect)
          previous = fade.opacity(at: time)
        }
        XCTAssertEqual(previous, 0, accuracy: 1e-6)
      }
    }
  }

  func testDissolveExcludesPinchUnchangedModeAndFirstLayout() {
    let tall = CGSize(width: 669, height: 951)
    let wide = CGSize(width: 951, height: 669)
    XCTAssertNil(DesktopTransition.Dissolve(from: viewport(tall), to: wide, at: 0))
    var retained = viewport(tall).fitted(in: wide)
    XCTAssertNil(DesktopTransition.Dissolve(from: retained, to: tall, at: 0))
    retained.magnify(by: 2, at: .zero)
    XCTAssertNil(DesktopTransition.Dissolve(from: retained, to: wide, at: 0))
  }

  func testEveryPanePairKeepsCornersAndPointerAlignedThroughReversal() {
    let panes = [
      CGSize(width: 402, height: 874), CGSize(width: 874, height: 402),
      CGSize(width: 669, height: 951), CGSize(width: 951, height: 669),
      CGSize(width: 669, height: 456), CGSize(width: 457, height: 669),
      CGSize(width: 951, height: 380), CGSize(width: 402, height: 530),
      CGSize(width: 874, height: 156),
    ]
    for start in panes {
      for end in panes where end != start {
        let old = viewport(start)
        let new = old.fitted(in: end)
        var destination = new
        for tick in 0...120 {
          if tick == 60 {
            destination = old
          }
          let t = CGFloat(min(tick, 120 - tick)) / 60
          let pane = CGSize(
            width: start.width + (end.width - start.width) * t,
            height: start.height + (end.height - start.height) * t)
          let cover = max(
            pane.width / destination.viewSize.width, pane.height / destination.viewSize.height)
          let backing = CGSize(
            width: destination.viewSize.width * cover, height: destination.viewSize.height * cover)
          let frame = DesktopTransition.frame(for: destination, visible: pane)
          let rect = frame.rect
          let width = CGFloat(rect.z) * backing.width
          let height = CGFloat(rect.w) * backing.height
          XCTAssertEqual(rect.x + rect.z / 2, 0.5, accuracy: 0.00001)
          XCTAssertEqual(rect.y + rect.w / 2, 0.5, accuracy: 0.00001)
          XCTAssertEqual(width / start.width, height / start.height, accuracy: 0.00001)
          let coverage = max(width / pane.width, height / pane.height)
          XCTAssertEqual(coverage, 1, accuracy: 0.00001)
          XCTAssertEqual(coverage, frame.layout.presentationScale, accuracy: 0.00001)
          XCTAssertEqual(frame.layout.desktopRect.width, width, accuracy: 0.001)
          XCTAssertEqual(frame.layout.desktopRect.height, height, accuracy: 0.001)
          let location = CGPoint(x: pane.width / 2 + width / 4, y: pane.height / 2 - height / 4)
          let point = frame.layout.remotePoint(location)
          XCTAssertEqual(point.x, start.width * 0.75, accuracy: 0.001)
          XCTAssertEqual(point.y, start.height / 4, accuracy: 0.001)
        }
      }
    }
  }

  func testQuarterTurnsFitTheDisplayAtEveryAngleInBothDirections() throws {
    for start in [CGSize(width: 951, height: 669), CGSize(width: 402, height: 874)] {
      let end = CGSize(width: start.height, height: start.width)
      let forward = try XCTUnwrap(
        DesktopRotation(
          id: UUID(), from: start, to: end, transform: CGAffineTransform(rotationAngle: .pi / 2)))
      let reverse = try XCTUnwrap(
        DesktopRotation(
          id: UUID(), from: end, to: start, transform: CGAffineTransform(rotationAngle: -.pi / 2)))
      for tick in 0...180 {
        let fraction = CGFloat(tick) / 180
        let canvas = CGRect(
          x: 0, y: 0,
          width: start.width + (end.width - start.width) * fraction,
          height: start.height + (end.height - start.height) * fraction)
        for height in [canvas.height, canvas.height / 2] {
          let pane = CGSize(width: canvas.width, height: height)
          let center = CGPoint(x: canvas.midX, y: height / 2)
          let projection = forward.projection(canvas: canvas, paneCenter: center)
          let returning = reverse.projection(canvas: canvas, paneCenter: center)
          let layout = viewport(start).fitted(in: pane)
          let frame = DesktopTransition.frame(for: layout, visible: pane, projection: projection)
          let back = DesktopTransition.frame(for: layout, visible: pane, projection: returning)
          let rect = frame.layout.desktopRect
          XCTAssertEqual(rect.width / start.width, rect.height / start.height, accuracy: 1e-9)
          XCTAssertEqual(rect.width, back.layout.desktopRect.width, accuracy: 1e-8)
          let angle = (1 - fraction) * .pi / 2
          var clearance = min(pane.width - rect.width, pane.height - rect.height)
          for x in [rect.minX, rect.maxX] {
            for y in [rect.minY, rect.maxY] {
              let point = CGPoint(x: x - canvas.midX, y: y - canvas.midY)
                .applying(CGAffineTransform(rotationAngle: angle))
              clearance = min(
                clearance, end.width / 2 - abs(point.x), end.height / 2 - abs(point.y))
            }
          }
          XCTAssertEqual(clearance, 0, accuracy: 1e-8)
        }
      }
    }
  }

  func testAperturesMatchInterruptedTurnsAndPaddedDrawables() throws {
    let start = CGSize(width: 951, height: 669)
    let end = CGSize(width: 669, height: 951)
    let forward = try XCTUnwrap(
      DesktopRotation(
        id: UUID(), from: start, to: end, transform: CGAffineTransform(rotationAngle: .pi / 2)))
    let back = try XCTUnwrap(
      DesktopRotation(
        id: UUID(), from: end, to: start, transform: CGAffineTransform(rotationAngle: -.pi / 2)))
    let a = CGRect(origin: .zero, size: start)
    let b = CGRect(origin: .zero, size: end)
    let frames = forward.apertures(from: start, pane: a, to: b, source: start, previous: start)
    for (index, aperture) in frames.enumerated() {
      let t = CGFloat(index) / CGFloat(frames.count - 1)
      let canvas = CGSize(
        width: start.width + (end.width - start.width) * t,
        height: start.height + (end.height - start.height) * t)
      let scale =
        min(aperture.width / end.width, aperture.height / end.height) * end.width / start.width
      let theta = CGFloat.pi * t / 2
      let projected = start.width * sin(theta) + start.height * cos(theta)
      XCTAssertEqual(projected * scale, start.height, accuracy: 1e-8)
      let reversed = try XCTUnwrap(
        back.apertures(
          from: canvas, pane: CGRect(origin: .zero, size: canvas), to: a, source: start,
          previous: end
        ).first)
      let oldScale =
        min(reversed.width / end.width, reversed.height / end.height) * end.width / start.width
      let newScale = min(reversed.width / start.width, reversed.height / start.height)
      XCTAssertEqual(oldScale, scale, accuracy: 1e-8)
      XCTAssertEqual(newScale, scale, accuracy: 1e-8)
    }
  }

  func testEquivalentHalfTurnKeepsCornersVisibleWithoutChangingTheDestination() throws {
    let size = CGSize(width: 951, height: 669)
    let frame = CGRect(origin: .zero, size: size)
    let turn = try XCTUnwrap(
      DesktopRotation(
        id: UUID(), from: size, to: size, transform: CGAffineTransform(rotationAngle: .pi)))
    let samples = turn.apertures(from: size, pane: frame, to: frame, source: size, previous: size)
    XCTAssertEqual(try XCTUnwrap(samples.first).width, size.width, accuracy: 1e-8)
    XCTAssertEqual(samples[samples.count / 2].width, size.height, accuracy: 1e-8)
    XCTAssertEqual(try XCTUnwrap(samples.last).width, size.width, accuracy: 1e-8)
  }

  func testKeyboardSpringFillsTheLivePaneOnEitherSideOfTheFitBoundary() {
    let tall = CGSize(width: 951, height: 669)
    let short = CGSize(width: 951, height: 394)
    for source in [tall, short, CGSize(width: 951, height: 490)] {
      for destination in [tall, short] {
        let fit = min(destination.width / source.width, destination.height / source.height)
        for tick in 0...300 {
          let pane = CGSize(width: tall.width, height: short.height + CGFloat(tick))
          let size = DesktopTransition.aperture(in: pane, target: destination, source: source)
          let scale = min(size.width / destination.width, size.height / destination.height) * fit
          XCTAssertEqual(
            scale, min(pane.width / source.width, pane.height / source.height), accuracy: 1e-9)
        }
      }
    }
  }

  func testKeyboardAndHingeChangesDoNotCreateRotation() {
    XCTAssertNil(
      DesktopRotation(
        id: UUID(), from: CGSize(width: 951, height: 669),
        to: CGSize(width: 951, height: 380), transform: .identity))
  }

  @MainActor
  func testDisplayLinkFollowsAReversingPaneWithoutNetworkFrames() async throws {
    let scene = try await foregroundTestScene()
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let initial = CGSize(width: 300, height: 420)
    let typing = CGSize(width: 300, height: 160)
    let surface = DesktopSurface(frame: CGRect(origin: .zero, size: initial))
    controller.view.addSubview(surface)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    let renderer = try DesktopRenderer(view: surface)
    renderer.viewport = viewport(initial)
    renderer.setActive(true)
    let first = expectation(description: "Initial desktop")
    renderer.layoutPresented = { _, _ in first.fulfill() }
    let data = Data(repeating: 120, count: 300 * 420 * 4)
    let patch = Patch(x: 0, y: 0, width: 300, height: 420, pixels: data)
    try await renderer.upload(Frame(width: 300, height: 420, patches: [patch], canResize: true))
    await fulfillment(of: [first], timeout: 5)

    func animate(to size: CGSize) {
      UIView.animate(
        withDuration: 0.45, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]
      ) {
        renderer.viewport.resize(
          view: size, remote: initial, displayScale: size == initial ? .resizing : .retaining)
        surface.frame.size = size
        surface.layoutIfNeeded()
      }
    }
    let crossed = expectation(description: "A frame inside the keyboard transition")
    let restored = expectation(description: "Original desktop after interruption")
    var times: [TimeInterval] = []
    var heights: [CGFloat] = []
    var reverse = false
    renderer.layoutPresented = { layout, time in
      let size = layout.viewSize
      XCTAssertEqual(layout.remoteSize, initial)
      XCTAssertEqual(layout.desktopRect.midY, size.height / 2, accuracy: 0.001)
      XCTAssertEqual(
        layout.desktopRect.height, min(size.height, initial.height) * layout.presentationScale,
        accuracy: 0.001)
      let live = renderer.inputViewport
      XCTAssertEqual(live.desktopRect.midY, live.viewSize.height / 2, accuracy: 0.001)
      XCTAssertEqual(
        live.desktopRect.width / live.desktopRect.height, initial.width / initial.height,
        accuracy: 0.00001)
      times.append(time)
      heights.append(size.height)
      if !reverse, size.height < 340 {
        reverse = true
        crossed.fulfill()
        animate(to: initial)
      } else if reverse, size == initial, layout.drawsFullSource {
        restored.fulfill()
      }
    }
    defer { renderer.layoutPresented = nil }
    animate(to: typing)
    await fulfillment(of: [crossed, restored], timeout: 5, enforceOrder: true)
    let minimum = try XCTUnwrap(heights.min())
    XCTAssertGreaterThan(minimum, typing.height)
    XCTAssertGreaterThan(times.count, 4)
    XCTAssertEqual(heights.last, initial.height)
    let gaps = zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }
    if let index = gaps.indices.max(by: { gaps[$0] < gaps[$1] }) {
      let step = abs(heights[index + 1] - heights[index])
      let median = gaps.sorted()[gaps.count / 2]
      print(
        "DUO_LOCAL_REVERSAL frames=\(times.count) median_ms=\(median) max_ms=\(gaps[index]) index=\(index) step_pt=\(step)"
      )
    }

    // The retained drawable stays uniformly scaled through the final handoff.
    let handoff = expectation(description: "New drawable pool takes over")
    renderer.layoutPresented = { layout, _ in
      guard layout.viewSize == typing else { return }
      XCTAssertEqual(surface.metalLayer.contentsGravity, .resizeAspect)
      renderer.layoutPresented = nil
      handoff.fulfill()
    }
    animate(to: typing)
    await fulfillment(of: [handoff], timeout: 5)
  }

}

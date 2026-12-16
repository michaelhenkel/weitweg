import MetalKit
import XCTest

@testable import Weitweg

final class DesktopTransitionTests: XCTestCase {
  private func viewport(_ size: CGSize) -> Viewport {
    var layout = Viewport()
    layout.resize(view: size, remote: size, displayScale: .resizing)
    return layout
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
        var transition = DesktopTransition()
        let old = viewport(start)
        let new = old.fitted(in: end)
        transition.move(from: old, to: new, at: 0)
        var destination = new
        for tick in 0...120 {
          if tick == 60 {
            destination = old
            transition.move(from: new, to: old, at: 0.5)
          }
          let t = CGFloat(min(tick, 120 - tick)) / 60
          let pane = CGSize(
            width: start.width + (end.width - start.width) * t,
            height: start.height + (end.height - start.height) * t)
          let backing = CGSize(
            width: max(start.width, end.width), height: max(start.height, end.height))
          let frame = transition.frame(
            for: destination, visible: pane, centeredIn: backing, at: Double(tick) / 120)
          let rect = frame.rect
          let width = CGFloat(rect.z) * backing.width
          let height = CGFloat(rect.w) * backing.height
          XCTAssertEqual(rect.x + rect.z / 2, 0.5, accuracy: 0.00001)
          XCTAssertEqual(rect.y + rect.w / 2, 0.5, accuracy: 0.00001)
          XCTAssertEqual(width / start.width, height / start.height, accuracy: 0.00001)
          let coverage = max(width / pane.width, height / pane.height)
          XCTAssertGreaterThanOrEqual(coverage, 0.85999)
          XCTAssertLessThanOrEqual(coverage, 1.00001)
          XCTAssertEqual(coverage, frame.layout.presentationScale, accuracy: 0.00001)
          XCTAssertEqual(frame.layout.desktopRect.width, width, accuracy: 0.001)
          XCTAssertEqual(frame.layout.desktopRect.height, height, accuracy: 0.001)
          let location = CGPoint(x: pane.width / 2 + width / 4, y: pane.height / 2 - height / 4)
          let point = frame.layout.remotePoint(location)
          XCTAssertEqual(point.x, start.width * 0.75, accuracy: 0.001)
          XCTAssertEqual(point.y, start.height / 4, accuracy: 0.001)
        }
        XCTAssertFalse(transition.isActive)
      }
    }
  }

  func testReversalDuringDissolvePreservesTheCurrentMixAndReleasesOldTexture() throws {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    func image(_ width: Int, _ height: Int) throws -> any MTLTexture {
      try XCTUnwrap(
        device.makeTexture(
          descriptor: .texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)))
    }
    let portrait = viewport(CGSize(width: 20, height: 30))
    let landscape = viewport(CGSize(width: 30, height: 20))
    var transition = DesktopTransition()
    let a = try image(20, 30)
    let b = try image(30, 20)
    transition.replace(a, layout: portrait, with: landscape.remoteSize, at: 1)
    let reversal = 1.039
    let forward = transition.frame(for: landscape, visible: landscape.viewSize, at: reversal)
    let old = try XCTUnwrap(forward.outgoing)
    XCTAssertTrue(old.texture === a)
    XCTAssertGreaterThan(old.opacity, 0.5)
    XCTAssertLessThan(old.opacity, 1)
    transition.move(from: landscape, to: landscape.fitted(in: portrait.viewSize), at: reversal)
    transition.replace(b, layout: landscape, with: portrait.remoteSize, at: reversal)
    let reverse = transition.frame(for: portrait, visible: landscape.viewSize, at: reversal)
    let retained = try XCTUnwrap(reverse.outgoing)
    XCTAssertTrue(retained.texture === b)
    XCTAssertEqual(retained.opacity + old.opacity, 1, accuracy: 0.00001)
    // The new backing is portrait. Aspect fill shows its center 20 of 45 points.
    func visibleRect(_ rect: SIMD4<Float>) -> SIMD4<Float> {
      SIMD4(rect.x, (rect.y * 45 - 12.5) / 20, rect.z, rect.w * 45 / 20)
    }
    for axis in 0..<4 {
      XCTAssertEqual(visibleRect(retained.rect)[axis], forward.rect[axis], accuracy: 0.00001)
      XCTAssertEqual(visibleRect(reverse.rect)[axis], old.rect[axis], accuracy: 0.00001)
    }
    let settled = transition.frame(for: portrait, visible: portrait.viewSize, at: 2)
    XCTAssertNil(settled.outgoing)
    XCTAssertEqual(settled.rect, SIMD4(0, 0, 1, 1))
    XCTAssertFalse(transition.isActive)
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
      XCTAssertEqual(renderer.inputViewport.desktopRect, layout.desktopRect)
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

    // Finish a second change. The outgoing drawable already fits the desktop.
    // Applying aspect fit again here shrinks the image for a few refreshes.
    let handoff = expectation(description: "New drawable pool takes over")
    renderer.layoutPresented = { layout, _ in
      guard layout.viewSize == typing, surface.movingBacking == nil else { return }
      XCTAssertEqual(surface.metalLayer.contentsGravity, .center)
      renderer.layoutPresented = nil
      handoff.fulfill()
    }
    animate(to: typing)
    await fulfillment(of: [handoff], timeout: 5)
  }

  func testStaticHoldParksAndZoomInterruptsMotion() {
    var transition = DesktopTransition()
    let initial = viewport(CGSize(width: 600, height: 900))
    var typing = initial.fitted(in: CGSize(width: 600, height: 560))
    transition.move(from: initial, to: typing, at: 0)
    let end = transition.frame(for: typing, visible: typing.viewSize, at: 5)
    XCTAssertFalse(end.needsTransitionPipeline)
    XCTAssertFalse(transition.isActive)
    XCTAssertEqual(end.layout, typing)
    transition.move(from: initial, to: typing, at: 7)
    XCTAssertTrue(transition.isActive)
    typing.resize(view: typing.viewSize, remote: typing.remoteSize, displayScale: .local(2))
    transition.move(from: initial, to: typing, at: 7.01)
    XCTAssertFalse(transition.isActive)
  }
}

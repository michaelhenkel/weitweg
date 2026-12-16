import UIKit
import XCTest

@testable import Weitweg

/// A bright desktop and a dark, centered square expose clipping, scale changes
/// and nonuniform stretching in a device recording. No Mac connection is involved.
final class CanvasMotionTests: XCTestCase {
  @MainActor
  func testSoftwareKeyboardWithOnePicture() async throws {
    let scene = try await foregroundTestScene()
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let name = "Motion." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let session = SessionModel(store: ProfileStore(suiteName: name), defaults: defaults)
    let source = CGSize(width: 670, height: 952)
    session.display.setSource(size: source, resizable: true)
    func configuration() -> CanvasConfiguration {
      CanvasConfiguration(
        rendering: true, connected: true, desktopDescription: "", menuOpen: false,
        touchMode: .direct, showKeyboard: session.showKeyboard, fitGeneration: 0,
        resizeToWindow: true, canResize: true, displayZoom: 1)
    }
    let controller = CanvasController(session: session, configuration: configuration())
    window.rootViewController = controller
    window.makeKeyAndVisible()
    defer {
      session.renderer?.layoutPresented = nil
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    controller.view.layoutIfNeeded()
    let renderer = try XCTUnwrap(session.renderer)
    let first = expectation(description: "Single source frame")
    renderer.layoutPresented = { _, _ in first.fulfill() }
    var pixels = Data(repeating: 240, count: 670 * 952 * 4)
    let line = Data(repeating: 16, count: 300 * 4)
    for row in 326..<626 {
      let start = (row * 670 + 185) * 4
      pixels.replaceSubrange(start..<(start + line.count), with: line)
    }
    let patch = Patch(x: 0, y: 0, width: 670, height: 952, pixels: pixels)
    try await renderer.upload(Frame(width: 670, height: 952, patches: [patch], canResize: true))
    await fulfillment(of: [first], timeout: 5)

    func check(
      _ label: String, until ready: @escaping (CGSize) -> Bool, change: () -> Void
    ) async throws {
      let goal = expectation(description: label)
      let initial = renderer.viewport.viewSize
      var frames: [TimeInterval] = []
      var minimum: CGFloat = 1
      let started = CACurrentMediaTime()
      renderer.layoutPresented = { layout, time in
        XCTAssertEqual(layout.remoteSize, source)
        let size = layout.viewSize
        let rect = layout.desktopRect
        XCTAssertEqual(rect.width / rect.height, source.width / source.height, accuracy: 0.00001)
        XCTAssertLessThanOrEqual(rect.width, size.width + 1)
        XCTAssertLessThanOrEqual(rect.height, size.height + 1)
        frames.append(time)
        if size != initial, size == renderer.viewport.viewSize, ready(size) {
          minimum = min(minimum, layout.presentationScale)
          guard layout.drawsFullSource || (minimum < 0.88 && layout.presentationScale >= 0.91)
          else { return }
          renderer.layoutPresented = nil
          goal.fulfill()
        }
      }
      change()
      await fulfillment(of: [goal], timeout: 5)
      renderer.layoutPresented = nil
      let firstTime = try XCTUnwrap(frames.first)
      let lastTime = try XCTUnwrap(frames.last)
      let gaps = zip(frames.dropFirst(), frames).map { ($0 - $1) * 1000 }.sorted()
      print(
        "DUO_CANVAS \(label) layouts=\(frames.count) first_ms=\((firstTime-started)*1000) duration_ms=\((lastTime-started)*1000) max_gap_ms=\(gaps.last ?? 0)"
      )
      XCTAssertGreaterThan(frames.count, 2, "No intermediate Metal presentations for \(label)")
    }

    let full = renderer.viewport.viewSize
    for show in [true, false] {
      try await check(
        show ? "show" : "hide", until: { show ? $0.height < full.height : $0 == full },
        change: {
          controller.canvas.toggleKeyboard()
          controller.canvas.update(configuration: configuration())
        })
    }
  }
}

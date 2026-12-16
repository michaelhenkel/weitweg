import UIKit
import XCTest

@testable import Weitweg

/// Runs the production canvas against a scripted Mac that answers as late as a
/// real one. Record the simulator to see what UIKit, Core Animation and Metal
/// put on the display together.
final class CanvasMotionTests: XCTestCase {
  @MainActor
  func testKeyboardShowsTheNextLayoutBeforeTheMacReplies() async throws {
    let canvas = try await makeCanvas()
    defer { canvas.close() }
    let full = canvas.renderer.viewport.viewSize
    for (label, ready) in [
      ("keyboard-open", { (size: CGSize) in size.height < full.height - 44 }),
      ("keyboard-close", { (size: CGSize) in size == full }),
    ] {
      try await canvas.check(label, pane: ready, change: { canvas.toggleKeyboard() })
    }
  }

  @MainActor
  func testRotationShowsTheNextLayoutBeforeTheMacReplies() async throws {
    let canvas = try await makeCanvas()
    defer { canvas.close() }
    let full = canvas.renderer.viewport.viewSize
    let turned = CGSize(width: full.height, height: full.width)
    let upright = full.width < full.height
    let there: UIInterfaceOrientationMask = upright ? .landscapeRight : .portrait
    let back: UIInterfaceOrientationMask = upright ? .portrait : .landscapeRight
    for (label, size, orientation) in [("turn", turned, there), ("return", full, back)] {
      try await canvas.check(
        label, pane: { $0 == size }, change: { canvas.turn(to: orientation) })
    }
  }

  /// Turning back before the Mac replies must restore the original desktop.
  @MainActor
  func testKeyboardReversalReturnsToTheOriginalPicture() async throws {
    let canvas = try await makeCanvas()
    defer { canvas.close() }
    let original = canvas.renderer.viewport
    canvas.toggleKeyboard()
    try await canvas.wait { canvas.renderer.viewport.reflow != nil }
    try await Task.sleep(for: .milliseconds(450))
    canvas.toggleKeyboard()
    try await canvas.wait {
      canvas.renderer.viewport == original && canvas.renderer.inputViewport == original
        && canvas.session.display.pendingMode == nil
    }
  }

  @MainActor
  private func makeCanvas() async throws -> ScriptedCanvas {
    let canvas = try ScriptedCanvas(scene: try await foregroundTestScene())
    try await canvas.open()
    return canvas
  }
}

@MainActor
private final class ScriptedCanvas {
  let session: SessionModel
  let mac: ScriptedMac
  let renderer: DesktopRenderer
  private let controller: CanvasController
  private let window: UIWindow
  private let previous: UIWindow?
  private let suite = "Motion." + UUID().uuidString
  private let defaults: UserDefaults

  init(scene: UIWindowScene) throws {
    defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    // One Mac point per UIKit point on a 3x display.
    defaults.set(3.0, forKey: "remote.displayZoom")
    session = SessionModel(store: ProfileStore(suiteName: suite), defaults: defaults)
    mac = ScriptedMac(session: session)
    previous = scene.keyWindow
    window = UIWindow(windowScene: scene)
    controller = CanvasController(session: session, configuration: Self.configuration(session))
    window.rootViewController = controller
    window.makeKeyAndVisible()
    controller.view.layoutIfNeeded()
    renderer = try XCTUnwrap(session.renderer)
  }

  private static func configuration(_ session: SessionModel) -> CanvasConfiguration {
    CanvasConfiguration(
      rendering: true, connected: true, desktopDescription: "", menuOpen: false,
      touchMode: .direct, showKeyboard: session.showKeyboard, fitGeneration: 0,
      resizeToWindow: true, canResize: true, displayZoom: session.display.displayZoom)
  }

  func open() async throws {
    let pane = try XCTUnwrap(session.display.pane)
    try await mac.open(pane.pixels(at: session.display.displayZoom))
    try await wait { self.renderer.presentedViewport?.drawsFullSource == true }
    try await Task.sleep(for: .milliseconds(600))
  }

  func close() {
    renderer.layoutPresented = nil
    window.isHidden = true
    previous?.makeKeyAndVisible()
    defaults.removePersistentDomain(forName: suite)
  }

  func toggleKeyboard() {
    controller.canvas.toggleKeyboard()
    controller.canvas.update(configuration: Self.configuration(session))
  }

  func turn(to orientation: UIInterfaceOrientationMask) {
    window.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: orientation)) { error in
      XCTFail("The scene did not turn: \(error.localizedDescription)")
    }
  }

  func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in MainActor.assumeIsolated { condition() } }, object: nil)
    let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 10)
    XCTAssertEqual(result, .completed)
    if result != .completed { throw CancellationError() }
  }

  /// The stand-in must reach the display long before the Mac's own picture,
  /// and neither may move the desktop once the pane is at rest.
  func check(
    _ label: String, pane ready: @escaping (CGSize) -> Bool, change: () -> Void
  ) async throws {
    let start = CACurrentMediaTime()
    let source = renderer.viewport.remoteSize
    var standIn: TimeInterval?
    var picture: TimeInterval?
    renderer.reflowPresented = { layout, time in
      XCTAssertEqual(layout.remoteSize, source)
      XCTAssertEqual(layout.desktopRect.minX, 0, accuracy: 0.001)
      XCTAssertEqual(layout.desktopRect.minY, 0, accuracy: 0.001)
      if standIn == nil, ready(layout.viewSize) { standIn = time }
    }
    renderer.layoutPresented = { layout, time in
      XCTAssertTrue(layout.drawsFullSource)
      if picture == nil, ready(layout.viewSize) { picture = time }
    }
    change()
    try await wait { picture != nil }
    renderer.reflowPresented = nil
    renderer.layoutPresented = nil
    let first = try XCTUnwrap(standIn, "No stand-in for \(label)")
    let last = try XCTUnwrap(picture)
    print(
      "DUO_CANVAS \(label) standInMs=\((first - start) * 1000) pictureMs=\((last - start) * 1000) requests=\(mac.requests.count)"
    )
    // UIKit takes longer to load its first keyboard. The Mac's reply starts
    // after the pane is known in either case.
    XCTAssertGreaterThan(last - first, 0.8)
    try await Task.sleep(for: .milliseconds(700))
  }
}

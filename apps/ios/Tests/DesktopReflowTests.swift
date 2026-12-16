import MetalKit
import XCTest

@testable import Weitweg

final class DesktopReflowTests: XCTestCase {
  private static let panes = [
    CGSize(width: 951, height: 669), CGSize(width: 669, height: 951),
    CGSize(width: 951, height: 394), CGSize(width: 669, height: 592),
    CGSize(width: 455, height: 669), CGSize(width: 669, height: 455),
    CGSize(width: 466, height: 678), CGSize(width: 678, height: 466),
    CGSize(width: 466, height: 374), CGSize(width: 678, height: 174),
  ]

  private func mode(_ pane: CGSize, zoom: CGFloat = 2.5) throws -> DesktopMode {
    try XCTUnwrap(
      DesktopPane(size: pane, nativeScale: 3, keyboardConstrained: pane.height < 420)
    ).displayMode(at: zoom)
  }

  func testEveryPanePairKeepsWindowsInPlaceWhenTheMacReplies() throws {
    for start in Self.panes {
      for end in Self.panes where end != start {
        let source = try mode(start)
        let target = try mode(end)
        let reflow = try XCTUnwrap(DesktopReflow(from: source, to: target, in: end))
        var waiting = Viewport()
        waiting.resize(view: end, remote: source.pixels, displayScale: .reflowing(reflow))
        var delivered = Viewport()
        delivered.resize(view: end, remote: target.pixels, displayScale: .resizing)
        XCTAssertEqual(waiting.pointScale, delivered.pointScale, accuracy: 1e-9)
        XCTAssertEqual(waiting.span(of: source.logical), target.logical.width)
        for rect in [waiting.desktopRect, delivered.desktopRect] {
          XCTAssertEqual(rect.minX, 0, accuracy: 1e-9)
          XCTAssertEqual(rect.minY, 0, accuracy: 1e-9)
        }
        let button = CGPoint(x: 90, y: 60)
        let before = waiting.remotePoint(button)
        let after = delivered.remotePoint(button)
        XCTAssertEqual(before.x, after.x, accuracy: 1e-9)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-9)
      }
    }
  }

  func testStandInEndsWithTheRequestedLayoutAtEitherDensity() throws {
    let source = DesktopMode(logical: CGSize(width: 800, height: 600))
    let target = DesktopMode(logical: CGSize(width: 600, height: 800), retina: true)
    let reflow = try XCTUnwrap(DesktopReflow(from: source, to: target, in: target.logical))
    XCTAssertTrue(reflow.isDelivered(by: target.pixels))
    XCTAssertTrue(reflow.isDelivered(by: target.logical))
    XCTAssertFalse(reflow.isDelivered(by: source.pixels))
    XCTAssertNil(DesktopReflow(from: source, to: source, in: target.logical))
    let retina = DesktopMode(logical: source.logical, retina: true)
    XCTAssertNil(DesktopReflow(from: source, to: retina, in: source.logical))
  }

  func testTouchesReachOnlyControlsThatStayInPlace() throws {
    let source = DesktopMode(logical: CGSize(width: 600, height: 800))
    let target = DesktopMode(logical: CGSize(width: 800, height: 600))
    let reflow = try XCTUnwrap(DesktopReflow(from: source, to: target, in: target.logical))
    var layout = Viewport()
    layout.resize(view: target.logical, remote: source.pixels, displayScale: .reflowing(reflow))
    XCTAssertTrue(layout.acceptsTouch(at: CGPoint(x: 300, y: 200)))
    XCTAssertFalse(layout.acceptsTouch(at: CGPoint(x: 700, y: 200)), "Beyond the last desktop")
    XCTAssertFalse(layout.acceptsTouch(at: CGPoint(x: 300, y: 12)), "Moved status items")
    XCTAssertFalse(layout.acceptsTouch(at: CGPoint(x: 300, y: 580)), "Moved Dock")
    let waiting = layout
    layout.magnify(by: 2, at: CGPoint(x: 300, y: 200))
    layout.pan(by: CGPoint(x: 40, y: 40))
    XCTAssertEqual(layout, waiting)
  }

  func testPictureFadesFromItsFirstDraw() throws {
    var dissolve = ReflowDissolve(from: try TestDesktop(CGSize(width: 1000, height: 700)).picture())
    XCTAssertEqual(dissolve.opacity(at: 40), 1)
    var last: Float = 1
    for step in 1...12 {
      let opacity = dissolve.opacity(at: 40 + ReflowDissolve.duration * Double(step) / 12)
      XCTAssertLessThan(opacity, last)
      last = opacity
    }
    XCTAssertEqual(last, 0)
  }

  func testMetalArrangesTheLastDesktopForTheNextLayout() async throws {
    let wide = CGSize(width: 1000, height: 700)
    let tall = CGSize(width: 700, height: 1000)
    let short = CGSize(width: 1000, height: 420)
    for (from, to) in [(wide, tall), (tall, wide), (wide, short), (short, wide)] {
      let source = try TestDesktop(from)
      let image = try await source.drawn(for: to)
      let label = "\(from) → \(to)"
      let fit = min(1, to.width / from.width)
      func expect(
        _ x: CGFloat, _ y: CGFloat, _ color: TestDesktop.Color, _ part: String,
        line: UInt = #line
      ) {
        let value = image[Int(y) * Int(to.width) + Int(x)]
        for channel in 0..<3 {
          XCTAssertEqual(
            Double(value[channel]), Double(color.rgb[channel]), accuracy: 6, "\(part), \(label)",
            line: line)
        }
      }
      expect(58, 78, .control, "Window control")
      expect(300, 200, .window, "Window")
      expect(to.width - 60, 13, .status, "Status items at the right edge")
      let dock = to.height - TestDesktop.dockMiddle * fit
      expect(to.width / 2, dock, .dockMark, "Dock at the bottom")
      expect(to.width - 2, to.height * 0.6, .wallpaper, "Right edge")
      expect(2, to.height - 2, .wallpaper, "Bottom edge")
      if to.width > from.width { expect(from.width - 60, 13, .menuBar, "Previous status items") }
      if to.height > from.height {
        expect(from.width / 2, from.height - TestDesktop.dockMiddle, .wallpaper, "Previous Dock")
      }
    }
  }

  /// The Mac's picture appears in place. Nothing in common moves or dims.
  func testDissolveChangesOnlyWhatTheMacDrewDifferently() async throws {
    let from = CGSize(width: 700, height: 1000)
    let to = CGSize(width: 1000, height: 700)
    let source = try TestDesktop(from)
    let standIn = try await source.drawn(for: to)
    let target = try TestDesktop(to)
    for opacity: Float in [1, 0.5, 0] {
      let image = try await source.drawn(for: to, dissolvingInto: target.texture, opacity: opacity)
      for (x, y) in [(58, 78), (300, 200), (940, 13), (500, 669), (998, 400), (350, 600)] {
        let index = y * Int(to.width) + x
        for channel in 0..<3 {
          let end = Float(target.pixels[index * 4 + channel])
          let expected = Float(standIn[index][channel]) * opacity + end * (1 - opacity)
          XCTAssertEqual(Float(image[index][channel]), expected, accuracy: 2, "\(x), \(y)")
        }
      }
    }
  }

  @MainActor
  func testSessionShowsTheNextLayoutUntilTheMacDeliversOrRejectsIt() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let wide = CGSize(width: 320, height: 200)
    let tall = CGSize(width: 200, height: 320)
    let canvas = try TestCanvas(scene: try await foregroundTestScene(), size: wide)
    defer { canvas.close() }
    let renderer = canvas.renderer
    let preferences = SessionPreferences(defaults: defaults)
    preferences.zoom = 1
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    host.renderer = renderer
    host.onNotice = { _ in }
    display.host = host
    func turn(to size: CGSize) throws {
      canvas.surface.frame.size = size
      display.layout(try XCTUnwrap(DesktopPane(size: size, nativeScale: 1)))
      canvas.surface.layoutIfNeeded()
    }
    func announce(_ size: CGSize) {
      display.receivedGeometry(
        width: UInt16(size.width), height: UInt16(size.height), canResize: true, requested: nil)
    }
    func deliver(_ size: CGSize) async throws {
      try await renderer.upload(TestCanvas.frame(size)) { display.acceptsPicture(size) }
      display.confirmResize(at: size, picture: renderer.viewport.remoteSize)
    }
    announce(wide)
    try turn(to: wide)
    try await deliver(wide)
    try await canvas.wait { renderer.presentedViewport?.drawsFullSource == true }

    let first = canvas.surface.metalLayer
    try turn(to: tall)
    let reflow = try XCTUnwrap(renderer.viewport.reflow)
    XCTAssertEqual(reflow.source, wide)
    XCTAssertEqual(reflow.target, tall)
    XCTAssertFalse(canvas.surface.metalLayer === first)
    XCTAssertTrue(canvas.surface.isReflowing)
    let second = canvas.surface.metalLayer
    announce(tall)
    try await deliver(tall)
    XCTAssertNil(renderer.viewport.reflow)
    try await canvas.wait {
      renderer.presentedViewport?.remoteSize == tall && !canvas.surface.isReflowing
    }
    XCTAssertTrue(canvas.surface.metalLayer === second, "The Mac's picture needs no new layer")

    try turn(to: wide)
    XCTAssertNotNil(renderer.viewport.reflow)
    display.rejected()
    XCTAssertNil(renderer.viewport.reflow)
    XCTAssertEqual(renderer.viewport.displayScale, .retaining)
    XCTAssertTrue(
      CGRect(origin: .zero, size: wide).contains(renderer.viewport.desktopRect),
      "A refused layout leaves the whole desktop accessible")
  }

  /// High Performance video can continue in the old mode before the new one.
  @MainActor
  func testVideoReplacesTheStandInOnTheSameLayer() async throws {
    let source = DesktopMode(logical: CGSize(width: 320, height: 200), retina: true)
    let target = DesktopMode(logical: CGSize(width: 200, height: 320), retina: true)
    let canvas = try TestCanvas(scene: try await foregroundTestScene(), size: source.logical)
    defer { canvas.close() }
    let renderer = canvas.renderer
    let surface = canvas.surface
    renderer.viewport.resize(view: source.logical, remote: source.pixels, displayScale: .resizing)
    func play(_ mode: DesktopMode) async throws {
      let picture = try TestCanvas.video(mode.pixels)
      let shown = try await renderer.displayVideo(picture, desktopSize: mode.pixels)
      XCTAssertEqual(shown, mode.pixels)
    }
    try await play(source)
    try await canvas.wait { renderer.presentedViewport?.drawsFullSource == true }
    let last = renderer.presentedViewport

    let reflow = try XCTUnwrap(DesktopReflow(from: source, to: target, in: target.logical))
    surface.frame.size = target.logical
    renderer.viewport.resize(
      view: target.logical, remote: source.pixels, displayScale: .reflowing(reflow))
    surface.layoutIfNeeded()
    let layer = surface.metalLayer
    for _ in 0..<3 { try await play(source) }
    try await canvas.wait { !surface.isReflowing }
    XCTAssertEqual(renderer.viewport.reflow, reflow, "Old video ended the stand-in")
    XCTAssertEqual(renderer.presentedViewport, last, "A stand-in is not a picture from the Mac")

    let pixels = surface.pixelSize
    try await play(target)
    try await canvas.wait { renderer.presentedViewport?.remoteSize == target.pixels }
    XCTAssertTrue(surface.metalLayer === layer)
    XCTAssertEqual(surface.pixelSize, pixels)
    XCTAssertTrue(renderer.viewport.drawsFullSource)
    try await play(target)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertFalse(surface.isReflowing)
  }

  @MainActor
  func testInterruptedReflowsReturnToTheOriginalLayoutWithFewLayers() async throws {
    let wide = CGSize(width: 320, height: 200)
    let canvas = try TestCanvas(scene: try await foregroundTestScene(), size: wide)
    defer { canvas.close() }
    let renderer = canvas.renderer
    let surface = canvas.surface
    renderer.viewport.resize(view: wide, remote: wide, displayScale: .resizing)
    let original = renderer.viewport
    try await renderer.upload(TestCanvas.frame(wide))
    try await canvas.wait { renderer.presentedViewport == original }
    let source = DesktopMode(logical: wide)
    for height in [120.0, 160, 90, 140, 110] {
      let size = CGSize(width: wide.width, height: height)
      let reflow = try XCTUnwrap(
        DesktopReflow(from: source, to: DesktopMode(logical: size), in: size))
      surface.frame.size = size
      renderer.viewport.resize(view: size, remote: wide, displayScale: .reflowing(reflow))
      surface.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(height == 160 ? 120 : 4))
      XCTAssertLessThanOrEqual(surface.subviews.flatMap(\.subviews).count, 3)
    }
    surface.frame.size = wide
    renderer.viewport.resize(view: wide, remote: wide, displayScale: .resizing)
    surface.layoutIfNeeded()
    try await canvas.wait { !surface.isReflowing && renderer.inputViewport == original }
    XCTAssertEqual(surface.subviews.flatMap(\.subviews).count, 1)
    XCTAssertEqual(surface.backgroundColor, .black)

    let next = DesktopMode(logical: CGSize(width: 320, height: 100))
    let reflow = try XCTUnwrap(DesktopReflow(from: source, to: next, in: next.logical))
    renderer.viewport.resize(view: next.logical, remote: wide, displayScale: .reflowing(reflow))
    renderer.clear()
    XCTAssertNil(renderer.viewport.reflow)
    XCTAssertFalse(surface.isReflowing)
    XCTAssertFalse(renderer.canReflow)
  }
}

@MainActor
private final class TestCanvas {
  let surface: DesktopSurface
  let renderer: DesktopRenderer
  private let window: UIWindow
  private let previous: UIWindow?

  init(scene: UIWindowScene, size: CGSize) throws {
    previous = scene.keyWindow
    window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    surface = DesktopSurface(frame: CGRect(origin: .zero, size: size))
    controller.view.addSubview(surface)
    window.makeKeyAndVisible()
    renderer = try DesktopRenderer(view: surface)
    renderer.setActive(true)
  }

  func close() {
    window.isHidden = true
    previous?.makeKeyAndVisible()
  }

  func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
    let expectation = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in MainActor.assumeIsolated { condition() } }, object: nil)
    let result = await XCTWaiter.fulfillment(of: [expectation], timeout: 5)
    XCTAssertEqual(result, .completed)
    if result != .completed { throw CancellationError() }
  }

  static func video(_ size: CGSize) throws -> DecodedDesktop {
    let attributes: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
    ]
    var buffer: CVPixelBuffer?
    let result = CVPixelBufferCreate(
      nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
      attributes as CFDictionary, &buffer)
    XCTAssertEqual(result, kCVReturnSuccess)
    return DecodedDesktop(buffer: try XCTUnwrap(buffer))
  }

  static func frame(_ size: CGSize) -> Frame {
    let width = UInt16(size.width)
    let height = UInt16(size.height)
    let patch = Patch(
      x: 0, y: 0, width: width, height: height,
      pixels: Data(repeating: 128, count: Int(width) * Int(height) * 4))
    return Frame(width: width, height: height, patches: [patch], canResize: true)
  }
}

/// A desktop drawn by the placement rules of macOS, one pixel per Mac point.
private struct TestDesktop {
  enum Color {
    case wallpaper, menuBar, status, window, control, dock, dockMark
    var rgb: [UInt8] {
      switch self {
      case .wallpaper: [40, 90, 140]
      case .menuBar: [20, 20, 24]
      case .status: [230, 230, 230]
      case .window: [246, 246, 246]
      case .control: [250, 80, 70]
      case .dock: [170, 180, 190]
      case .dockMark: [250, 160, 20]
      }
    }
  }
  static let dockMiddle: CGFloat = 31

  let size: CGSize
  let texture: any MTLTexture
  let pixels: [UInt8]

  init(_ size: CGSize) throws {
    self.size = size
    let width = Int(size.width)
    let height = Int(size.height)
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    func fill(_ x: Range<Int>, _ y: Range<Int>, _ color: Color) {
      for row in y.clamped(to: 0..<height) {
        for column in x.clamped(to: 0..<width) {
          for channel in 0..<3 {
            pixels[(row * width + column) * 4 + channel] = color.rgb[channel]
          }
        }
      }
    }
    fill(0..<width, 0..<height, .wallpaper)
    fill(0..<width, 0..<28, .menuBar)
    for x in stride(from: 16, to: 180, by: 12) { fill(x..<(x + 6), 8..<20, .status) }
    for x in stride(from: width - 160, to: width - 20, by: 20) {
      fill(x..<(x + 12), 8..<20, .status)
    }
    fill((width - 66)..<(width - 54), 8..<20, .status)
    fill(40..<460, 60..<(min(height - 130, 500)), .window)
    fill(52..<64, 72..<84, .control)
    fill((width / 2 - 200)..<(width / 2 + 200), (height - 56)..<(height - 6), .dock)
    fill((width / 2 - 20)..<(width / 2 + 20), (height - 50)..<(height - 12), .dockMark)
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    texture = try Self.texture(size, device: device, usage: .shaderRead)
    texture.replace(
      region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: pixels,
      bytesPerRow: width * 4)
    self.pixels = pixels
  }

  private static func texture(_ size: CGSize, device: any MTLDevice, usage: MTLTextureUsage)
    throws -> any MTLTexture
  {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false)
    descriptor.usage = usage
    descriptor.storageMode = .shared
    return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
  }

  func picture(for target: CGSize = CGSize(width: 4, height: 4)) throws -> ReflowPicture {
    let reflow = try XCTUnwrap(
      DesktopReflow(
        from: DesktopMode(logical: size), to: DesktopMode(logical: target), in: target))
    return try XCTUnwrap(ReflowPicture(texture: texture, reflow: reflow))
  }

  /// Runs the production search and draw, then reads the colors back by point.
  func drawn(
    for target: CGSize, dissolvingInto next: (any MTLTexture)? = nil, opacity: Float = 1
  ) async throws -> [[UInt8]] {
    let device = texture.device
    let library = try XCTUnwrap(device.makeDefaultLibrary())
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let pipelines = try DesktopDraw.Pipelines(
      device: device, library: library, pixelFormat: .rgba8Unorm)
    let picture = try picture(for: target)
    let result = try Self.texture(target, device: device, usage: .renderTarget)
    let command = try XCTUnwrap(queue.makeCommandBuffer())
    pipelines.seams.encode(picture, into: command)
    let content =
      next.map { DesktopDraw.Content.dissolve($0, from: picture, opacity: opacity) }
      ?? .reflow(picture)
    XCTAssertTrue(
      DesktopDraw(queue: queue, pipelines: pipelines, content: content)
        .encode(into: command, target: result))
    command.commit()
    await command.completed()
    XCTAssertEqual(command.status, .completed)
    let backdrop = picture.foundSeams.backdrop
    for (channel, value) in Color.wallpaper.rgb.enumerated() {
      XCTAssertEqual(backdrop[channel] * 255, Float(value), accuracy: 2)
    }
    var bytes = [UInt8](repeating: 0, count: result.width * result.height * 4)
    result.getBytes(
      &bytes, bytesPerRow: result.width * 4,
      from: MTLRegionMake2D(0, 0, result.width, result.height), mipmapLevel: 0)
    return stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<($0 + 3)]) }
  }
}

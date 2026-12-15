import CoreText
import MetalKit
import XCTest

@testable import Weitweg

final class RenderingTests: XCTestCase {
  @MainActor
  func testRetainedPictureRedrawsAfterRotationWithoutNewNetworkPixels() async throws {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let portrait = CGSize(width: 120, height: 180)
    let landscape = CGSize(width: 180, height: 120)
    let surface = DesktopSurface(frame: CGRect(origin: .zero, size: portrait))
    controller.view.addSubview(surface)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      previous?.makeKeyAndVisible()
    }
    let renderer = try DesktopRenderer(view: surface)
    let layer = surface.metalLayer
    let pixels = CGSize(width: 24, height: 36)
    let first = expectation(description: "Original picture presented")
    let rotated = expectation(description: "Same picture presented in landscape")
    renderer.layoutPresented = { layout, _ in
      XCTAssertEqual(layout.remoteSize, pixels)
      let rect = layout.desktopRect
      XCTAssertEqual(rect.width / rect.height, pixels.width / pixels.height, accuracy: 0.0001)
      XCTAssertTrue(rect.contains(CGRect(origin: .zero, size: layout.viewSize)))
      if layout.viewSize == portrait { first.fulfill() }
      if layout.viewSize == landscape { rotated.fulfill() }
    }
    XCTAssertEqual(layer.contentsGravity, .resizeAspectFill)
    let fill = DesktopScale.resizing
    renderer.viewport.resize(view: portrait, remote: pixels, displayScale: fill)
    renderer.setActive(true)
    let patch = Patch(
      x: 0, y: 0, width: 24, height: 36, pixels: Data(repeating: 128, count: 24 * 36 * 4))
    try await renderer.upload(Frame(width: 24, height: 36, patches: [patch], canResize: true))
    await fulfillment(of: [first], timeout: 5)
    surface.frame.size = landscape
    surface.layoutIfNeeded()
    renderer.viewport.resize(view: landscape, remote: pixels, displayScale: fill)
    XCTAssertEqual(renderer.inputViewport.viewSize, landscape)
    await fulfillment(of: [rotated], timeout: 5)
    XCTAssertEqual(
      layer.drawableSize.width / layer.drawableSize.height, pixels.width / pixels.height,
      accuracy: 0.001)
    XCTAssertTrue(surface.metalLayer === layer)
  }

  @MainActor
  func testMetalUploadsDirtyRectanglesAndResizes() async throws {
    let view = DesktopSurface(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    let renderer = try DesktopRenderer(view: view)
    for width: UInt16 in [63, 127, 32] {
      let patch = Patch(
        x: 1, y: 1, width: width - 2, height: 3,
        pixels: Data(repeating: 127, count: Int(width - 2) * 3 * 4))
      try await renderer.upload(Frame(width: width, height: 5, patches: [patch], canResize: true))
      XCTAssertEqual(renderer.viewport.remoteSize, CGSize(width: Int(width), height: 5))
      try await renderer.upload(Frame(width: 400, height: 300, patches: [], canResize: true))
      XCTAssertEqual(renderer.viewport.remoteSize, CGSize(width: Int(width), height: 5))
      let mapped = renderer.viewport.remotePoint(CGPoint(x: 0.5, y: 0.5))
      XCTAssertEqual(mapped.x, CGFloat(width) / 2, accuracy: 0.001)
      XCTAssertEqual(mapped.y, 2.5, accuracy: 0.001)
    }
    let replacement = DesktopSurface()
    let previous = renderer.viewport
    let visibleLayer = view.metalLayer
    renderer.attach(to: replacement)
    XCTAssertTrue(replacement.metalLayer === visibleLayer)
    XCTAssertTrue(replacement.metalLayer.device === renderer.device)
    XCTAssertTrue(renderer.hasContent)
    XCTAssertEqual(renderer.viewport, previous)
    renderer.clear()
    XCTAssertFalse(replacement.metalLayer === visibleLayer)
    XCTAssertFalse(renderer.hasContent)
  }

  func testMetalMagnifiesASinglePixelStrokeWithoutBlurringItsEdges() async throws {
    for scale in [1, 3, 5] {
      let result = try await magnify([0, 255, 0], width: 3, height: 1, scale: scale).pixels
      for row in 0..<scale {
        for x in 0..<(3 * scale) {
          XCTAssertEqual(Int(result[row * 3 * scale + x]), x / scale == 1 ? 255 : 0, accuracy: 1)
        }
      }
    }
  }

  func testFourTimesZoomReconstructsAntialiasedTextAtTheSameSize() async throws {
    let scale = 4
    let width = 120
    let height = 28
    let outputWidth = width * scale
    let outputHeight = height * scale
    var reference = [UInt8](repeating: 0, count: outputWidth * outputHeight)
    try reference.withUnsafeMutableBytes { bytes in
      let context = try XCTUnwrap(
        CGContext(
          data: bytes.baseAddress, width: outputWidth, height: outputHeight, bitsPerComponent: 8,
          bytesPerRow: outputWidth, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.none.rawValue))
      context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
      context.textPosition = CGPoint(x: 2, y: 6)
      context.setFillColor(gray: 1, alpha: 1)
      let label = NSAttributedString(
        string: "Safari 16:52 Menu",
        attributes: [
          NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
            "Helvetica" as CFString, 14, nil),
          NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
      CTLineDraw(CTLineCreateWithAttributedString(label), context)
    }
    var source = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
      for x in 0..<width {
        var sum = 0
        for dy in 0..<scale {
          let offset = (y * scale + dy) * outputWidth + x * scale
          for dx in 0..<scale { sum += Int(reference[offset + dx]) }
        }
        source[y * width + x] = UInt8((sum + 8) / 16)
      }
    }
    let actual = try await magnify(source, width: width, height: height, scale: scale).pixels
    var originalError = 0
    var reconstructedError = 0
    for y in 0..<outputHeight {
      for x in 0..<outputWidth {
        let pixel = y * outputWidth + x
        let expected = Int(reference[pixel])
        let original = Int(source[y / scale * width + x / scale]) - expected
        let reconstructed = Int(actual[pixel]) - expected
        originalError += original * original
        reconstructedError += reconstructed * reconstructed
      }
    }
    XCTAssertGreaterThan(originalError, 0)
    print(
      "Text reconstruction squared error: \(reconstructedError), texel replication: \(originalError)"
    )
    XCTAssertLessThan(Double(reconstructedError), 0.85 * Double(originalError))
  }

  #if !targetEnvironment(simulator)
    func testHighZoomDrawAtLaptopPanelResolution() async throws {
      let width = 502
      let height = 342
      // Repeat antialiased diagonal stripes to exercise edge reconstruction across the panel.
      let levels: [UInt8] = [24, 24, 72, 190, 220, 220, 190, 72]
      let source = (0..<(width * height)).map { levels[($0 % width + $0 / width) % levels.count] }
      var times: [Double] = []
      for _ in 0..<9 {
        let frame = try await magnify(source, width: width, height: height, scale: 4)
        XCTAssertEqual(frame.pixels.count, 2008 * 1368)
        times.append(frame.gpuMilliseconds)
      }
      times.sort()
      XCTAssertGreaterThan(times[0], 0)
      print("DUO_HIGH_ZOOM_GPU samples=9 medianMs=\(times[4]) maxMs=\(times[8])")
    }
  #endif

  /// GPU time covers the desktop draw. CPU setup and pixel readback are outside that interval.
  private func magnify(_ samples: [UInt8], width: Int, height: Int, scale: Int) async throws
    -> (pixels: [UInt8], gpuMilliseconds: Double)
  {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let library = try XCTUnwrap(device.makeDefaultLibrary())
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "desktopVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "desktopFragment")
    descriptor.colorAttachments[0].pixelFormat = .rgba8Unorm
    let pipeline = try await device.makeRenderPipelineState(descriptor: descriptor)
    func texture(_ scale: Int, usage: MTLTextureUsage) throws -> any MTLTexture {
      let d = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .rgba8Unorm, width: width * scale, height: height * scale, mipmapped: false)
      d.usage = usage
      d.storageMode = .shared
      return try XCTUnwrap(device.makeTexture(descriptor: d))
    }
    let source = try texture(1, usage: .shaderRead)
    let rgba: [UInt8] = samples.flatMap { [$0, $0, $0, 255] }
    try rgba.withUnsafeBytes { data in
      let bytes = try XCTUnwrap(data.baseAddress)
      source.replace(
        region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
        withBytes: bytes, bytesPerRow: width * 4)
    }
    let result = try texture(scale, usage: .renderTarget)
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = result
    pass.colorAttachments[0].storeAction = .store
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let buffer = try XCTUnwrap(queue.makeCommandBuffer())
    let encoder = try XCTUnwrap(buffer.makeRenderCommandEncoder(descriptor: pass))
    encoder.setRenderPipelineState(pipeline)
    var rect = SIMD4<Float>(0, 0, 1, 1)
    encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
    encoder.setFragmentTexture(source, index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    encoder.endEncoding()
    buffer.commit()
    await buffer.completed()
    XCTAssertEqual(buffer.status, .completed)
    var pixels = [UInt8](repeating: 0, count: result.width * result.height * 4)
    result.getBytes(
      &pixels, bytesPerRow: result.width * 4,
      from: MTLRegionMake2D(0, 0, result.width, result.height), mipmapLevel: 0)
    let red = stride(from: 0, to: pixels.count, by: 4).map { pixels[$0] }
    return (red, (buffer.gpuEndTime - buffer.gpuStartTime) * 1000)
  }

  @MainActor
  func testVideoApertureRemovesEncoderPaddingWithoutCroppingTheDesktop() {
    let desktop = CGSize(width: 960, height: 674)
    XCTAssertEqual(
      DesktopRenderer.videoContentRect(
        aperture: CGRect(x: 0, y: 0, width: 960, height: 688), desktopSize: desktop),
      CGRect(x: 0, y: 7, width: 960, height: 674))
    let retina = CGSize(width: 1904, height: 1340)
    XCTAssertEqual(
      DesktopRenderer.videoContentRect(
        aperture: CGRect(x: 0, y: 0, width: 1920, height: 1344), desktopSize: retina),
      CGRect(x: 8, y: 2, width: 1904, height: 1340))
    let clean = CGRect(x: 8, y: 4, width: 480, height: 337)
    XCTAssertEqual(DesktopRenderer.videoContentRect(aperture: clean, desktopSize: desktop), clean)
  }

  @MainActor
  func testPicturesUseTheMatchingDesktopWhileTheControlLayoutIsInFlight() {
    let old = CGSize(width: 1920, height: 1080)
    let requested = CGSize(width: 1252, height: 882)
    for coded in [CGSize(width: 1264, height: 896), CGSize(width: 640, height: 448)] {
      XCTAssertEqual(
        DesktopRenderer.pictureExtent(
          aperture: CGRect(origin: .zero, size: coded),
          announced: old, pending: requested), requested)
    }
    XCTAssertEqual(
      DesktopRenderer.pictureExtent(
        aperture: CGRect(origin: .zero, size: old),
        announced: old, pending: requested), old)
    XCTAssertEqual(
      DesktopRenderer.pictureExtent(
        aperture: CGRect(x: 0, y: 0, width: 320, height: 180),
        announced: old, pending: CGSize(width: 1280, height: 720)), old)
  }

  @MainActor
  func testLateLandscapePicturesCannotOpenThePortraitDesktop() {
    let landscape = CGSize(width: 1428, height: 1004)
    let portrait = CGSize(width: 1004, height: 1428)
    for stale in [CGSize(width: 1440, height: 1008), CGSize(width: 720, height: 512)] {
      let aperture = CGRect(origin: .zero, size: stale)
      for pending in [portrait, CGSize(width: 502, height: 432), nil] {
        XCTAssertNil(
          DesktopRenderer.pictureExtent(
            aperture: aperture, announced: portrait, pending: pending, previous: landscape))
      }
    }
    XCTAssertEqual(
      DesktopRenderer.pictureExtent(
        aperture: CGRect(x: 0, y: 0, width: 512, height: 720), announced: portrait,
        pending: nil, previous: landscape), portrait)
    // An encoder can legitimately halve the resolution across a 1× to 2× switch.
    let retina = CGSize(width: portrait.width * 2, height: portrait.height * 2)
    XCTAssertEqual(
      DesktopRenderer.pictureExtent(
        aperture: CGRect(origin: .zero, size: portrait), announced: retina,
        pending: retina, previous: portrait), retina)
  }

  @MainActor
  func testNativeMovieReplacesWaitingPicturesOnResize() async throws {
    let renderer = try DesktopRenderer(view: DesktopSurface())
    let attributes: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
    ]
    for width in [64, 64, 64, 128, 64] {
      var buffer: CVPixelBuffer?
      let result = CVPixelBufferCreate(
        nil, width, 32, kCVPixelFormatType_32BGRA,
        attributes as CFDictionary, &buffer)
      XCTAssertEqual(result, kCVReturnSuccess)
      let desktopSize = CGSize(width: width + 8, height: 40)
      let videoPixels = try await renderer.displayVideo(
        DecodedDesktop(buffer: try XCTUnwrap(buffer)), desktopSize: desktopSize)
      let content = DesktopRenderer.videoContentRect(
        aperture: CGRect(x: 0, y: 0, width: width, height: 32), desktopSize: desktopSize)
      XCTAssertEqual(videoPixels, content.size)
      XCTAssertNotEqual(videoPixels, desktopSize)
      XCTAssertTrue(renderer.hasContent)
      XCTAssertEqual(renderer.viewport.remoteSize, desktopSize)
    }
    renderer.awaitNewModePicture()
    XCTAssertTrue(renderer.awaitingNewModePicture)
    XCTAssertFalse(renderer.hasContent)
    renderer.clear()
    XCTAssertFalse(renderer.hasContent)
    XCTAssertFalse(renderer.awaitingNewModePicture)
  }

  @MainActor
  func testFrameRateCountsNewPresentedFramesAndExpiresWhenIdle() {
    let rate = FrameRate()
    rate.presented(picture: 1, at: 5)
    XCTAssertEqual(rate.count(at: 5), 0)
    rate.enabled = true
    rate.presented(picture: 1, at: 5)
    rate.presented(picture: 1, at: 5.1)
    rate.presented(picture: 2, at: 5.4)
    XCTAssertEqual(rate.count(at: 5.5), 2)
    XCTAssertEqual(rate.count(at: 6), 1)
    XCTAssertEqual(rate.count(at: 6.5), 0)
    rate.enabled = false
    rate.enabled = true
    XCTAssertEqual(rate.count(at: 5.5), 0)
  }

  func testFilmCadenceSurvivesUnevenCaptureAndReleasesAfterAStillFrame() throws {
    var cadence = VideoDisplayCadence()
    for frame in 0..<48 {
      let macRefresh = (Double(frame) * 60 / 24).rounded()
      cadence.observe(at: macRefresh / 60)
    }
    XCTAssertEqual(try XCTUnwrap(cadence.period), 1.0 / 24, accuracy: 0.00001)
    let refresh = 1.0 / 120
    let selected = (0..<120).filter {
      cadence.shouldPresent(at: 2 + Double($0) * refresh, refreshInterval: refresh)
    }
    XCTAssertEqual(selected.count, 24)
    XCTAssertTrue(zip(selected, selected.dropFirst()).allSatisfy { $1 - $0 == 5 })
    cadence.observe(at: 4)
    XCTAssertNil(cadence.period)
    XCTAssertTrue(cadence.shouldPresent(at: 4, refreshInterval: refresh))
    for frame in 1...40 { cadence.observe(at: 4 + Double(frame) / 60) }
    XCTAssertNil(cadence.period)
  }

  func testFirstMoviePictureIsImmediateAndBacklogRecoversOneRefresh() {
    var cadence = VideoDisplayCadence()
    let refresh = 1.0 / 120
    cadence.useSourcePeriod(4 * refresh)
    XCTAssertTrue(cadence.shouldPresent(at: 0, refreshInterval: refresh))
    XCTAssertFalse(cadence.shouldPresent(at: refresh, refreshInterval: refresh))
    XCTAssertFalse(cadence.shouldPresent(at: 3 * refresh, refreshInterval: refresh))
    XCTAssertTrue(
      cadence.shouldPresent(
        at: 3 * refresh, refreshInterval: refresh,
        oldestWait: 5 * refresh, bufferedPictures: 2))
    XCTAssertTrue(cadence.shouldPresent(at: 7 * refresh, refreshInterval: refresh))
  }

  func testPALFilmCadenceFollowsTwentyFivePicturesAndReleasesOnFastMotion() throws {
    var cadence = VideoDisplayCadence()
    for frame in 0...80 {
      let captured = (Double(frame) * 60 / 25).rounded() / 60
      cadence.observe(at: captured)
    }
    XCTAssertEqual(try XCTUnwrap(cadence.period), 1.0 / 25, accuracy: 0.00001)
    for frame in 1...4 { cadence.observe(at: 3.2 + Double(frame) / 60) }
    XCTAssertNil(cadence.period)
    XCTAssertTrue(cadence.shouldPresent(at: 3.28, refreshInterval: 1.0 / 120))
  }

  @MainActor
  func testRenderTimeCountsTheFirstPresentationOfEachReceivedFrame() throws {
    let rate = FrameRate()
    rate.enabled = true
    rate.presented(picture: 1, at: 0, received: 5)
    rate.presented(picture: 1, at: 5.01, received: 5)
    rate.presented(picture: 1, at: 5.04, received: 5)
    rate.presented(picture: 3, at: 5.08, received: 5.05)
    XCTAssertEqual(try XCTUnwrap(rate.medianRenderMilliseconds(at: 5.1)), 20, accuracy: 0.001)
    XCTAssertEqual(rate.count(at: 5.1), 2)
    XCTAssertNil(rate.medianRenderMilliseconds(at: 6.1))
    rate.enabled = false
    XCTAssertNil(rate.medianRenderMilliseconds(at: 5.1))
  }

  @MainActor
  func testMetalRejectsMalformedPixelStorage() async throws {
    let renderer = try DesktopRenderer(view: DesktopSurface())
    for patch in [
      Patch(x: 0, y: 0, width: 4, height: 4, pixels: Data([1, 2])),
      Patch(x: 0, y: 0, width: 0, height: 1, pixels: Data()),
      Patch(x: 4, y: 0, width: 1, height: 1, pixels: Data(repeating: 0, count: 4)),
    ] {
      do {
        try await renderer.upload(Frame(width: 4, height: 4, patches: [patch], canResize: false))
        XCTFail("Malformed patch was accepted")
      } catch RenderError.invalidFrame {}
    }
  }
}

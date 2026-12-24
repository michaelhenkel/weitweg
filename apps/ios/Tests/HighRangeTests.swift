import CoreImage
import MetalKit
import XCTest

@testable import Weitweg

final class HighRangeTests: XCTestCase {
  /// A gray 10-bit picture in the format that a Mac sends for an HDR display.
  private func picture(nits: Double, width: Int = 32, height: Int = 16) throws -> CVPixelBuffer {
    var created: CVPixelBuffer?
    let attributes: [CFString: Any] = [
      kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:],
    ]
    CVPixelBufferCreate(
      nil, width, height, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
      attributes as CFDictionary, &created)
    let buffer = try XCTUnwrap(created)
    for (key, value) in [
      (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65),
      (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
      (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
    ] {
      CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
    }
    // SMPTE ST 2084, from absolute brightness to a code.
    let power = pow(nits / 10_000, 2610.0 / 16384)
    let code = pow(
      (3424.0 / 4096 + 2413.0 / 128 * power) / (1 + 2392.0 / 128 * power), 2523.0 / 32)
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    for (plane, value) in [UInt16((code * 1023).rounded()), 512].enumerated() {
      let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
      let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * height
      base.assumingMemoryBound(to: UInt16.self)
        .update(repeating: value << 6, count: bytes / 2)
    }
    return buffer
  }

  @MainActor
  private func shown(_ buffer: CVPixelBuffer) async throws -> SIMD4<Float> {
    let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
    let queue = try XCTUnwrap(device.makeCommandQueue())
    let library = try XCTUnwrap(device.makeDefaultLibrary())
    let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
    let converter = try VideoTextureConverter(queue: queue, colorSpace: space, library: library)
    let image = DecodedDesktop(buffer: buffer)
    let (width, height) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
    var pictures = VideoPictureQueue()
    let target = try pictures.texture(
      width: width, height: height, format: image.textureFormat, device: device)
    XCTAssertEqual(target.pixelFormat, .rgba16Float)
    let command = try XCTUnwrap(queue.makeCommandBuffer())
    let content = CGRect(x: 0, y: 0, width: width, height: height)
    _ = try converter.encode(
      image, pixels: CIImage(cvPixelBuffer: buffer), content: content, desktopSize: content.size,
      received: 0, target: target, command: command)
    let staging = try XCTUnwrap(device.makeBuffer(length: 8 * width * height))
    let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
    blit.copy(
      from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
      sourceSize: MTLSize(width: width, height: height, depth: 1), to: staging,
      destinationOffset: 0, destinationBytesPerRow: 8 * width,
      destinationBytesPerImage: 8 * width * height)
    blit.endEncoding()
    let finished = await withCheckedContinuation { continuation in
      command.addCompletedHandler { continuation.resume(returning: $0.status == .completed) }
      command.commit()
    }
    XCTAssertTrue(finished)
    let pixels = staging.contents().assumingMemoryBound(to: SIMD4<Float16>.self)
    return SIMD4<Float>(pixels[width * height / 2 + width / 2])
  }

  @MainActor
  func testHDRKeepsTheMacsWhiteAndShowsBrighterColorsAboveIt() async throws {
    // The Mac's white, a dark gray, and a highlight ten times brighter than white.
    for (nits, expected) in [(100, 1), (21.4, 0.5), (1000, 2.7)] as [(Double, Float)] {
      let color = try await shown(picture(nits: nits))
      for channel in [color.x, color.y, color.z] {
        XCTAssertEqual(channel, expected, accuracy: 0.015 * max(1, expected), "\(nits) nits")
      }
    }
  }

  @MainActor
  func testTheLayerChangesItsRangeWithThePicture() async throws {
    let size = CGSize(width: 32, height: 16)
    let view = DesktopSurface(frame: CGRect(x: 0, y: 0, width: 320, height: 160))
    let renderer = try DesktopRenderer(view: view)
    XCTAssertEqual(view.metalLayer.pixelFormat, .bgra8Unorm)
    view.showsHighRange = true
    XCTAssertEqual(view.metalLayer.pixelFormat, .rgba16Float)
    XCTAssertTrue(view.metalLayer.wantsExtendedDynamicRangeContent)
    // Folding moves the renderer to another view.
    let unfolded = DesktopSurface(frame: view.frame)
    renderer.attach(to: unfolded)
    XCTAssertEqual(unfolded.metalLayer.pixelFormat, .rgba16Float)
    let patch = Patch(
      x: 0, y: 0, width: 32, height: 16, pixels: Data(repeating: 9, count: 32 * 16 * 4))
    try await renderer.upload(
      Frame(
        width: UInt16(size.width), height: UInt16(size.height), patches: [patch], canResize: true))
    XCTAssertEqual(unfolded.metalLayer.pixelFormat, .bgra8Unorm)
    XCTAssertFalse(unfolded.metalLayer.wantsExtendedDynamicRangeContent)
  }
}

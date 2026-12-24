import CoreImage
import MetalKit

// All conversion and display commands share one Metal queue. A texture can
// be reused once its previous draw has been submitted to that queue.
struct VideoPicture {
  let texture: any MTLTexture
  let received: TimeInterval
  let desktopSize: CGSize
  let playback: Playback?
  #if REMOTE_MEASUREMENT
    var sequence: UInt64 = 0
    var markerGrid: StagingBuffer?
  #endif
}

extension DecodedDesktop {
  /// The Mac tags HDR pictures with the PQ transfer function.
  var isHDR: Bool {
    let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil)
    return transfer as? String == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
  }

  /// HDR needs colors above one, which is white.
  var textureFormat: MTLPixelFormat { isHDR ? .rgba16Float : .bgra8Unorm }
}

@MainActor
final class VideoTextureConverter {
  private let queue: any MTLCommandQueue
  private let videoColorSpace: CGColorSpace
  private let highRangeColorSpace: CGColorSpace
  private let highRange: any MTLComputePipelineState
  /// PQ codes on their way to extended sRGB. Only one conversion is in flight.
  private var codes: (any MTLTexture)?
  private lazy var videoContext = CIContext(
    mtlCommandQueue: queue, options: [.cacheIntermediates: false])
  #if REMOTE_MEASUREMENT
    private let markerPipeline: (any MTLComputePipelineState)?
    private var nextVideoSequence: UInt64 = 0
  #endif
  init(queue: any MTLCommandQueue, colorSpace: CGColorSpace, library: any MTLLibrary) throws {
    self.queue = queue
    self.videoColorSpace = colorSpace
    guard let shader = library.makeFunction(name: "decodeHighRange"),
      let space = CGColorSpace(name: CGColorSpace.displayP3_PQ)
    else { throw RenderError.unavailable }
    highRange = try queue.device.makeComputePipelineState(function: shader)
    highRangeColorSpace = space
    #if REMOTE_MEASUREMENT
      if ClickLatency.enabled {
        guard let shader = library.makeFunction(name: "classifyClickTarget") else {
          throw RenderError.unavailable
        }
        markerPipeline = try queue.device.makeComputePipelineState(function: shader)
      } else {
        markerPipeline = nil
      }
    #endif
  }

  func encode(
    _ image: DecodedDesktop, pixels: CIImage, content: CGRect, desktopSize: CGSize,
    received: TimeInterval, target: any MTLTexture, command: any MTLCommandBuffer
  ) throws -> VideoPicture {
    let isHDR = target.pixelFormat == .rgba16Float
    if !isHDR { codes = nil }
    let converted = isHDR ? try codeTexture(for: target) : target
    let destination = CIRenderDestination(mtlTexture: converted, commandBuffer: command)
    // Both RFB rectangles and UIKit input address the top row as row zero.
    destination.isFlipped = true
    destination.colorSpace = isHDR ? highRangeColorSpace : videoColorSpace
    _ = try videoContext.startTask(toRender: pixels, from: content, to: destination, at: .zero)
    if isHDR { try decode(converted, into: target, command: command) }
    var picture = VideoPicture(
      texture: target, received: received, desktopSize: desktopSize, playback: image.playback)
    #if REMOTE_MEASUREMENT
      nextVideoSequence &+= 1
      picture.sequence = nextVideoSequence
      if let markerPipeline,
        let grid = queue.device.makeBuffer(length: 128 * 128, options: .storageModeShared),
        let encoder = command.makeComputeCommandEncoder()
      {
        var extent = SIMD2<UInt32>(UInt32(desktopSize.width), UInt32(desktopSize.height))
        encoder.setComputePipelineState(markerPipeline)
        encoder.setTexture(target, index: 0)
        encoder.setBuffer(grid, offset: 0, index: 0)
        encoder.setBytes(&extent, length: MemoryLayout.size(ofValue: extent), index: 1)
        encoder.dispatchThreads(
          MTLSize(width: 128, height: 128, depth: 1),
          threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        encoder.endEncoding()
        picture.markerGrid = StagingBuffer(metal: grid)
      }
    #endif
    return picture
  }

  private func codeTexture(for target: any MTLTexture) throws -> any MTLTexture {
    if let codes, codes.width == target.width, codes.height == target.height { return codes }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .rgba16Float, width: target.width, height: target.height, mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    descriptor.storageMode = .private
    guard let texture = queue.device.makeTexture(descriptor: descriptor) else {
      throw RenderError.unavailable
    }
    codes = texture
    return texture
  }

  private func decode(
    _ codes: any MTLTexture, into target: any MTLTexture, command: any MTLCommandBuffer
  ) throws {
    guard let encoder = command.makeComputeCommandEncoder() else { throw RenderError.unavailable }
    encoder.setComputePipelineState(highRange)
    encoder.setTexture(codes, index: 0)
    encoder.setTexture(target, index: 1)
    encoder.dispatchThreads(
      MTLSize(width: target.width, height: target.height, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    encoder.endEncoding()
  }
}

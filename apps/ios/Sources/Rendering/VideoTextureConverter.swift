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
@MainActor
final class VideoTextureConverter {
  private let queue: any MTLCommandQueue
  private let videoColorSpace: CGColorSpace
  private lazy var videoContext = CIContext(
    mtlCommandQueue: queue, options: [.cacheIntermediates: false])
  #if REMOTE_MEASUREMENT
    private let samplesTaps =
      ProcessInfo.processInfo.arguments.contains("--measure-taps")
      || ProcessInfo.processInfo.arguments.contains("--measure-first-presentation")
    private let markerPipeline: (any MTLComputePipelineState)?
    private var nextVideoSequence: UInt64 = 0
  #endif
  init(queue: any MTLCommandQueue, colorSpace: CGColorSpace, library: any MTLLibrary) throws {
    self.queue = queue
    self.videoColorSpace = colorSpace
    #if REMOTE_MEASUREMENT
      if samplesTaps {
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
    let destination = CIRenderDestination(mtlTexture: target, commandBuffer: command)
    // Both RFB rectangles and UIKit input address the top row as row zero.
    destination.isFlipped = true
    destination.colorSpace = videoColorSpace
    _ = try videoContext.startTask(toRender: pixels, from: content, to: destination, at: .zero)
    var picture = VideoPicture(
      texture: target, received: received, desktopSize: desktopSize, playback: image.playback)
    #if REMOTE_MEASUREMENT
      nextVideoSequence &+= 1
      picture.sequence = nextVideoSequence
      if samplesTaps, let markerPipeline,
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
}

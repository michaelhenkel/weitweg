import MetalKit

/// Buffer ownership moves from the staging worker to the GPU. The renderer
/// returns it to the worker only after the preceding blit completes.
struct StagingBuffer: @unchecked Sendable { let metal: any MTLBuffer }

struct UploadRegion {
  let rect: MTLRegion
  let offset: Int
  let rowBytes: Int
}

struct UploadBatch: @unchecked Sendable {
  let staging: StagingBuffer
  let regions: [UploadRegion]

  init(frame: Frame, device: any MTLDevice, reusing previous: StagingBuffer?) throws {
    var length = 0
    var regions: [UploadRegion] = []
    regions.reserveCapacity(frame.patches.count)
    for patch in frame.patches {
      let width = Int(patch.width)
      let height = Int(patch.height)
      guard width > 0, height > 0, patch.pixels.count == width * height * 4,
        Int(patch.x) + width <= Int(frame.width), Int(patch.y) + height <= Int(frame.height)
      else { throw RenderError.invalidFrame }
      let rowBytes = (width * 4 + 255) & ~255
      regions.append(
        UploadRegion(
          rect: MTLRegionMake2D(Int(patch.x), Int(patch.y), width, height),
          offset: length, rowBytes: rowBytes))
      length += rowBytes * height
    }
    if let previous, previous.metal.length >= length {
      staging = previous
    } else {
      guard
        let buffer = device.makeBuffer(
          length: length, options: [.storageModeShared, .cpuCacheModeWriteCombined])
      else { throw RenderError.allocation }
      staging = StagingBuffer(metal: buffer)
    }
    self.regions = regions
    for (patch, region) in zip(frame.patches, regions) {
      let destination = staging.metal.contents().advanced(by: region.offset)
      let stride = region.rect.size.width * 4
      patch.pixels.withUnsafeBytes { bytes in
        guard let source = bytes.baseAddress else { return }
        if stride == region.rowBytes {
          destination.copyMemory(from: source, byteCount: bytes.count)
        } else {
          for row in 0..<region.rect.size.height {
            destination.advanced(by: row * region.rowBytes).copyMemory(
              from: source.advanced(by: row * stride), byteCount: stride)
          }
        }
      }
    }
  }
}

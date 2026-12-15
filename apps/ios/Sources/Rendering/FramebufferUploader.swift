import MetalKit

/// MTLDevice supports buffer allocation on the staging worker.
private struct DeviceFactory: @unchecked Sendable { let device: any MTLDevice }

@MainActor
final class FramebufferUploader {
  private let device: any MTLDevice
  private let queue: any MTLCommandQueue
  private var reusableStaging: StagingBuffer?
  init(queue: any MTLCommandQueue) {
    self.queue = queue
    self.device = queue.device
  }
  func upload(
    _ frame: Frame, currentTexture: () -> (any MTLTexture)?,
    isCurrent: () -> Bool, committed: (any MTLTexture) -> Void
  ) async throws {
    let factory = DeviceFactory(device: device)
    let staging = reusableStaging
    reusableStaging = nil
    var returned = staging
    defer {
      // Every path after GPU submission awaits its completion before reaching here.
      if let returned, returned.metal.length > (reusableStaging?.metal.length ?? 0) {
        reusableStaging = returned
      }
    }
    let batch = try await Task.detached(priority: .userInitiated) {
      try UploadBatch(frame: frame, device: factory.device, reusing: staging)
    }.value
    returned = batch.staging
    try Task.checkCancellation()
    guard isCurrent() else { return }
    let texture = currentTexture()
    let target: any MTLTexture
    if let texture, texture.width == Int(frame.width), texture.height == Int(frame.height) {
      target = texture
    } else {
      guard frame.width > 0, frame.height > 0 else { throw RenderError.invalidFrame }
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm,
        width: Int(frame.width), height: Int(frame.height), mipmapped: false)
      descriptor.storageMode = .private
      descriptor.usage = [.shaderRead, .renderTarget]
      guard let created = device.makeTexture(descriptor: descriptor) else {
        throw RenderError.allocation
      }
      target = created
    }
    guard let command = queue.makeCommandBuffer() else { throw RenderError.allocation }
    if target !== texture,
      !batch.regions.contains(where: {
        $0.rect.size.width == target.width && $0.rect.size.height == target.height
      })
    {
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = target
      pass.colorAttachments[0].loadAction = .clear
      pass.colorAttachments[0].storeAction = .store
      pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
      guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
        throw RenderError.allocation
      }
      encoder.endEncoding()
    }
    guard let blit = command.makeBlitCommandEncoder() else { throw RenderError.allocation }
    for upload in batch.regions {
      blit.copy(
        from: batch.staging.metal, sourceOffset: upload.offset, sourceBytesPerRow: upload.rowBytes,
        sourceBytesPerImage: upload.rowBytes * upload.rect.size.height,
        sourceSize: upload.rect.size, to: target, destinationSlice: 0,
        destinationLevel: 0, destinationOrigin: upload.rect.origin)
    }
    blit.endEncoding()
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      command.addCompletedHandler { command in
        if command.status == .completed {
          continuation.resume()
        } else {
          continuation.resume(throwing: RenderError.commandFailed)
        }
      }
      command.commit()
      // The display link can submit the new texture on this queue as soon
      // as the upload is committed. Completion only gates staging reuse.
      committed(target)
    }
    try Task.checkCancellation()
  }
}

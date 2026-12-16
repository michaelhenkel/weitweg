import MetalKit

/// UIKit supplies the exact pixel dimensions of the current pane.
struct DesktopDraw {
  let queue: any MTLCommandQueue
  let pipeline: any MTLRenderPipelineState
  let texture: any MTLTexture
  let frame: DesktopTransition.Frame

  func encode(into encoder: any MTLRenderCommandEncoder) {
    var rect = frame.rect
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
    encoder.setFragmentTexture(texture, index: 0)
    if frame.needsTransitionPipeline {
      var previous = frame.outgoing?.rect ?? rect
      var weights = SIMD2(frame.backdrop, frame.outgoing?.opacity ?? 0)
      encoder.setFragmentTexture(frame.outgoing?.texture ?? texture, index: 1)
      encoder.setFragmentBytes(&previous, length: MemoryLayout.size(ofValue: previous), index: 0)
      encoder.setFragmentBytes(&weights, length: MemoryLayout.size(ofValue: weights), index: 1)
    }
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
  }

  func submit(
    drawable: any CAMetalDrawable, acquired: TimeInterval,
    presented: (@Sendable (TimeInterval, TimeInterval, TimeInterval) -> Void)?,
    completed: @escaping @Sendable (Bool) -> Void
  ) {
    guard let command = queue.makeCommandBuffer() else {
      completed(false)
      return
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
      completed(false)
      return
    }
    encode(into: encoder)
    encoder.endEncoding()
    #if !targetEnvironment(simulator)
      let encoded = CACurrentMediaTime()
      if let presented {
        drawable.addPresentedHandler { frame in
          presented(frame.presentedTime, acquired, encoded)
        }
      }
    #endif
    command.present(drawable)
    command.addCompletedHandler { result in completed(result.status == .completed) }
    command.commit()
  }
}

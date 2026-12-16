import MetalKit

/// UIKit supplies the exact pixel dimensions of the current pane.
struct DesktopDraw {
  struct Outgoing {
    let texture: any MTLTexture
    let fit: SIMD4<Float>
    let opacity: Float
  }

  let queue: any MTLCommandQueue
  let pipeline: any MTLRenderPipelineState
  let texture: any MTLTexture
  let frame: DesktopTransition.Frame
  let outgoing: Outgoing?

  func encode(into encoder: any MTLRenderCommandEncoder) {
    var rect = frame.rect
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
    encoder.setFragmentTexture(texture, index: 0)
    if let outgoing {
      var fit = outgoing.fit
      var opacity = outgoing.opacity
      encoder.setFragmentTexture(outgoing.texture, index: 1)
      encoder.setFragmentBytes(&fit, length: MemoryLayout.size(ofValue: fit), index: 0)
      encoder.setFragmentBytes(&opacity, length: MemoryLayout.size(ofValue: opacity), index: 1)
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

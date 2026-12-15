import MetalKit

/// UIKit supplies the exact pixel dimensions of the current pane.
struct DesktopDraw {
  let queue: any MTLCommandQueue
  let pipeline: any MTLRenderPipelineState
  let texture: any MTLTexture
  let geometry: SIMD4<Float>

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
    var rect = geometry
    encoder.setRenderPipelineState(pipeline)
    encoder.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
    encoder.setFragmentTexture(texture, index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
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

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
    var edges = SIMD4<Float>(0, 0, 1, 1)
    if frame.layout.reveal != nil {
      let visible = frame.layout.visibleDesktop
      let desktop = frame.layout.desktopRect
      edges = SIMD4(
        Float((visible.minX - desktop.minX) / desktop.width),
        Float((visible.minY - desktop.minY) / desktop.height),
        Float((visible.maxX - desktop.minX) / desktop.width),
        Float((visible.maxY - desktop.minY) / desktop.height))
    }
    encoder.setVertexBytes(&edges, length: MemoryLayout.size(ofValue: edges), index: 1)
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

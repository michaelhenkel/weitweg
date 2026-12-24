import MetalKit

/// UIKit supplies the exact pixel dimensions of the current pane.
struct DesktopDraw {
  enum Content {
    case desktop(any MTLTexture, rect: SIMD4<Float>)
    /// The last picture arranged for the layout the Mac is preparing.
    case reflow(ReflowPicture)
  }

  /// Pipelines for one format of the layer.
  struct Passes {
    let desktop: any MTLRenderPipelineState
    let reflow: any MTLRenderPipelineState

    init(device: any MTLDevice, library: any MTLLibrary, pixelFormat: MTLPixelFormat) throws {
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = library.makeFunction(name: "desktopVertex")
      descriptor.colorAttachments[0].pixelFormat = pixelFormat
      func pipeline(_ fragment: String) throws -> any MTLRenderPipelineState {
        descriptor.fragmentFunction = library.makeFunction(name: fragment)
        return try device.makeRenderPipelineState(descriptor: descriptor)
      }
      desktop = try pipeline("desktopFragment")
      reflow = try pipeline("desktopReflow")
    }
  }

  struct Pipelines {
    private let standard: Passes
    private let highRange: Passes
    let seams: SeamFinder
    let changes: ChangeFinder

    /// The layer can still supply a drawable from before its format changed.
    func passes(for format: MTLPixelFormat) -> Passes {
      format == .rgba16Float ? highRange : standard
    }

    init(
      device: any MTLDevice, library: any MTLLibrary, pixelFormat: MTLPixelFormat = .bgra8Unorm
    ) throws {
      standard = try Passes(device: device, library: library, pixelFormat: pixelFormat)
      highRange = try Passes(device: device, library: library, pixelFormat: .rgba16Float)
      seams = try SeamFinder(device: device, library: library)
      changes = try ChangeFinder(device: device, library: library)
    }
  }

  let queue: any MTLCommandQueue
  let pipelines: Pipelines
  let content: Content

  func encode(into command: any MTLCommandBuffer, target: any MTLTexture) -> Bool {
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = target
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
    let passes = pipelines.passes(for: target.pixelFormat)
    var rect = SIMD4<Float>(0, 0, 1, 1)
    switch content {
    case .desktop(let texture, let frame):
      rect = frame
      encoder.setRenderPipelineState(passes.desktop)
      encoder.setFragmentTexture(texture, index: 0)
    case .reflow(let picture):
      encoder.setRenderPipelineState(passes.reflow)
      picture.encode(into: encoder)
    }
    encoder.setVertexBytes(&rect, length: MemoryLayout.size(ofValue: rect), index: 0)
    encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    encoder.endEncoding()
    return true
  }

  func submit(
    drawable: any CAMetalDrawable, acquired: TimeInterval,
    presented: (@Sendable (TimeInterval, TimeInterval, TimeInterval) -> Void)?,
    completed: @escaping @Sendable (Bool) -> Void
  ) {
    guard let command = queue.makeCommandBuffer(),
      encode(into: command, target: drawable.texture)
    else {
      completed(false)
      return
    }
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

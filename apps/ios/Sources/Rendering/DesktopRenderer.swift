import CoreImage
import MetalKit

enum RenderError: Error, LocalizedError {
  case unavailable, allocation, invalidFrame, commandFailed
  var errorDescription: String? {
    switch self {
    case .unavailable: "Metal rendering is unavailable."
    case .allocation: "There is not enough memory to display this desktop."
    case .invalidFrame: "The remote desktop frame is invalid."
    case .commandFailed: "The desktop could not be rendered."
    }
  }
}

/// Buffer ownership moves from the staging worker to the GPU. The renderer
/// returns it to the worker only after the preceding blit completes.
private struct StagingBuffer: @unchecked Sendable { let metal: any MTLBuffer }

private struct UploadRegion {
  let rect: MTLRegion
  let offset: Int
  let rowBytes: Int
}

private struct UploadBatch: @unchecked Sendable {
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

/// MTLDevice supports buffer allocation on the staging worker.
private struct DeviceFactory: @unchecked Sendable { let device: any MTLDevice }

/// UIKit supplies the exact pixel dimensions of the current pane.
@MainActor
final class DesktopSurface: UIView, @MainActor CAMetalDisplayLinkDelegate {
  private final class DrawableView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
  }

  private var drawableView = DrawableView()
  var metalLayer: CAMetalLayer { drawableView.metalLayer }

  func installDrawableLayer(device: any MTLDevice, retaining previous: DesktopSurface? = nil) {
    updateLink?.invalidate()
    updateLink = nil
    displayScene = nil
    if drawableView.superview != nil {
      drawableView.removeFromSuperview()
      drawableView = DrawableView()
    }
    if let previous, previous !== self {
      previous.updateLink?.invalidate()
      previous.updateLink = nil
      previous.displayScene = nil
      drawableView = previous.drawableView
      previous.drawableView = DrawableView()
    }
    drawableView.frame = bounds
    drawableView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    insertSubview(drawableView, at: 0)
    drawableView.contentMode = .scaleAspectFill
    drawableView.clipsToBounds = true
    metalLayer.device = device
    metalLayer.pixelFormat = .bgra8Unorm
    metalLayer.framebufferOnly = true
    metalLayer.maximumDrawableCount = 2
    metalLayer.presentsWithTransaction = false
    setNeedsLayout()
  }

  var displayUpdate: ((CAMetalDisplayLink.Update) -> Void)?
  private var updateLink: CAMetalDisplayLink?
  private weak var displayScene: UIWindowScene?

  func setDisplayActive(_ active: Bool) {
    guard active, let scene = window?.windowScene else {
      updateLink?.isPaused = true
      return
    }
    if scene !== displayScene {
      updateLink?.invalidate()
      let link = CAMetalDisplayLink(metalLayer: metalLayer)
      link.preferredFrameLatency = 1
      let maximum = Float(scene.screen.maximumFramesPerSecond)
      link.preferredFrameRateRange = .init(
        minimum: min(60, maximum), maximum: maximum, preferred: maximum)
      link.delegate = self
      link.add(to: .main, forMode: .common)
      updateLink = link
      displayScene = scene
    }
    updateLink?.isPaused = false
  }

  func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
    guard link === updateLink else { return }
    displayUpdate?(update)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      updateLink?.invalidate()
      updateLink = nil
      displayScene = nil
    }
  }

  var fullSourceSize: CGSize? {
    didSet { if fullSourceSize != oldValue { setNeedsLayout() } }
  }

  var pixelSize: CGSize {
    let scale = traitCollection.displayScale
    let panel = CGSize(
      width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    guard let source = fullSourceSize else { return panel }
    // Preserve the source aspect with at most the panel's pixel budget.
    let sameOrientation = (source.width >= source.height) == (panel.width >= panel.height)
    let limit = sameOrientation ? panel : CGSize(width: panel.height, height: panel.width)
    let density = min(limit.width / source.width, limit.height / source.height)
    return CGSize(
      width: max(1, (source.width * density).rounded()),
      height: max(1, (source.height * density).rounded()))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let size = pixelSize
    if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
      metalLayer.contentsScale = traitCollection.displayScale
      metalLayer.drawableSize = size
    }
  }
}

private struct DesktopDraw {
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

@MainActor
final class DesktopRenderer: NSObject {
  let device: any MTLDevice
  private let queue: any MTLCommandQueue
  private let pipeline: any MTLRenderPipelineState
  private let videoColorSpace: CGColorSpace
  private lazy var videoContext = CIContext(
    mtlCommandQueue: queue, options: [.cacheIntermediates: false])
  private var reusableStaging: StagingBuffer?
  private var texture: (any MTLTexture)?
  // All conversion and display commands share one Metal queue. A texture can
  // be reused once its previous draw has been submitted to that queue.
  private struct VideoPicture {
    let texture: any MTLTexture
    let received: TimeInterval
    let desktopSize: CGSize
    let playback: Playback?
    #if REMOTE_MEASUREMENT
      var sequence: UInt64 = 0
      var markerGrid: StagingBuffer?
    #endif
  }
  private var pendingVideo: [VideoPicture] = []
  private var spareVideoTextures: [any MTLTexture] = []
  private var videoActiveUntil: TimeInterval = 0
  private var videoCadence = VideoDisplayCadence()
  private var lastVideoTick: TimeInterval?
  var hasContent: Bool { texture != nil || !pendingVideo.isEmpty }
  private weak var view: DesktopSurface?
  private var drawInFlight = false
  private var active = false
  private var viewerVisible = true
  let frameRate = FrameRate()
  var videoSizeChanged: ((CGSize) -> Void)?
  private(set) var awaitingNewModePicture = false
  var layoutPresented: ((Viewport, TimeInterval) -> Void)?
  private(set) var presentedViewport: Viewport?
  private var lastPresentationTime: TimeInterval = 0
  var inputViewport: Viewport {
    (presentedViewport ?? viewport).aspectFilled(to: viewport.viewSize)
  }
  weak var mediaClock: MacMediaClock?
  private var displayedPlayback: Playback?
  private var lastConfirmedPicture: UInt64 = 0
  private var pictureID: UInt64 = 0
  private var interactiveUntil: TimeInterval = 0
  private var frameReceived: TimeInterval?
  private var revision: UInt64 = 0
  #if REMOTE_MEASUREMENT
    private var pictureAtResume: UInt64 = 0
    private(set) var resumeCount: UInt64 = 0
    var presentedAfterResume: Bool { lastConfirmedPicture > pictureAtResume }
    /// The replay test supplies one complete source frame per upload.
    var videoDrawCompleted: (@MainActor (UInt64, TimeInterval) -> Void)?
    var videoFramePresented: ((UInt64, TimeInterval, Double) -> Void)?
    var movieTick: ((UInt64, TimeInterval, TimeInterval, TimeInterval, Int) -> Void)?
    var sampleVideoTexture: ((UInt64, any MTLTexture, any MTLCommandBuffer) -> Void)?
    private var displayedGrid: StagingBuffer?
    private let samplesTaps =
      ProcessInfo.processInfo.arguments.contains("--measure-taps")
      || ProcessInfo.processInfo.arguments.contains("--measure-first-presentation")
    private lazy var markerPipeline: (any MTLComputePipelineState)? = {
      guard let shader = device.makeDefaultLibrary()?.makeFunction(name: "classifyClickTarget")
      else { return nil }
      return try? device.makeComputePipelineState(function: shader)
    }()
    private var contentSequence: UInt64 = 0
    private var nextVideoSequence: UInt64 = 0
    let latency = ClickLatency()
    let zoomMeasurement = ZoomMeasurement()
  #endif
  private var redrawPending = false
  private var awaitingPresentation: UInt64?
  private var expectedPresentation: TimeInterval = 0
  private var queuedAt: TimeInterval = 0
  private var surfaceGeneration: UInt64 = 0
  var viewport = Viewport() {
    didSet {
      guard viewport != oldValue else { return }
      view?.fullSourceSize = viewport.drawsFullSource ? viewport.remoteSize : nil
      revision &+= 1
      redraw()
    }
  }

  init(view: DesktopSurface) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let library = device.makeDefaultLibrary(),
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    else { throw RenderError.unavailable }
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "desktopVertex")
    descriptor.fragmentFunction = library.makeFunction(name: "desktopFragment")
    descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
    self.device = device
    self.videoColorSpace = colorSpace
    self.queue = queue
    self.pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    super.init()
    attach(to: view)
  }

  /// UIKit can replace the presentation view during a fold. Keep the queue,
  /// texture and viewport together while moving to the new drawable layer.
  func attach(to view: DesktopSurface) {
    self.view?.setDisplayActive(false)
    self.view?.displayUpdate = nil
    surfaceGeneration &+= 1
    awaitingPresentation = nil
    active = false
    let previous = self.view
    self.view = view
    view.displayUpdate = { [weak self] update in self?.display(update) }
    view.fullSourceSize = viewport.drawsFullSource ? viewport.remoteSize : nil
    view.installDrawableLayer(device: device, retaining: previous)
    view.isOpaque = true
    view.accessibilityLabel = "Remote desktop"
    redraw()
  }

  /// A Retina switch can change the Mac layout without changing the pixel extent.
  /// Pictures already queued when the layout arrived belong to the old mode.
  func awaitNewModePicture() {
    pendingVideo.removeAll()
    awaitingNewModePicture = true
    updateDisplayLink()
  }

  func setActive(_ active: Bool) {
    self.active = active
    updateDisplayLink()
  }

  func setViewerVisible(_ visible: Bool) {
    guard viewerVisible != visible else { return }
    viewerVisible = visible
    #if REMOTE_MEASUREMENT
      if visible {
        resumeCount += 1
        pictureAtResume = pictureID
      }
    #endif
    surfaceGeneration &+= 1
    awaitingPresentation = nil
    pendingVideo.removeAll()
    lastVideoTick = nil
    videoCadence = VideoDisplayCadence()
    redraw()
  }

  func prioritizeRemoteInput() {
    interactiveUntil = CACurrentMediaTime() + 0.25
    videoActiveUntil = max(videoActiveUntil, interactiveUntil)
    videoCadence = VideoDisplayCadence()
    while pendingVideo.count > 1 {
      spareVideoTextures.append(pendingVideo.removeFirst().texture)
    }
    updateDisplayLink()
  }

  func clear() {
    awaitingNewModePicture = false
    // A different authenticated session must never inherit the previous desktop.
    if hasContent || presentedViewport != nil { view?.installDrawableLayer(device: device) }
    presentedViewport = nil
    lastPresentationTime = 0
    viewport.fit()
    frameRate.reset()
    frameReceived = nil
    displayedPlayback = nil
    surfaceGeneration &+= 1
    awaitingPresentation = nil
    #if REMOTE_MEASUREMENT
      latency.reset()
    #endif
    reusableStaging = nil
    pendingVideo.removeAll()
    spareVideoTextures.removeAll()
    videoActiveUntil = 0
    videoCadence = VideoDisplayCadence()
    lastVideoTick = nil
    texture = nil
    redraw()
  }

  /// VideoToolbox may output YUV or BGRA. Core Image samples its IOSurface
  /// on the desktop Metal queue. Returns the source dimensions after removing padding.
  @discardableResult
  func displayVideo(
    _ image: DecodedDesktop, desktopSize announced: CGSize, pendingSize: CGSize? = nil,
    previousSize: CGSize? = nil
  ) async throws -> CGSize? {
    let received = CACurrentMediaTime()
    let buffer = image.buffer
    let pixels = CIImage(cvPixelBuffer: buffer)
    let aperture = CVImageBufferGetCleanRect(buffer).intersection(pixels.extent)
    guard
      let desktopSize = Self.pictureExtent(
        aperture: aperture, announced: announced, pending: pendingSize, previous: previousSize)
    else { return nil }
    let content = Self.videoContentRect(aperture: aperture, desktopSize: desktopSize)
    guard !content.isEmpty else { throw RenderError.invalidFrame }
    let width = Int(content.width)
    let height = Int(content.height)
    guard width > 0, height > 0, width <= 16_777_216 / height,
      let command = queue.makeCommandBuffer()
    else { throw RenderError.invalidFrame }
    let priorTexture = pendingVideo.last?.texture ?? texture
    if priorTexture?.width != width || priorTexture?.height != height {
      pendingVideo.removeAll()
      spareVideoTextures.removeAll()
      videoCadence = VideoDisplayCadence()
    }
    // Keep the visible texture's transform until its replacement is drawable.
    if texture == nil && viewport.remoteSize != desktopSize {
      viewport.resize(view: viewport.viewSize, remote: desktopSize)
    }
    // Two waiting pictures absorb a burst. On overload discard the oldest
    // undisplayed picture so input and video never build up a long backlog.
    let target: any MTLTexture
    if pendingVideo.count == 2 {
      target = pendingVideo.removeFirst().texture
    } else if let recycled = spareVideoTextures.popLast() {
      target = recycled
    } else {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
      descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
      descriptor.storageMode = .private
      guard let allocated = device.makeTexture(descriptor: descriptor) else {
        throw RenderError.unavailable
      }
      target = allocated
    }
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
        let grid = device.makeBuffer(length: 128 * 128, options: .storageModeShared),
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
      sampleVideoTexture?(picture.sequence, target, command)
    #endif
    pendingVideo.append(picture)
    videoActiveUntil = max(interactiveUntil, received + 0.10)
    videoCadence.useSourcePeriod(received < interactiveUntil ? nil : image.period)
    updateDisplayLink()
    // Keep at most one conversion in flight. While Metal works, the decoder
    // replaces any waiting picture with its newest output.
    let converted = await withCheckedContinuation { continuation in
      command.addCompletedHandler { result in
        continuation.resume(returning: result.status == .completed)
      }
      command.commit()
    }
    try Task.checkCancellation()
    guard converted else { throw RenderError.commandFailed }
    return content.size
  }

  /// The first UDP picture at the new size can precede the TCP layout event.
  /// Prefer the requested mode only when its coded aperture identifies it.
  static func pictureExtent(
    aperture: CGRect, announced: CGSize, pending: CGSize?, previous: CGSize? = nil
  ) -> CGSize? {
    func nativeMatch(_ mode: CGSize) -> Bool {
      let dx = aperture.width - mode.width
      let dy = aperture.height - mode.height
      return (0..<32).contains(dx) && (0..<32).contains(dy)
    }
    func fitsScaledPicture(_ mode: CGSize) -> Bool {
      let content = videoContentRect(aperture: aperture, desktopSize: mode)
      return aperture.width - content.width < 16 && aperture.height - content.height < 16
    }
    guard !aperture.isEmpty else { return announced }
    if nativeMatch(announced) { return announced }
    guard let pending, pending != announced else {
      // TCP can announce the new orientation while UDP still carries a picture
      // of the old one. Keep scaled pictures with the new aspect ratio.
      if let previous, previous != announced, !fitsScaledPicture(announced),
        nativeMatch(previous) || fitsScaledPicture(previous)
      {
        return nil
      }
      return announced
    }
    if nativeMatch(pending) { return pending }
    if let previous, previous != announced, previous != pending,
      !fitsScaledPicture(announced), !fitsScaledPicture(pending),
      nativeMatch(previous) || fitsScaledPicture(previous)
    {
      return nil
    }
    return !fitsScaledPicture(announced) && fitsScaledPicture(pending) ? pending : announced
  }

  /// Apple's low-bandwidth encoder centers the desktop in a block-aligned
  /// picture. Both the clean aperture and Core Image use a lower-left origin.
  static func videoContentRect(aperture: CGRect, desktopSize: CGSize) -> CGRect {
    guard !aperture.isEmpty, desktopSize.width > 0, desktopSize.height > 0 else { return .zero }
    let padded =
      (0..<32).contains(aperture.width - desktopSize.width)
      && (0..<32).contains(aperture.height - desktopSize.height)
    let scale =
      padded ? 1 : min(aperture.width / desktopSize.width, aperture.height / desktopSize.height)
    let width = (desktopSize.width * scale).rounded()
    let height = (desktopSize.height * scale).rounded()
    return CGRect(
      x: (aperture.midX - width / 2).rounded(), y: (aperture.midY - height / 2).rounded(),
      width: width, height: height)
  }

  func upload(_ frame: Frame) async throws {
    guard !frame.patches.isEmpty else { return }
    let received = frameRate.enabled ? CACurrentMediaTime() : nil
    let factory = DeviceFactory(device: device)
    let staging = reusableStaging
    reusableStaging = nil
    let batch = try await Task.detached(priority: .userInitiated) {
      try UploadBatch(frame: frame, device: factory.device, reusing: staging)
    }.value
    try Task.checkCancellation()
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
    guard viewerVisible else { return }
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
      texture = target
      pictureID &+= 1
      displayedPlayback = nil
      frameReceived = received
      let remoteSize = CGSize(width: Int(frame.width), height: Int(frame.height))
      if viewport.remoteSize != remoteSize {
        viewport.resize(view: viewport.viewSize, remote: remoteSize)
      }
      revision &+= 1
      #if REMOTE_MEASUREMENT
        displayedGrid = nil
        contentSequence &+= 1
        latency.uploadCommitted(frame, revision: revision)
      #endif
      redraw()
    }
    try Task.checkCancellation()
    reusableStaging = batch.staging
  }

  private func redraw() {
    queuedAt = CACurrentMediaTime()
    redrawPending = true
    updateDisplayLink()
  }

  private func updateDisplayLink() {
    let pending =
      !pendingVideo.isEmpty || redrawPending || awaitingPresentation != nil
      || CACurrentMediaTime() < videoActiveUntil
    view?.setDisplayActive(
      viewerVisible && active && hasContent && pending)
  }

  private func display(_ update: CAMetalDisplayLink.Update) {
    guard viewerVisible, active, !drawInFlight, let view, view.window != nil, !view.bounds.isEmpty
    else { return }
    let now = CACurrentMediaTime()
    let target = update.targetPresentationTimestamp
    let refresh = lastVideoTick.map { target - $0 } ?? 0
    lastVideoTick = target
    if let oldest = pendingVideo.first,
      videoCadence.shouldPresent(
        at: target, refreshInterval: refresh, oldestWait: now - oldest.received,
        bufferedPictures: pendingVideo.count)
    {
      let next = pendingVideo.removeFirst()
      if let texture, texture.width == next.texture.width, texture.height == next.texture.height,
        texture.usage.contains(.shaderWrite)
      {
        spareVideoTextures.append(texture)
      }
      texture = next.texture
      if viewport.remoteSize != next.desktopSize || awaitingNewModePicture {
        awaitingNewModePicture = false
        viewport.resize(view: viewport.viewSize, remote: next.desktopSize)
        videoSizeChanged?(next.desktopSize)
      }
      pictureID &+= 1
      displayedPlayback = next.playback
      queuedAt = next.received
      frameReceived = next.received
      revision &+= 1
      redrawPending = true
      #if REMOTE_MEASUREMENT
        displayedGrid = next.markerGrid
        contentSequence = next.sequence
        movieTick?(
          next.sequence, next.received, target, videoCadence.period ?? 0, pendingVideo.count)
      #endif
    }
    guard let texture, redrawPending || (awaitingPresentation != nil && now >= expectedPresentation)
    else {
      if now >= videoActiveUntil { updateDisplayLink() }
      return
    }
    // A display-link update can still supply a drawable from before rotation.
    // Leave the previous presentation in place until the drawable and layout agree.
    let drawable = update.drawable
    let pixels = view.pixelSize
    guard viewport.viewSize == view.bounds.size, drawable.texture.width == Int(pixels.width),
      drawable.texture.height == Int(pixels.height)
    else { return }
    expectedPresentation = update.targetPresentationTimestamp
    drawInFlight = true
    draw(drawable, texture: texture, queued: queuedAt, acquired: now)
  }

  private func draw(
    _ drawable: any CAMetalDrawable, texture: any MTLTexture,
    queued: TimeInterval, acquired: TimeInterval
  ) {
    let geometry: SIMD4<Float>
    if viewport.drawsFullSource {
      // Core Animation performs the only crop, including during the rotation animation.
      geometry = SIMD4(0, 0, 1, 1)
    } else {
      let rect = viewport.desktopRect
      let size = viewport.viewSize
      geometry = SIMD4(
        Float(rect.minX / size.width), Float(rect.minY / size.height),
        Float(rect.width / size.width), Float(rect.height / size.height))
    }
    let draw = DesktopDraw(
      queue: queue, pipeline: pipeline, texture: texture, geometry: geometry
    )
    #if !targetEnvironment(simulator)
      awaitingPresentation = revision
    #endif
    let presented = presentationHandler(queued: queued)
    redrawPending = false
    #if REMOTE_MEASUREMENT
      let sequence = contentSequence
      let submittedRevision = revision
      latency.submission(revision: revision, phase: "render-queued")
    #endif
    #if targetEnvironment(simulator)
      let completedPlayback = displayedPlayback
      let completedPicture = pictureID
      let layout = viewport
      let generation = surfaceGeneration
    #endif
    let completed: @Sendable (Bool) -> Void = { [weak self] success in
      #if REMOTE_MEASUREMENT
        let completedAt = Date().timeIntervalSince1970
      #endif
      Task { @MainActor in
        guard let self else { return }
        #if REMOTE_MEASUREMENT
          if success { self.videoDrawCompleted?(sequence, completedAt) }
          self.latency.submission(revision: submittedRevision, phase: "render-completed")
        #endif
        #if targetEnvironment(simulator)
          if success, self.surfaceGeneration == generation {
            self.confirmPresentation(layout, at: CACurrentMediaTime())
          }
          if success, completedPicture > self.lastConfirmedPicture {
            self.lastConfirmedPicture = completedPicture
            completedPlayback?.presented()
          }
        #endif
        self.drawInFlight = false
        if !success { self.redrawPending = true }
        self.updateDisplayLink()
      }
    }
    draw.submit(
      drawable: drawable, acquired: acquired,
      presented: presented, completed: completed)
  }

  private func confirmPresentation(_ layout: Viewport, at time: TimeInterval) {
    guard time > lastPresentationTime else { return }
    lastPresentationTime = time
    guard presentedViewport != layout else { return }
    presentedViewport = layout
    layoutPresented?(layout, time)
  }

  private func presentationHandler(queued: TimeInterval) -> (
    @Sendable (TimeInterval, TimeInterval, TimeInterval) -> Void
  )? {
    #if targetEnvironment(simulator)
      return nil
    #else
      #if REMOTE_MEASUREMENT
        let sequence = contentSequence
        let grid = displayedGrid
        let gesture = zoomMeasurement.gesture
        let scale = viewport.pointScale
      #endif
      let revision = self.revision
      let picture = self.pictureID
      let playback = self.displayedPlayback
      let received = frameReceived
      let generation = surfaceGeneration
      let layout = viewport
      let mediaClock = self.mediaClock
      return { [weak self] time, acquired, encoded in
        Task { @MainActor in
          guard let self, self.surfaceGeneration == generation else { return }
          self.confirmPresentation(layout, at: time)
          if time > 0, self.awaitingPresentation == revision {
            self.awaitingPresentation = nil
            self.updateDisplayLink()
          }
          if time > 0, picture > self.lastConfirmedPicture {
            self.lastConfirmedPicture = picture
            playback?.presented()
          }
          if let received { mediaClock?.presented(received: received, at: time) }
          self.frameRate.presented(picture: picture, at: time, received: received)
          #if REMOTE_MEASUREMENT
            if time > 0, let received, time >= received {
              self.videoFramePresented?(sequence, time, (time - received) * 1000)
            }
            if time > 0, let grid, let received {
              self.latency.observeGrid(grid.metal, revision: revision, received: received)
            }
            self.zoomMeasurement.presented(gesture: gesture, scale: scale, at: time)
            self.latency.presented(
              revision: revision, at: time, queued: queued, acquired: acquired, encoded: encoded)
          #endif
        }
      }
    #endif
  }
}

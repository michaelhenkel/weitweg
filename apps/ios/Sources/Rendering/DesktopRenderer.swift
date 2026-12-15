import CoreImage
import MetalKit

@MainActor
final class DesktopRenderer: NSObject {
  let device: any MTLDevice
  private let queue: any MTLCommandQueue
  private let pipeline: any MTLRenderPipelineState
  private let converter: VideoTextureConverter
  private var uploader: FramebufferUploader
  private var texture: (any MTLTexture)?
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
    private var contentSequence: UInt64 = 0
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
    self.converter = try VideoTextureConverter(
      queue: queue, colorSpace: colorSpace, library: library)
    self.queue = queue
    self.uploader = FramebufferUploader(queue: queue)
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
    uploader = FramebufferUploader(queue: queue)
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
      let desktopSize = VideoGeometry.pictureExtent(
        aperture: aperture, announced: announced, pending: pendingSize, previous: previousSize)
    else { return nil }
    let content = VideoGeometry.videoContentRect(aperture: aperture, desktopSize: desktopSize)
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
    let picture = try converter.encode(
      image, pixels: pixels, content: content,
      desktopSize: desktopSize, received: received, target: target, command: command)
    #if REMOTE_MEASUREMENT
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

  func upload(_ frame: Frame) async throws {
    guard viewerVisible, !frame.patches.isEmpty else { return }
    let received = frameRate.enabled ? CACurrentMediaTime() : nil
    let uploader = self.uploader
    try await uploader.upload(
      frame, currentTexture: { self.texture },
      isCurrent: { self.viewerVisible && self.uploader === uploader },
      committed: { target in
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
      })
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
        let completedAt = CACurrentMediaTime()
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

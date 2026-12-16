import CoreImage
import MetalKit
import OSLog

@MainActor
final class DesktopRenderer: NSObject {
  let device: any MTLDevice
  private let queue: any MTLCommandQueue
  private let pipeline: any MTLRenderPipelineState
  private var followingBounds = false
  private var alignment: DesktopAlignment?
  var awaitingResize: (() -> Bool)?
  private var handoff: DesktopHandoff?
  private var pictureDensity: CGFloat = 1
  var backingScale: CGFloat = 1
  private let converter: VideoTextureConverter
  private var uploader: FramebufferUploader
  private var texture: (any MTLTexture)?
  private var video = VideoPictureQueue()
  private var drawing = DrawSchedule()
  var hasContent: Bool { texture != nil || !video.isEmpty }
  private weak var view: DesktopSurface?
  /// Drawing needs a visible scene and a canvas that is in a window and rendering.
  /// App switches change the scene. Layout and session changes affect the canvas.
  private var viewerVisible = true
  private var canvasActive = false
  private var canDraw: Bool { viewerVisible && canvasActive }
  let frameRate = FrameRate()
  var videoSizeChanged: ((CGSize) -> Void)?
  var permitsVideo: ((CGSize) -> Bool)?
  var awaitingNewModePicture: Bool { video.awaitingNewMode }
  var layoutPresented: ((Viewport, TimeInterval) -> Void)?
  private(set) var presentedViewport: Viewport?
  private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Display")
  private var decodedSize: CGSize?
  private var lastPresentationTime: TimeInterval = 0
  private var presentedDuringMotion = false
  var inputViewport: Viewport {
    if let live = view?.motionLayout(for: viewport) { return live }
    if presentedDuringMotion, let presentedViewport { return presentedViewport }
    return (presentedViewport ?? viewport).projected(to: viewport.viewSize)
  }
  weak var mediaClock: MacMediaClock?
  private var displayedPlayback: Playback?
  private var lastConfirmedPicture: UInt64 = 0
  private var pictureID: UInt64 = 0
  /// Remote input keeps video on the next refresh until this deadline.
  private var interactiveUntil: TimeInterval = 0
  /// When the displayed picture arrived, if frame-rate measurement or video recorded it.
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
  var viewport = Viewport() {
    didSet {
      guard viewport != oldValue else { return }
      if viewport.viewSize != oldValue.viewSize, let last = presentedViewport,
        last.displayScale == .retaining, last.remoteSize == viewport.remoteSize,
        last.reveal != nil || last.center != CGPoint(x: 0.5, y: 0.5)
      {
        view?.interruptedLayout = last
      }
      alignment = nil
      if handoff?.destination != viewport { handoff = nil }
      view?.remoteSize = viewport.remoteSize
      view?.retaining = viewport.displayScale == .retaining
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
    endTransition()
    self.view?.setDisplayActive(false)
    self.view?.displayUpdate = nil
    drawing.startGeneration()
    canvasActive = false
    let previous = self.view
    self.view = view
    view.displayUpdate = { [weak self] update in self?.display(update) }
    view.fullSourceSize = viewport.drawsFullSource ? viewport.remoteSize : nil
    view.installDrawableLayer(device: device, retaining: previous)
    view.remoteSize = viewport.remoteSize
    view.retaining = viewport.displayScale == .retaining
    view.isOpaque = true
    view.accessibilityLabel = String(localized: "Remote desktop")
    redraw()
  }

  /// A Retina switch can change the Mac layout without changing the pixel extent.
  func awaitNewModePicture() {
    video.awaitNewMode()
    updateDisplayLink()
  }

  func discardQueuedVideo() {
    guard !video.isEmpty else { return }
    video.restart()
    updateDisplayLink()
  }

  func setActive(_ active: Bool) {
    canvasActive = active
    if !active { endTransition() }
    updateDisplayLink()
  }

  func setViewerVisible(_ visible: Bool) {
    guard viewerVisible != visible else { return }
    viewerVisible = visible
    if !visible { endTransition() }
    #if REMOTE_MEASUREMENT
      if visible {
        resumeCount += 1
        pictureAtResume = pictureID
      }
    #endif
    drawing.startGeneration()
    video.restart()
    redraw()
  }

  func prioritizeRemoteInput() {
    interactiveUntil = CACurrentMediaTime() + 0.25
    video.prioritizeInput(until: interactiveUntil)
    updateDisplayLink()
  }

  func clear() {
    endTransition()
    // A different authenticated session must never inherit the previous desktop.
    if hasContent || presentedViewport != nil { view?.installDrawableLayer(device: device) }
    decodedSize = nil
    presentedViewport = nil
    lastPresentationTime = 0
    viewport.fit()
    frameRate.reset()
    frameReceived = nil
    displayedPlayback = nil
    drawing.startGeneration()
    #if REMOTE_MEASUREMENT
      latency.reset()
    #endif
    uploader = FramebufferUploader(queue: queue)
    video = VideoPictureQueue()
    texture = nil
    redraw()
  }

  private func endTransition() {
    view?.interruptedLayout = nil
    alignment = nil
    handoff = nil
    view?.rotation = nil
    followingBounds = false
    presentedDuringMotion = false
  }

  /// VideoToolbox may output YUV or BGRA. Core Image samples its IOSurface
  /// on the desktop Metal queue. Returns the source dimensions after removing padding.
  @discardableResult
  func displayVideo(
    _ image: DecodedDesktop, desktopSize: CGSize, acceptsPicture: (CGSize) -> Bool = { _ in true }
  ) async throws -> CGSize? {
    let received = CACurrentMediaTime()
    let buffer = image.buffer
    let pixels = CIImage(cvPixelBuffer: buffer)
    let aperture = CVImageBufferGetCleanRect(buffer).intersection(pixels.extent)
    guard
      let content = VideoGeometry.content(in: aperture, for: desktopSize),
      acceptsPicture(desktopSize)
    else { return nil }
    if decodedSize != desktopSize {
      decodedSize = desktopSize
      let delivery = Int((received - image.decodedAt) * 1_000_000)
      logger.info(
        "Decoded display \(Int(desktopSize.width)) × \(Int(desktopSize.height)), delivery \(delivery) µs, aperture \(Int(aperture.width)) × \(Int(aperture.height))"
      )
    }
    let width = Int(content.width)
    let height = Int(content.height)
    guard width > 0, height > 0, width <= 16_777_216 / height,
      let command = queue.makeCommandBuffer()
    else { throw RenderError.invalidFrame }
    video.matchSize(width: width, height: height, displayed: texture)
    // Keep the visible texture's transform until its replacement is drawable.
    if texture == nil && viewport.remoteSize != desktopSize {
      viewport.resize(view: viewport.viewSize, remote: desktopSize)
    }
    let target = try video.texture(width: width, height: height, device: device)
    let picture = try converter.encode(
      image, pixels: pixels, content: content,
      desktopSize: desktopSize, received: received, target: target, command: command)
    #if REMOTE_MEASUREMENT
      sampleVideoTexture?(picture.sequence, target, command)
    #endif
    video.enqueue(picture, sourcePeriod: image.period, interactiveUntil: interactiveUntil)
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

  func upload(_ frame: Frame, acceptsPicture: () -> Bool = { true }) async throws {
    guard viewerVisible, !frame.patches.isEmpty else { return }
    let received = frameRate.enabled ? CACurrentMediaTime() : nil
    let uploader = self.uploader
    try await uploader.upload(
      frame, currentTexture: { self.texture },
      isCurrent: { self.viewerVisible && self.uploader === uploader && acceptsPicture() },
      committed: { target in
        let remoteSize = CGSize(width: Int(frame.width), height: Int(frame.height))
        texture = target
        pictureID &+= 1
        displayedPlayback = nil
        frameReceived = received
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
    drawing.request(queuedAt: CACurrentMediaTime())
    updateDisplayLink()
  }

  private func updateDisplayLink() {
    let pending =
      handoff != nil || !video.isEmpty || drawing.hasWork || followingBounds
      || view?.rotation != nil
      || video.isActive(at: CACurrentMediaTime())
    view?.setDisplayActive(canDraw && hasContent && pending)
  }

  private func display(_ update: CAMetalDisplayLink.Update) {
    guard canDraw, !drawing.inFlight, let view, view.window != nil, !view.bounds.isEmpty
    else { return }
    // A display-link update can still supply a drawable from before rotation.
    // Leave the previous presentation in place until the drawable and layout agree.
    let drawable = update.drawable
    let visible = view.presentationSize()
    let pixels = view.pixelSize
    guard viewport.viewSize == view.bounds.size, drawable.texture.width == Int(pixels.width),
      drawable.texture.height == Int(pixels.height)
    else { return }
    let now = CACurrentMediaTime()
    let target = update.targetPresentationTimestamp
    if case (let next, let startsMode)? = video.next(at: target, now: now) {
      // The destination can change between decoding and this display-link tick.
      guard permitsVideo?(next.desktopSize) != false else {
        updateDisplayLink()
        return
      }
      if let texture { video.recycle(texture, replacedBy: next.texture) }
      texture = next.texture
      if viewport.remoteSize != next.desktopSize || startsMode {
        viewport.resize(view: viewport.viewSize, remote: next.desktopSize)
        videoSizeChanged?(next.desktopSize)
      }
      pictureID &+= 1
      displayedPlayback = next.playback
      frameReceived = next.received
      revision &+= 1
      drawing.request(queuedAt: next.received)
      #if REMOTE_MEASUREMENT
        displayedGrid = next.markerGrid
        contentSequence = next.sequence
        movieTick?(next.sequence, next.received, target, video.period ?? 0, video.count)
      #endif
    }
    let wasAnimating = followingBounds
    let moving = visible != viewport.viewSize || view.rotation != nil || view.isMoving
    if !moving || view.interruptedLayout?.remoteSize != viewport.remoteSize {
      view.interruptedLayout = nil
    }
    let transition = transitionLayout(at: target, moving: moving)
    pictureDensity = backingScale
    let aligning = alignment?.isMoving(at: target) == true
    followingBounds =
      (handoff != nil || aligning || moving)
      && viewport.zoom == 1
      && (viewport.displayScale == .retaining || viewport.drawsFullSource)
    if wasAnimating || followingBounds || view.isMoving {
      revision &+= 1
      drawing.request(queuedAt: now)
    }
    guard let texture, drawing.isDue(at: now) else {
      if !video.isActive(at: now) { updateDisplayLink() }
      return
    }
    let frame: DesktopTransition.Frame
    if let transition {
      frame = DesktopTransition.frame(for: transition, visible: transition.viewSize)
    } else if let layout = view.motionLayout(for: viewport) {
      let backing = view.retainedBacking.map { viewport.fitted(in: $0) } ?? viewport
      let image = DesktopTransition.frame(for: backing, visible: backing.viewSize)
      frame = DesktopTransition.Frame(layout: layout, rect: image.rect)
    } else {
      frame = DesktopTransition.frame(
        for: viewport, visible: followingBounds ? visible : viewport.viewSize,
        projection: followingBounds ? view.projection : nil, interrupted: view.interruptedLayout)
    }
    draw(drawable, texture: texture, frame: frame, target: target, acquired: now)
  }

  private func transitionLayout(at time: TimeInterval, moving: Bool) -> Viewport? {
    guard !moving, viewport.zoom == 1, !UIAccessibility.isReduceMotionEnabled else {
      alignment = nil
      handoff = nil
      return nil
    }
    if viewport.displayScale == .retaining, awaitingResize?() == true {
      if alignment == nil {
        alignment = DesktopAlignment(pane: viewport, start: time)
      }
      return alignment?.layout(at: time)
    }
    alignment = nil
    if handoff == nil, let prior = presentedViewport, prior.remoteSize != viewport.remoteSize {
      handoff = DesktopHandoff(
        from: prior, to: viewport, oldDensity: pictureDensity, newDensity: backingScale, at: time)
    }
    guard let incoming = handoff?.layout(at: time) else {
      handoff = nil
      return nil
    }
    return incoming
  }

  private func draw(
    _ drawable: any CAMetalDrawable, texture: any MTLTexture,
    frame: DesktopTransition.Frame, target: TimeInterval, acquired: TimeInterval
  ) {
    let draw = DesktopDraw(
      queue: queue, pipeline: pipeline,
      texture: texture, frame: frame
    )
    let layout = frame.layout
    let moving = followingBounds
    let presented = presentationHandler(layout: layout, moving: moving, queued: drawing.queuedAt)
    #if targetEnvironment(simulator)
      // The simulator reports no presentation time. Completion confirms the draw.
      drawing.submit(revision: revision, expected: nil)
    #else
      drawing.submit(revision: revision, expected: target)
    #endif
    #if REMOTE_MEASUREMENT
      let sequence = contentSequence
      let submittedRevision = revision
      latency.submission(revision: revision, phase: "render-queued")
    #endif
    #if targetEnvironment(simulator)
      let completedPlayback = displayedPlayback
      let completedPicture = pictureID
      let generation = drawing.generation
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
          if success, self.drawing.generation == generation {
            self.confirmPresentation(layout, moving: moving, at: CACurrentMediaTime())
          }
          if success, completedPicture > self.lastConfirmedPicture {
            self.lastConfirmedPicture = completedPicture
            completedPlayback?.presented()
          }
        #endif
        self.drawing.complete(success: success)
        self.updateDisplayLink()
      }
    }
    draw.submit(
      drawable: drawable, acquired: acquired,
      presented: presented, completed: completed)
  }

  private func confirmPresentation(_ layout: Viewport, moving: Bool, at time: TimeInterval) {
    guard time > lastPresentationTime else { return }
    lastPresentationTime = time
    presentedDuringMotion = moving
    guard presentedViewport != layout else { return }
    if presentedViewport?.remoteSize != layout.remoteSize {
      let size = layout.remoteSize
      #if targetEnvironment(simulator)
        logger.info("Metal completed \(Int(size.width)) × \(Int(size.height))")
      #else
        logger.info("Metal presented \(Int(size.width)) × \(Int(size.height))")
      #endif
    }
    presentedViewport = layout
    layoutPresented?(layout, time)
  }

  private func presentationHandler(layout: Viewport, moving: Bool, queued: TimeInterval) -> (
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
      let generation = drawing.generation
      let mediaClock = self.mediaClock
      return { [weak self] time, acquired, encoded in
        Task { @MainActor in
          guard let self, self.drawing.generation == generation else { return }
          self.confirmPresentation(layout, moving: moving, at: time)
          if time > 0, self.drawing.confirm(revision: revision) {
            self.updateDisplayLink()
          }
          if time > 0, picture > self.lastConfirmedPicture {
            self.lastConfirmedPicture = picture
            playback?.presented()
            if let received { mediaClock?.presented(received: received, at: time) }
            #if REMOTE_MEASUREMENT
              if let received, time >= received {
                self.videoFramePresented?(sequence, time, (time - received) * 1000)
              }
            #endif
          }
          self.frameRate.presented(picture: picture, at: time, received: received)
          #if REMOTE_MEASUREMENT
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

import CoreImage
import MetalKit
import OSLog

@MainActor
final class DesktopRenderer: NSObject {
  let device: any MTLDevice
  private let queue: any MTLCommandQueue
  private let pipelines: DesktopDraw.Pipelines
  /// The last desktop stands in for the next one until the Mac draws it.
  private var standIn: ReflowPicture?
  private var presentedReflow: Viewport?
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
  /// Reports a stand-in for the next layout. Its pixels are not from the Mac.
  var reflowPresented: ((Viewport, TimeInterval) -> Void)?
  private(set) var presentedViewport: Viewport?
  /// Reports where text changed while the user types, as a fraction of the desktop.
  var textChanged: ((DesktopChange) -> Void)?
  private var typingUntil: TimeInterval = 0
  private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Display")
  private var decodedSize: CGSize?
  private var lastPresentationTime: TimeInterval = 0
  var inputViewport: Viewport {
    if viewport.reflow != nil { return viewport }
    if let presentedReflow { return presentedReflow }
    return (presentedViewport ?? viewport).projected(to: viewport.viewSize)
  }
  /// A pinched desktop keeps its own position. Without a picture there is
  /// nothing to arrange.
  var canReflow: Bool { texture != nil && presentedViewport != nil && viewport.zoom == 1 }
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
      updateReflow(from: oldValue)
      view?.retaining = viewport.displayScale == .retaining
      view?.fullSourceSize = layerSource
      revision &+= 1
      redraw()
    }
  }

  init(view: DesktopSurface) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
      let library = device.makeDefaultLibrary(),
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    else { throw RenderError.unavailable }
    self.device = device
    self.converter = try VideoTextureConverter(
      queue: queue, colorSpace: colorSpace, library: library)
    self.queue = queue
    self.uploader = FramebufferUploader(queue: queue)
    self.pipelines = try DesktopDraw.Pipelines(device: device, library: library)
    super.init()
    attach(to: view)
  }

  /// UIKit can replace the presentation view during a fold. Keep the queue,
  /// texture and viewport together while moving to the new drawable layer.
  func attach(to view: DesktopSurface) {
    self.view?.setDisplayActive(false)
    self.view?.displayUpdate = nil
    drawing.startGeneration()
    canvasActive = false
    let previous = self.view
    self.view = view
    view.displayUpdate = { [weak self] update in self?.display(update) }
    view.fullSourceSize = layerSource
    view.installDrawableLayer(device: device, retaining: previous)
    view.retaining = viewport.displayScale == .retaining
    view.isOpaque = true
    view.accessibilityLabel = String(localized: "Remote desktop")
    redraw()
  }

  /// The desktop whose proportions the drawable takes, when it holds all of one.
  private var layerSource: CGSize? {
    if let reflow = viewport.reflow { return reflow.target }
    return viewport.drawsFullSource ? viewport.remoteSize : nil
  }

  private func updateReflow(from old: Viewport) {
    let previous = old.reflow
    guard viewport.reflow != previous else { return }
    if let reflow = viewport.reflow {
      standIn = texture.flatMap { ReflowPicture(texture: $0, reflow: reflow) }
      findSeams()
    } else {
      let shown = standIn != nil
      standIn = nil
      // The Mac's picture fills the layer that held its stand-in.
      if shown, previous?.isDelivered(by: viewport.remoteSize) == true { return }
    }
    // An interrupted reflow can also return to the desktop it started from.
    guard let source = viewport.reflow?.source ?? previous?.source else { return }
    view?.beginReflow(spanning: viewport.span(of: source), over: old.span(of: source))
    drawing.startGeneration()
  }

  /// The search precedes the first draw of the stand-in on the same queue.
  private func findSeams() {
    guard let standIn, let command = queue.makeCommandBuffer() else { return }
    pipelines.seams.encode(standIn, into: command)
    let reflow = standIn.reflow
    command.addCompletedHandler { [weak self] result in
      guard result.status == .completed else { return }
      Task { @MainActor in
        guard let self, let current = self.standIn, current.reflow == reflow else { return }
        self.view?.extendBackdrop(current.foundSeams.backdrop)
      }
    }
    command.commit()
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
    if !active { view?.finishReflow() }
    updateDisplayLink()
  }

  func setViewerVisible(_ visible: Bool) {
    guard viewerVisible != visible else { return }
    viewerVisible = visible
    if !visible { view?.finishReflow() }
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
    // A different authenticated session must never inherit the previous desktop.
    if hasContent || presentedViewport != nil { view?.installDrawableLayer(device: device) }
    decodedSize = nil
    presentedViewport = nil
    presentedReflow = nil
    lastPresentationTime = 0
    texture = nil
    if viewport.reflow != nil {
      viewport.resize(
        view: viewport.viewSize, remote: viewport.remoteSize, displayScale: .retaining)
    }
    viewport.fit()
    standIn = nil
    frameRate.reset()
    frameReceived = nil
    displayedPlayback = nil
    typingUntil = 0
    drawing.startGeneration()
    #if REMOTE_MEASUREMENT
      latency.reset()
    #endif
    uploader = FramebufferUploader(queue: queue)
    video = VideoPictureQueue()
    redraw()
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
    let format = image.textureFormat
    video.match(width: width, height: height, format: format, displayed: texture)
    // Keep the visible texture's transform until its replacement is drawable.
    if texture == nil && viewport.remoteSize != desktopSize {
      viewport.resize(view: viewport.viewSize, remote: desktopSize)
    }
    let target = try video.texture(width: width, height: height, format: format, device: device)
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
        replaceTexture(with: target)
        pictureID &+= 1
        displayedPlayback = nil
        frameReceived = received
        if viewport.remoteSize != remoteSize { adopt(remoteSize) }
        revision &+= 1
        #if REMOTE_MEASUREMENT
          displayedGrid = nil
          contentSequence &+= 1
          latency.uploadCommitted(frame, revision: revision)
        #endif
        redraw()
      })
  }

  /// The Mac echoes a keystroke within this time, also on a mobile network.
  func expectTyping() { typingUntil = CACurrentMediaTime() + 1 }

  private func findTextChange(from previous: any MTLTexture, to next: any MTLTexture) {
    guard CACurrentMediaTime() < typingUntil, viewport.reflow == nil,
      let command = queue.makeCommandBuffer(),
      let cells = pipelines.changes.encode(from: previous, to: next, into: command)
    else { return }
    let result = StagingBuffer(metal: cells)
    command.addCompletedHandler { [weak self] command in
      guard command.status == .completed, let change = ChangeFinder.change(in: result.metal)
      else { return }
      Task { @MainActor in self?.textChanged?(change) }
    }
    command.commit()
  }

  private func replaceTexture(with next: any MTLTexture) {
    if let texture, texture !== next { findTextChange(from: texture, to: next) }
    // The converter must not recycle a texture that a later draw still samples.
    if let texture, texture !== next, texture !== standIn?.texture {
      video.recycle(texture, replacedBy: next)
    }
    texture = next
    view?.showsHighRange = next.pixelFormat == .rgba16Float
  }

  /// The first picture of a layout takes over the geometry of its stand-in.
  private func adopt(_ size: CGSize) {
    let delivered = viewport.reflow?.isDelivered(by: size) == true
    viewport.resize(
      view: viewport.viewSize, remote: size, displayScale: delivered ? .resizing : nil)
  }

  private func redraw() {
    drawing.request(queuedAt: CACurrentMediaTime())
    updateDisplayLink()
  }

  private func updateDisplayLink() {
    let pending =
      !video.isEmpty || drawing.hasWork || video.isActive(at: CACurrentMediaTime())
    view?.setDisplayActive(canDraw && hasContent && pending)
  }

  private func display(_ update: CAMetalDisplayLink.Update) {
    guard canDraw, !drawing.inFlight, let view, view.window != nil, !view.bounds.isEmpty
    else { return }
    // A display-link update can still supply a drawable from before rotation.
    // Leave the previous presentation in place until the drawable and layout agree.
    let drawable = update.drawable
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
      replaceTexture(with: next.texture)
      if viewport.remoteSize != next.desktopSize || startsMode {
        adopt(next.desktopSize)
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
    // Accepting the picture can start another reflow on a new layer.
    guard let texture, drawing.isDue(at: now), drawable.layer === view.metalLayer else {
      if !video.isActive(at: now) { updateDisplayLink() }
      return
    }
    draw(drawable, content: content(texture), target: target, acquired: now)
  }

  private func content(_ texture: any MTLTexture) -> DesktopDraw.Content {
    if viewport.reflow != nil, let standIn { return .reflow(standIn) }
    // The full-source layer absorbs the rounding difference of an even-pixel mode.
    if viewport.drawsFullSource { return .desktop(texture, rect: SIMD4(0, 0, 1, 1)) }
    let rect = viewport.desktopRect
    let size = viewport.viewSize
    return .desktop(
      texture,
      rect: SIMD4(
        Float(rect.minX / size.width), Float(rect.minY / size.height),
        Float(rect.width / size.width), Float(rect.height / size.height)))
  }

  private func draw(
    _ drawable: any CAMetalDrawable, content: DesktopDraw.Content,
    target: TimeInterval, acquired: TimeInterval
  ) {
    let draw = DesktopDraw(queue: queue, pipelines: pipelines, content: content)
    let presented = presentationHandler(queued: drawing.queuedAt)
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
      let layout = viewport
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
            self.confirmPresentation(layout, at: CACurrentMediaTime())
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

  private func confirmPresentation(_ layout: Viewport, at time: TimeInterval) {
    guard time > lastPresentationTime else { return }
    lastPresentationTime = time
    view?.drawablePresented()
    guard layout.reflow == nil else {
      presentedReflow = layout
      reflowPresented?(layout, time)
      return
    }
    presentedReflow = nil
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
      let generation = drawing.generation
      let layout = viewport
      let mediaClock = self.mediaClock
      return { [weak self] time, acquired, encoded in
        Task { @MainActor in
          guard let self, self.drawing.generation == generation else { return }
          self.confirmPresentation(layout, at: time)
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

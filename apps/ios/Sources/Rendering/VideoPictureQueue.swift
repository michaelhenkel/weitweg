import Metal

/// Converted video pictures waiting for a display refresh, and the textures
/// they release. Two waiting pictures absorb a burst. On overload the oldest
/// undisplayed picture gives up its texture, so input and video never build up
/// a long backlog. Remote input takes priority over source pacing.
struct VideoPictureQueue {
  private static let capacity = 2
  /// Keep the display link running briefly after each picture so the next
  /// picture does not wait for the link to restart.
  private static let linger: TimeInterval = 0.10
  private var pending: [VideoPicture] = []
  private var spare: [any MTLTexture] = []
  private var cadence = VideoDisplayCadence()
  private var lastRefresh: TimeInterval?
  private var activeUntil: TimeInterval = 0
  /// A Retina switch can change the Mac layout without changing the pixel
  /// extent. The first picture after it must replace the layout.
  private(set) var awaitingNewMode = false

  var isEmpty: Bool { pending.isEmpty }
  var count: Int { pending.count }
  var period: TimeInterval? { cadence.period }

  func isActive(at time: TimeInterval) -> Bool { time < activeUntil }

  /// Pictures already queued when a new layout arrives belong to the old mode.
  mutating func awaitNewMode() {
    pending.removeAll()
    awaitingNewMode = true
  }

  /// A visibility change makes waiting pictures stale and restarts pacing.
  mutating func restart() {
    pending.removeAll()
    lastRefresh = nil
    cadence = VideoDisplayCadence()
  }

  /// Keep only the newest waiting picture and stop pacing by the source period.
  mutating func prioritizeInput(until deadline: TimeInterval) {
    activeUntil = max(activeUntil, deadline)
    cadence = VideoDisplayCadence()
    while pending.count > 1 {
      spare.append(pending.removeFirst().texture)
    }
  }

  /// A change of picture size or range invalidates waiting pictures and recycled textures.
  mutating func match(
    width: Int, height: Int, format: MTLPixelFormat = .bgra8Unorm, displayed: (any MTLTexture)?
  ) {
    let prior = pending.last?.texture ?? displayed
    guard prior?.width != width || prior?.height != height || prior?.pixelFormat != format
    else { return }
    pending.removeAll()
    spare.removeAll()
    cadence = VideoDisplayCadence()
  }

  /// Storage for the next conversion: the oldest waiting picture's texture when
  /// the queue is full, then a recycled texture, then a new allocation.
  mutating func texture(
    width: Int, height: Int, format: MTLPixelFormat = .bgra8Unorm, device: any MTLDevice
  ) throws -> any MTLTexture {
    if pending.count == Self.capacity { return pending.removeFirst().texture }
    if let recycled = spare.popLast() { return recycled }
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: format, width: width, height: height, mipmapped: false)
    descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
    descriptor.storageMode = .private
    guard let allocated = device.makeTexture(descriptor: descriptor) else {
      throw RenderError.unavailable
    }
    return allocated
  }

  /// During input, show each picture on the next refresh. Otherwise pace by
  /// the source period.
  mutating func enqueue(
    _ picture: VideoPicture, sourcePeriod: TimeInterval?, interactiveUntil: TimeInterval
  ) {
    pending.append(picture)
    activeUntil = max(interactiveUntil, picture.received + Self.linger)
    cadence.useSourcePeriod(picture.received < interactiveUntil ? nil : sourcePeriod)
  }

  /// Call on every display-link update. Returns the picture for this refresh
  /// and whether it is the first picture of a new layout.
  mutating func next(
    at target: TimeInterval, now: TimeInterval
  ) -> (picture: VideoPicture, startsMode: Bool)? {
    let refresh = lastRefresh.map { target - $0 } ?? 0
    lastRefresh = target
    guard let oldest = pending.first,
      cadence.shouldPresent(
        at: target, refreshInterval: refresh, oldestWait: now - oldest.received,
        bufferedPictures: pending.count)
    else { return nil }
    let startsMode = awaitingNewMode
    awaitingNewMode = false
    return (pending.removeFirst(), startsMode)
  }

  /// A replaced video texture can hold a later picture of the same size.
  /// Framebuffer textures lack shader write access and are never recycled here.
  mutating func recycle(_ texture: any MTLTexture, replacedBy next: any MTLTexture) {
    guard texture.width == next.width, texture.height == next.height,
      texture.pixelFormat == next.pixelFormat,
      texture.usage.contains(.shaderWrite)
    else { return }
    spare.append(texture)
  }
}

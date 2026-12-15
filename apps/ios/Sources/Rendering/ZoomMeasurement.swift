#if REMOTE_MEASUREMENT
  import QuartzCore

  /// Measurements include only transformed drawables physically presented
  /// between touch-down and release on this device's monotonic clock.
  @MainActor final class ZoomMeasurement {
    static let enabled = ProcessInfo.processInfo.arguments.contains("--measure-slider")
    private(set) var gesture = 0
    private var start: CFTimeInterval = 0
    private var end: CFTimeInterval?
    private var updates = 0
    private var frames = 0
    private var trackingWrites = 0
    private var releasedWrites = 0
    private var previousScale: CGFloat = 1
    private var initialScale: CGFloat = 1
    private var lastPresentation: CFTimeInterval = 0

    func begin(scale: CGFloat) {
      gesture += 1
      start = CACurrentMediaTime()
      end = nil
      previousScale = scale
      initialScale = scale
      updates = 0
      frames = 0
      trackingWrites = 0
      releasedWrites = 0
      lastPresentation = 0
    }
    func moved() { updates += 1 }
    func released() { end = CACurrentMediaTime() }
    func sentResize() {
      guard gesture > 0 else { return }
      if end == nil { trackingWrites += 1 } else { releasedWrites += 1 }
    }
    func presented(gesture: Int, scale: CGFloat, at time: CFTimeInterval) {
      guard gesture > 0, gesture == self.gesture, time >= start, time <= (end ?? .infinity),
        time > lastPresentation, scale != previousScale
      else { return }
      previousScale = scale
      lastPresentation = time
      frames += 1
    }
    var result: String {
      "\(gesture) \(updates) \(frames) \(trackingWrites) \(releasedWrites) \(previousScale / initialScale) \((end ?? start) - start)"
    }
  }
#endif

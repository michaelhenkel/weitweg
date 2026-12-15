import Foundation

/// Counts distinct desktop images actually presented in the preceding second.
@MainActor
final class FrameRate {
  #if targetEnvironment(simulator)
    static let isSupported = false
  #else
    static let isSupported = true
  #endif
  private struct Presentation {
    let time: TimeInterval
    let renderMilliseconds: Double?
  }

  private var presentations: [Presentation] = []
  private var lastReceived: TimeInterval?
  private var lastPicture: UInt64 = 0
  var enabled = false { didSet { if !enabled { reset() } } }

  func reset() {
    lastPicture = 0
    lastReceived = nil
    presentations.removeAll(keepingCapacity: true)
  }

  func presented(picture: UInt64, at time: TimeInterval, received: TimeInterval? = nil) {
    guard enabled, picture > lastPicture, time > 0 else { return }
    lastPicture = picture
    var renderMilliseconds: Double?
    if let received, received <= time, lastReceived.map({ received > $0 }) ?? true {
      renderMilliseconds = (time - received) * 1000
      lastReceived = received
    }
    presentations.removeAll { $0.time <= time - 1 }
    presentations.append(Presentation(time: time, renderMilliseconds: renderMilliseconds))
  }

  func count(at time: TimeInterval) -> Int {
    presentations.count { $0.time > time - 1 && $0.time <= time }
  }

  func medianRenderMilliseconds(at time: TimeInterval) -> Double? {
    let samples = presentations.compactMap { sample in
      sample.time > time - 1 && sample.time <= time ? sample.renderMilliseconds : nil
    }.sorted()
    guard !samples.isEmpty else { return nil }
    return (samples[(samples.count - 1) / 2] + samples[samples.count / 2]) / 2
  }
}

/// A movie may reach the viewer on alternating Mac refreshes (for example,
/// 24 fps on a 60 Hz desktop). Recover its period over multiple pictures.
/// The display link selects the nearest refresh on the Duo's own timeline.
struct VideoDisplayCadence {
  // The Mac captures at up to 60 Hz. Use refresh-slot pacing for slower
  // material. Fast motion already follows the sender's packet clock.
  private static let rates: [Double] = [15, 20, 24, 25, 30]
  private var arrivals: [TimeInterval] = []
  private(set) var period: TimeInterval?
  private var nextPresentation: TimeInterval?

  mutating func observe(at time: TimeInterval) {
    if let last = arrivals.last, time <= last || time - last > 0.16 { self = Self() }
    arrivals.append(time)
    if let period, arrivals.count >= 5 {
      let recent = arrivals.suffix(5)
      let intervals = zip(recent, recent.dropFirst())
      if intervals.allSatisfy({ $1 - $0 < period * 0.72 })
        || intervals.allSatisfy({ $1 - $0 > period * 1.4 })
      {
        arrivals = Array(recent)
        self.period = nil
        nextPresentation = nil
      }
    }
    guard arrivals.count >= 17 else { return }
    if arrivals.count > 49 { arrivals.removeFirst() }
    // Start after 17 pictures and extend the estimate as more arrive. A
    // single Mac refresh changes a 12-picture estimate enough to confuse
    // 24 and 25 fps. The longer spans distinguish them during playback.
    var span: TimeInterval = 0
    for (first, last) in zip(arrivals.prefix(5), arrivals.suffix(5)) { span += last - first }
    let mean = span / Double(5 * (arrivals.count - 5))
    let candidate = Self.rates.min { abs(1 / $0 - mean) < abs(1 / $1 - mean) }
    guard let candidate else { return }
    let nominal = period.flatMap { abs(mean - $0) < $0 * 0.023 ? $0 : nil } ?? 1 / candidate
    let recent = arrivals.suffix(17)
    let regular = zip(recent, recent.dropFirst()).count {
      (nominal * 0.4...nominal * 1.65).contains($1 - $0)
    }
    let detected = regular >= 13 && abs(mean - nominal) < nominal * 0.055 ? nominal : nil
    if detected != period {
      period = detected
      nextPresentation = nil
    }
  }

  mutating func useSourcePeriod(_ value: TimeInterval?) {
    if period != value {
      period = value
      nextPresentation = nil
    }
  }

  mutating func shouldPresent(
    at target: TimeInterval, refreshInterval: TimeInterval, oldestWait: TimeInterval = 0,
    bufferedPictures: Int = 1
  ) -> Bool {
    guard let period else { return true }
    guard let next = nextPresentation else {
      nextPresentation = target + period
      return true
    }
    let halfRefresh = min(max(0, refreshInterval) / 2, period / 2)
    // If two complete pictures are waiting a full source period behind, recover
    // one refresh of delay at a time while still showing each picture in order.
    if bufferedPictures > 1, oldestWait >= period, target < next,
      target + 3 * halfRefresh >= next
    {
      nextPresentation = target + period
      return true
    }
    guard target + halfRefresh >= next else { return false }
    // Discard elapsed slots if the app or source stalled. Never catch up by
    // presenting two movie pictures on the same hardware refresh.
    let slots = max(1, floor((target + halfRefresh - next) / period) + 1)
    nextPresentation = next + slots * period
    return true
  }
}

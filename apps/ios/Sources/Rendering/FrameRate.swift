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

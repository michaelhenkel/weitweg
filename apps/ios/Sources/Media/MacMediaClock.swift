import Foundation
import Synchronization

/// RTCP maps each RTP clock onto the Mac's common NTP timeline. The audio
/// renderer supplies the corresponding host time on the phone.
final class MacMediaClock: Sendable {
  static let videoRate = Int64(mediaClockRateHz(kind: .video))
  private static let audioRate = Double(mediaClockRateHz(kind: .audio))
  private struct Mapping {
    let source: UInt32
    let rtp: UInt32
    let ntp: UInt64
  }

  private struct AudioPoint {
    let source: UInt32
    let timestamp: UInt32
    let hostTime: UInt64
  }

  private struct State {
    var audioMap: Mapping?
    var videoMap: Mapping?
    var audio: AudioPoint?
    var renderLeadNanoseconds: Double = 8_000_000
    var lastPicture: TimeInterval = 0
    var stamp: VideoPacketTime?
    var sourceTime: TimeInterval = 0
    var cadence = VideoDisplayCadence()
  }

  private let state = Mutex(State())

  func reset() { state.withLock { $0 = State() } }

  var sourcePeriod: TimeInterval? { state.withLock { $0.cadence.period } }

  func observePicture(_ stamp: VideoPacketTime) {
    state.withLock { state in
      if state.stamp == stamp { return }
      if let last = state.stamp, last.source == stamp.source {
        let ticks = Int32(bitPattern: stamp.timestamp &- last.timestamp)
        guard ticks > 0 else { return }
        state.sourceTime += Double(ticks) / Double(Self.videoRate)
      } else {
        state.cadence = VideoDisplayCadence()
        state.sourceTime = 0
      }
      state.stamp = stamp
      state.cadence.observe(at: state.sourceTime)
    }
  }

  func clearAudioAnchor() { state.withLock { $0.audio = nil } }

  func update(kind: MediaKind, source: UInt32, rtp: UInt32, ntp: UInt64) {
    let mapping = Mapping(source: source, rtp: rtp, ntp: ntp)
    state.withLock {
      switch kind {
      case .audio: $0.audioMap = mapping
      case .video: $0.videoMap = mapping
      }
    }
  }

  func played(source: UInt32, timestamp: UInt32, hostTime: UInt64) {
    state.withLock {
      $0.audio = AudioPoint(source: source, timestamp: timestamp, hostTime: hostTime)
    }
  }

  /// Schedule compressed video early enough for its measured display path.
  /// Count the first presentation of each picture and ignore stale redraws.
  func presented(received: TimeInterval, at time: TimeInterval) {
    let delay = time - received
    guard delay > 0, delay < 0.12 else { return }
    state.withLock {
      guard received > $0.lastPicture else { return }
      $0.lastPicture = received
      let lead = min(65_000_000, max(8_000_000, delay * 1_000_000_000 + 2_000_000))
      $0.renderLeadNanoseconds += (lead - $0.renderLeadNanoseconds) / 8
    }
  }

  func videoDeadline(source: UInt32, timestamp: UInt32, now: UInt64) -> UInt64 {
    state.withLock { state in
      guard let audio = state.audio, let audioMap = state.audioMap, audioMap.source == audio.source,
        let videoMap = state.videoMap, videoMap.source == source,
        audio.hostTime >= now || now - audio.hostTime < 1_000_000_000
      else { return now }
      let difference =
        Double(Int64(bitPattern: videoMap.ntp &- audioMap.ntp)) / 4_294_967_296
        + Double(Int32(bitPattern: timestamp &- videoMap.rtp)) / Double(Self.videoRate)
        - Double(Int32(bitPattern: audio.timestamp &- audioMap.rtp)) / Self.audioRate
      let delay =
        Double(audio.hostTime) - Double(now) + difference * 1_000_000_000
        - state.renderLeadNanoseconds
      // Reserve decode and display time. A stalled speaker must never hold the desktop.
      guard delay > 0, delay <= 120_000_000 else { return now }
      return now + UInt64(delay)
    }
  }
}

/// Extend the screen sender's RTP clock between successive pictures. Network
/// batches can straddle a picture boundary or contain only part of a picture.
struct VideoPacketTime: Equatable {
  let source: UInt32
  let timestamp: UInt32

  init?(packet: Data) {
    guard packet.count >= 12 else { return nil }
    (source, timestamp) = packet.withUnsafeBytes { bytes in
      (
        UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)),
        UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
      )
    }
  }

  init(source: UInt32, timestamp: UInt32) {
    self.source = source
    self.timestamp = timestamp
  }
}

struct VideoPacketPacer {
  private var previous: (stamp: VideoPacketTime, arrival: UInt64, deadline: UInt64)?

  mutating func deadline(for stamp: VideoPacketTime, arrival: UInt64, audioDeadline: UInt64)
    -> UInt64
  {
    if let previous, previous.stamp == stamp { return previous.deadline }
    let ticks = previous.map { Int32(bitPattern: stamp.timestamp &- $0.stamp.timestamp) } ?? 0
    let deadline: UInt64
    if let previous, previous.stamp.source == stamp.source, ticks > 0,
      Int64(ticks) <= MacMediaClock.videoRate / 5,
      arrival - previous.arrival <= 200_000_000
    {
      let predicted =
        Int64(previous.deadline) + Int64(ticks) * 1_000_000_000 / MacMediaClock.videoRate
      // A small cushion absorbs short arrival bursts. Slew gently toward
      // audio playout so clock updates cannot release several pictures at once.
      let synchronized = audioDeadline > arrival
      let target = Int64(synchronized ? audioDeadline : arrival + 8_000_000)
      let adjustment = min(1_000_000, max(-1_000_000, target - predicted))
      let limit = Int64(arrival) + (synchronized ? 120_000_000 : 16_666_667)
      deadline = UInt64(min(limit, max(Int64(arrival), predicted + adjustment)))
    } else {
      deadline = max(arrival, audioDeadline)
    }
    previous = (stamp, arrival, deadline)
    return deadline
  }
}

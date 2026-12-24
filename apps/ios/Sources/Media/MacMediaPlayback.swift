import AVFoundation
import OSLog
import RFBRendering

/// VideoToolbox returns an immutable image owned by Core Video. The stream
/// retains at most the newest image while Metal presents its predecessor.
struct DecodedDesktop: @unchecked Sendable {
  let buffer: CVPixelBuffer
  let decodedAt = CACurrentMediaTime()
  var period: TimeInterval?
  var playback: Playback?
}

extension PacketBatch {
  /// Each zero-based Data slice retains the one immutable batch backing store.
  func datagrams() throws -> [Data] {
    let owner = payload as NSData
    var offset = 0
    var packets: [Data] = []
    packets.reserveCapacity(lengths.count)
    for length in lengths {
      let count = Int(length)
      guard count > 0, count <= owner.length - offset else { throw Failure.InvalidMessage }
      packets.append(
        Data(
          bytesNoCopy: UnsafeMutableRawPointer(mutating: owner.bytes.advanced(by: offset)),
          count: count, deallocator: .custom { [owner] _, _ in withExtendedLifetime(owner) {} }))
      offset += count
    }
    guard offset == owner.length else { throw Failure.InvalidMessage }
    return packets
  }
}

/// All players belonging to a viewer share an activation count. Releasing an
/// old decoder after a reconnect cannot interrupt the replacement's sound.
final class MacAudioOutput: @unchecked Sendable {
  private let lock = NSLock()
  private var players = 0
  private var mixesWithOthers = false

  /// A session that does not mix ends as soon as another app plays sound.
  func setMixesWithOthers(_ mixes: Bool) {
    lock.withLock {
      guard mixesWithOthers != mixes else { return }
      mixesWithOthers = mixes
      guard players > 0 else { return }
      do { try setCategory() } catch {
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Audio")
          .error("Audio session mixing failed")
      }
    }
  }

  /// Picture in Picture needs the category even while the Mac is muted.
  func prepare() {
    lock.withLock {
      guard players == 0 else { return }
      do { try setCategory() } catch {
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Audio")
          .error("Audio session preparation failed")
      }
    }
  }

  private func setCategory() throws {
    try AVAudioSession.sharedInstance().setCategory(
      .playback, mode: .moviePlayback, options: mixesWithOthers ? [.mixWithOthers] : [])
  }

  func acquire() throws -> @Sendable () -> Void {
    try lock.withLock {
      if players == 0 {
        try setCategory()
        try AVAudioSession.sharedInstance().setActive(true)
      }
      players += 1
    }
    return { [self] in
      lock.withLock {
        players -= 1
        if players == 0 {
          do {
            try AVAudioSession.sharedInstance().setActive(
              false, options: [.notifyOthersOnDeactivation])
          } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Audio")
              .error("Audio session deactivation failed")
          }
        }
      }
    }
  }
}

actor MacMediaPlayback {
  nonisolated let images: AsyncStream<DecodedDesktop>
  private let output: AsyncStream<DecodedDesktop>.Continuation
  private let video = VideoStreamManager()
  private let audio: AppleRemoteAudioPlayer
  nonisolated let clock = MacMediaClock()
  private struct VideoBatch {
    let stamp: VideoPacketTime
    let deadline: UInt64
    var packets: [Data]
    var bytes: Int
  }
  private var pending: [VideoBatch] = []
  private static let maxPendingBytes = 4 * 1024 * 1024
  private var pendingBytes = 0
  private var pacer = VideoPacketPacer()
  private var wake: Task<Void, Never>?
  private var interactiveUntil: UInt64 = 0
  private var muted: Bool

  init(
    muted: Bool, route: MacAudioOutput = MacAudioOutput(),
    audioScheduled: (@Sendable () -> Void)? = nil
  ) throws {
    (images, output) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    audio = try AppleRemoteAudioPlayer(
      acquireAudioSession: { try route.acquire() },
      playbackTimingSink: { [clock] timing in
        clock.played(
          source: timing.ssrc, timestamp: timing.rtpTimestamp, hostTime: timing.hostTimeNanos)
        audioScheduled?()
      })
    self.muted = muted
  }

  func start(width: UInt16, height: UInt16, tiles: UInt32, playback: Playback? = nil) {
    clearVideo()
    clock.reset()
    pacer = VideoPacketPacer()
    audio.reset()
    video.onLossDetected = { _ in playback?.requestKeyframe() }
    video.onDecoderFailure = { [weak self] _ in
      playback?.requestKeyframe()
      Task {
        await self?.restartDecoder(width: width, height: height, tiles: tiles, playback: playback)
      }
    }
    restartDecoder(width: width, height: height, tiles: tiles, playback: playback)
  }

  private var stopped = false
  private func restartDecoder(width: UInt16, height: UInt16, tiles: UInt32, playback: Playback?) {
    guard !stopped else { return }
    video.startStream(
      streamID: 0, width: Int(width), height: Int(height),
      usesDecodingOrderNumbers: tiles > 1, numberOfTiles: Int(tiles)
    ) { [output, clock] buffer, _ in
      output.yield(DecodedDesktop(buffer: buffer, period: clock.sourcePeriod, playback: playback))
    }
  }

  /// Process steady-state media on this actor. Only control transitions need
  /// to wake the UI task that owns the connection.
  func nextControlEvent(from connection: Connection) async throws -> Event {
    while !Task.isCancelled {
      switch try await connection.nextEvent() {
      case .mediaPackets(let kind, let batch):
        #if REMOTE_MEASUREMENT
          let start = DispatchTime.now().uptimeNanoseconds
        #endif
        let packets = try batch.datagrams()
        #if REMOTE_MEASUREMENT
          if sample != nil {
            sample?.batches += 1
            sample?.unpackNanos += DispatchTime.now().uptimeNanoseconds - start
          }
        #endif
        receive(packets, kind: kind)
      case .mediaClock(let kind, let source, let rtp, let ntp):
        clock.update(kind: kind, source: source, rtp: rtp, ntp: ntp)
      case let control: return control
      }
    }
    throw CancellationError()
  }

  func receive(_ packets: [Data], kind: MediaKind) {
    switch kind {
    case .audio:
      if !muted { for packet in packets { audio.enqueueRTPPacket(packet) } }
    case .video:
      submitVideo(packets)
    }
  }

  #if REMOTE_MEASUREMENT
    struct DeliverySample: Sendable {
      var pictures = 0
      var longestSourceInterval = 0.0
      var longestArrivalInterval = 0.0
      var batches = 0
      var unpackNanos: UInt64 = 0
      fileprivate var last: (VideoPacketTime, UInt64)?
      mutating func observe(_ stamp: VideoPacketTime, arrival: UInt64) {
        guard last?.0 != stamp else { return }
        if let (previous, start) = last, previous.source == stamp.source {
          let ticks = Int32(bitPattern: stamp.timestamp &- previous.timestamp)
          guard ticks > 0 else { return }
          longestSourceInterval = max(
            longestSourceInterval, 1000 * Double(ticks) / Double(MacMediaClock.videoRate))
          longestArrivalInterval = max(longestArrivalInterval, Double(arrival - start) / 1e6)
        }
        pictures += 1
        last = (stamp, arrival)
      }
    }
    private var sample: DeliverySample?
    func beginMeasurement() { sample = DeliverySample() }
    func endMeasurement() -> DeliverySample? {
      defer { sample = nil }
      return sample
    }
    nonisolated var decodedFrameCount: UInt64 { video.decodeProgress.decoderOutputCount }
  #endif

  func setMuted(_ muted: Bool) {
    guard !Task.isCancelled, self.muted != muted else { return }
    clock.clearAudioAnchor()
    self.muted = muted
    pacer = VideoPacketPacer()
    if muted {
      audio.stop()
      flushVideo()
    }
  }

  // RFBRendering returns the number of complete access units submitted. Most RTP
  // fragments complete no picture. Decoder recovery arrives through its callbacks.
  private func submitVideo(_ packets: [Data]) {
    var start = packets.startIndex
    while start < packets.endIndex {
      guard let stamp = VideoPacketTime(packet: packets[start]) else {
        start += 1
        continue
      }
      var end = start + 1
      while end < packets.endIndex && VideoPacketTime(packet: packets[end]) == stamp { end += 1 }
      let group =
        start == packets.startIndex && end == packets.endIndex
        ? packets : Array(packets[start..<end])
      enqueueVideo(group, stamp: stamp)
      start = end
    }
  }

  func prioritizeInput() {
    let now = DispatchTime.now().uptimeNanoseconds
    if now >= interactiveUntil {
      pacer = VideoPacketPacer()
      flushVideo()
    }
    interactiveUntil = now + 250_000_000
  }

  private func enqueueVideo(_ packets: [Data], stamp: VideoPacketTime) {
    let now = DispatchTime.now().uptimeNanoseconds
    #if REMOTE_MEASUREMENT
      sample?.observe(stamp, arrival: now)
    #endif
    clock.observePicture(stamp)
    if now < interactiveUntil {
      _ = video.feedRTPBatch(packets)
      return
    }
    let audioDeadline =
      muted ? now : clock.videoDeadline(source: stamp.source, timestamp: stamp.timestamp, now: now)
    let deadline = pacer.deadline(for: stamp, arrival: now, audioDeadline: audioDeadline)
    if pending.isEmpty && deadline <= now {
      _ = video.feedRTPBatch(packets)
      return
    }
    let bytes = packets.reduce(0) { $0 + $1.count }
    if pendingBytes + bytes > Self.maxPendingBytes || pending.count >= 128 { flushVideo() }
    if bytes >= Self.maxPendingBytes {
      _ = video.feedRTPBatch(packets)
      return
    }
    if let last = pending.indices.last, pending[last].stamp == stamp {
      pending[last].packets.append(contentsOf: packets)
      pending[last].bytes += bytes
    } else {
      pending.append(VideoBatch(stamp: stamp, deadline: deadline, packets: packets, bytes: bytes))
    }
    pendingBytes += bytes
    if wake == nil { drainVideo() }
  }

  private func drainVideo() {
    wake = nil
    let now = DispatchTime.now().uptimeNanoseconds
    let ready = pending.prefix { $0.deadline <= now }
    for batch in ready {
      _ = video.feedRTPBatch(batch.packets)
      pendingBytes -= batch.bytes
    }
    pending.removeFirst(ready.count)
    if let first = pending.first {
      let delay = first.deadline - now
      wake = Task { [weak self] in
        do { try await Task.sleep(nanoseconds: delay) } catch { return }
        guard !Task.isCancelled else { return }
        await self?.drainVideo()
      }
    }
  }

  private func flushVideo() {
    for batch in pending { _ = video.feedRTPBatch(batch.packets) }
    clearVideo()
  }

  private func clearVideo() {
    wake?.cancel()
    wake = nil
    pending.removeAll(keepingCapacity: true)
    pendingBytes = 0
  }

  func stop() {
    stopped = true
    video.onLossDetected = nil
    video.onDecoderFailure = nil
    clearVideo()
    clock.reset()
    muted = true
    audio.stop()
    output.finish()
    video.stopStream()
  }
}

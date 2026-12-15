import XCTest

@testable import Weitweg

final class MacMediaClockTests: XCTestCase {
  func testCadenceUsesTheSenderClockAcrossRolloverAndDuplicateFragments() throws {
    let clock = MacMediaClock()
    for frame in 0..<48 {
      let stamp = VideoPacketTime(source: 1, timestamp: UInt32.max &- 5000 &+ UInt32(frame * 960))
      clock.observePicture(stamp)
      clock.observePicture(stamp)
    }
    XCTAssertEqual(try XCTUnwrap(clock.sourcePeriod), 1.0 / 25, accuracy: 0.00001)
    clock.observePicture(VideoPacketTime(source: 2, timestamp: 1))
    XCTAssertNil(clock.sourcePeriod)
  }

  func testBatchSlicesAreZeroBasedAndValidateAllLengths() throws {
    let input = PacketBatch(payload: Data([1, 2, 3, 4]), lengths: [1, 3])
    let parts = try input.datagrams()
    XCTAssertEqual(parts.map { $0[0] }, [1, 2])
    XCTAssertEqual(parts.last, Data([2, 3, 4]))
    XCTAssertThrowsError(try PacketBatch(payload: Data([0]), lengths: [2]).datagrams())
    XCTAssertThrowsError(try PacketBatch(payload: Data([0]), lengths: []).datagrams())
  }

  func testConcurrentProfileEditsMergeByID() async throws {
    let suite = "RemoteStoreTest." + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let store = ProfileStore(suiteName: suite)
    let a = ComputerProfile(name: "First", host: "first.invalid")
    let b = ComputerProfile(name: "Second", host: "second.invalid")
    let updates = try await store.updates()
    async let first: Void = store.upsert(a)
    async let second: Void = store.upsert(b)
    _ = try await (first, second)
    var reader = updates.makeAsyncIterator()
    let published = await reader.next()
    XCTAssertEqual(Set(published?.map(\.id) ?? []), [a.id, b.id])
    let saved = try await store.load()
    XCTAssertEqual(Set(saved.map(\.id)), [a.id, b.id])
  }

  func testVideoFragmentsShareADeadlineAndPicturesKeepTheirSourceCadence() {
    var pacer = VideoPacketPacer()
    let now: UInt64 = 5_000_000_000
    let first = VideoPacketTime(source: 7, timestamp: .max - 100)
    XCTAssertEqual(pacer.deadline(for: first, arrival: now, audioDeadline: now), now)
    XCTAssertEqual(
      pacer.deadline(for: first, arrival: now + 1_000_000, audioDeadline: now + 9_000_000), now)
    let second = VideoPacketTime(source: 7, timestamp: first.timestamp &+ 400)
    let deadline = pacer.deadline(for: second, arrival: now + 8_000_000, audioDeadline: now)
    XCTAssertGreaterThan(deadline, now + 15_000_000)
    XCTAssertLessThan(deadline, now + 18_000_000)
    let later = now + 1_000_000_000
    XCTAssertEqual(
      pacer.deadline(
        for: VideoPacketTime(source: 7, timestamp: second.timestamp + 24_000), arrival: later,
        audioDeadline: later), later)
  }

  func testRTPClockFieldsAndSourceChanges() throws {
    XCTAssertNil(VideoPacketTime(packet: Data(repeating: 0, count: 11)))
    let header = Data([0x80, 0xfb, 0, 3, 0, 0, 0x0e, 0xa6, 0, 0, 0, 1])
    let stamp = try XCTUnwrap(VideoPacketTime(packet: header))
    XCTAssertEqual(stamp, VideoPacketTime(source: 1, timestamp: 3750))
    var pacer = VideoPacketPacer()
    let start: UInt64 = 1_000_000_000
    _ = pacer.deadline(for: stamp, arrival: start, audioDeadline: start + 20_000_000)
    let next = VideoPacketTime(source: 1, timestamp: stamp.timestamp + 1000)
    let at = start + 40_000_000
    let due = pacer.deadline(for: next, arrival: at, audioDeadline: at + 20_000_000)
    XCTAssertGreaterThanOrEqual(due - start, 60_000_000)
    XCTAssertLessThan(due - start, 63_000_000)
    XCTAssertEqual(
      pacer.deadline(
        for: VideoPacketTime(source: 2, timestamp: 0),
        arrival: at, audioDeadline: at), at)
  }

  func testAudioSyncAccountsForActualPresentationsOncePerPicture() {
    let clock = MacMediaClock()
    let now: UInt64 = 2_000_000_000
    clock.update(source: 1, rtp: 0, ntp: 4 << 32)
    clock.update(source: 2, rtp: 0, ntp: 4 << 32)
    clock.played(source: 1, timestamp: 0, hostTime: now + 60_000_000)
    let before = clock.videoDeadline(source: 2, timestamp: 0, now: now)
    clock.presented(received: 1, at: 1.032)
    let after = clock.videoDeadline(source: 2, timestamp: 0, now: now)
    XCTAssertLessThan(after, before)
    clock.presented(received: 1, at: 1.055)
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: now), after)
  }

  func testRolloverAndStaleAudioNeverDelayTheDesktop() {
    let clock = MacMediaClock()
    let now: UInt64 = 5_000_000_000
    clock.update(source: 1, rtp: .max - 479, ntp: 10 << 32)
    clock.update(source: 2, rtp: .max - 239, ntp: 10 << 32)
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: now), now)
    clock.played(source: 1, timestamp: 0, hostTime: now + 25_000_000)
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: now), now + 17_000_000)
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 24_000, now: now), now)
    clock.clearAudioAnchor()
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: now), now)
    clock.played(source: 1, timestamp: 0, hostTime: now + 25_000_000)
    let later = now + 2_000_000_000
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: later), later)
    clock.reset()
    XCTAssertEqual(clock.videoDeadline(source: 2, timestamp: 0, now: now), now)
  }
}

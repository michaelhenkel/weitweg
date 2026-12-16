import AVFAudio
import XCTest

@testable import Weitweg

@MainActor
final class SessionRecoveryTests: XCTestCase {
  private let mac = ComputerProfile(name: "Office", host: "office.invalid")

  func testBookmarkResolvesOnlyTheSavedComputerAndOriginalSecurity() throws {
    let data = try XCTUnwrap(SessionBookmark(mac).data)
    let encoded = try PropertyListSerialization.propertyList(from: data, format: nil)
    let fields = try XCTUnwrap(encoded as? [String: Any])
    XCTAssertEqual(Set(fields.keys), ["computer", "security", "highPerformance"])
    XCTAssertEqual(SessionBookmark.resolve(data, in: [mac]), mac)
    XCTAssertNil(SessionBookmark.resolve(Data(), in: [mac]))
    XCTAssertNil(SessionBookmark.resolve(data, in: []))
    var replaced = mac
    replaced.id = UUID()
    XCTAssertNil(SessionBookmark.resolve(data, in: [replaced]))
    var edited = mac
    edited.security = .tls
    XCTAssertNil(SessionBookmark.resolve(data, in: [edited]))
    edited = mac
    edited.highPerformance = false
    XCTAssertNil(SessionBookmark.resolve(data, in: [edited]))
    let standard = try XCTUnwrap(SessionBookmark(edited).data)
    XCTAssertEqual(SessionBookmark.resolve(standard, in: [mac]), edited)
  }

  func testResumeRequiresStoredAccessAndMacIdentity() async throws {
    let suite = UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let store = ProfileStore(suiteName: suite)
    for saved in [false, true] {
      if saved { try await store.save(mac, password: "") }
      do {
        _ = try await store.connectionAccess(for: mac, restoring: true)
        XCTFail("Started automatic login without saved access and trust")
      } catch StoreError.keychain(errSecItemNotFound) {}
    }
    try await store.saveTrustedKey("fixture", for: mac)
    let access = try await store.connectionAccess(for: mac, restoring: true)
    XCTAssertEqual(access.trustedKey, "fixture")
    try await store.remove(mac)
  }

  func testAllRestorationEventOrdersAndDuplicateNotifications() throws {
    enum Signal: CaseIterable { case attached, active, loaded }
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let windows = SessionBookmarks(defaults: defaults)
    let data = try XCTUnwrap(SessionBookmark(mac).data)
    for first in Signal.allCases {
      for second in Signal.allCases where second != first {
        let third = try XCTUnwrap(Signal.allCases.first { $0 != first && $0 != second })
        let session = SessionModel(store: .shared, defaults: defaults)
        session.setViewerVisible(false)
        var loaded: [ComputerProfile]?
        windows["window"] = data
        for (index, signal) in [first, second, third].enumerated() {
          switch signal {
          case .active: session.setViewerVisible(true)
          case .attached: session.bindWindow("window")
          case .loaded: loaded = [mac]
          }
          for _ in 0..<2 {
            session.restore(from: loaded)
            XCTAssertEqual(session.profile, index == 2 ? mac : nil)
            XCTAssertEqual(session.status, index == 2 ? .connecting : .disconnected)
            XCTAssertEqual(windows["window"], data)
          }
        }
        session.finishSession()
        session.restore(from: loaded)
        XCTAssertEqual(session.status, .disconnected)
        XCTAssertNil(windows["window"])
      }
    }
  }

  func testDiscardingWindowClearsOnlyItsOwnSession() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let windows = SessionBookmarks(defaults: defaults)
    let data = try XCTUnwrap(SessionBookmark(mac).data)
    windows["discarded"] = data
    windows["retained"] = data
    windows.remove(window: "discarded")
    let reopened = SessionBookmarks(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
    XCTAssertNil(reopened["discarded"])
    XCTAssertEqual(reopened["retained"], data)
  }

  func testRestoreAndManualSelectionCannotStartTwoViewers() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let windows = SessionBookmarks(defaults: defaults)
    let connections = SessionConnections()
    let first = SessionModel(store: .shared, defaults: defaults, connections: connections)
    let second = SessionModel(store: .shared, defaults: defaults, connections: connections)
    defer {
      first.disconnect()
      second.disconnect()
    }
    let data = try XCTUnwrap(SessionBookmark(mac).data)
    windows["first"] = data
    first.bindWindow("first")
    second.bindWindow("second")
    second.restore(from: [mac])
    XCTAssertNil(second.profile)
    first.setViewerVisible(false)
    first.restore(from: [mac])
    XCTAssertNil(first.profile)
    first.setViewerVisible(true)
    first.restore(from: [mac])
    first.restore(from: [mac])
    first.connect(mac)
    XCTAssertEqual(first.bookmark, SessionBookmark(mac))
    XCTAssertEqual(first.status, .connecting)
    first.relinquishHiddenSession()
    XCTAssertEqual(first.profile, mac)
    first.setViewerVisible(false)
    first.setViewerVisible(true)
    XCTAssertEqual(first.profile, mac)
    XCTAssertEqual(first.bookmark, SessionBookmark(mac))
    windows["second"] = data
    second.restore(from: [mac])
    XCTAssertEqual(second.status, .failed(.setup(.alreadyViewing)))
    XCTAssertNil(second.bookmark)
    XCTAssertNil(windows["second"])
    XCTAssertEqual(windows["first"], data)
    first.finishSession()
    XCTAssertEqual(first.status, .disconnected)
    XCTAssertNil(first.bookmark)
    XCTAssertNil(windows["first"])
  }

  func testReclaimedWindowRestoresOnceAndCannotResurrectAForgottenComputer() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let session = SessionModel(store: .shared, defaults: defaults)
    let windows = SessionBookmarks(defaults: defaults)
    windows["scene"] = try XCTUnwrap(SessionBookmark(mac).data)
    session.bindWindow("scene")
    session.restore(from: [mac])
    session.setViewerVisible(false)
    session.relinquishHiddenSession()
    session.relinquishHiddenSession()
    XCTAssertNil(session.profile)
    XCTAssertEqual(session.bookmark, SessionBookmark(mac))
    session.setViewerVisible(true)
    session.restore(from: [mac])
    XCTAssertEqual(session.profile, mac)
    XCTAssertEqual(session.status, .connecting)
    session.setViewerVisible(false)
    session.relinquishHiddenSession()
    session.setViewerVisible(true)
    session.restore(from: [])
    XCTAssertNil(session.profile)
    XCTAssertNil(session.bookmark)
    XCTAssertEqual(session.status, .disconnected)
    XCTAssertNil(windows["scene"])
  }

  func testHiddenSoundMixesWithOtherAppsAndTheSessionStaysActive() throws {
    let output = MacAudioOutput()
    let release = try output.acquire()
    let session = AVAudioSession.sharedInstance()
    XCTAssertEqual(session.category, .playback)
    XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
    output.setMixesWithOthers(true)
    XCTAssertEqual(session.category, .playback)
    XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
    // A player that starts while hidden must not interrupt another app either.
    let replacement = try output.acquire()
    release()
    XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
    output.setMixesWithOthers(false)
    XCTAssertFalse(session.categoryOptions.contains(.mixWithOthers))
    replacement()
  }

  func testCancelledReplacementCannotOvertakeTransportTeardown() async throws {
    let connections = SessionConnections()
    let (started, opening) = AsyncStream<Void>.makeStream()
    let (closing, release) = AsyncStream<Void>.makeStream()
    let shutdown = Task { for await _ in closing {} }
    var order: [String] = []
    let first = try XCTUnwrap(
      connections.start(for: mac) {
        opening.finish()
        await shutdown.value
        order.append("closed")
      })
    for await _ in started {}
    XCTAssertNil(connections.start(for: mac) { XCTFail("Duplicate viewer") })
    first.cancel()
    let cancelled = try XCTUnwrap(connections.start(for: mac) { XCTFail("Cancelled viewer") })
    cancelled.cancel()
    let next = try XCTUnwrap(connections.start(for: mac) { order.append("opened") })
    let other = ComputerProfile(name: "Second", host: "second.invalid")
    let independent = try XCTUnwrap(connections.start(for: other) { order.append("independent") })
    await independent.value
    XCTAssertEqual(order, ["independent"])
    release.finish()
    await next.value
    XCTAssertEqual(order, ["independent", "closed", "opened"])
  }
}

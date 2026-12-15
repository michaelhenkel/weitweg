import Security
import XCTest

@testable import Weitweg

final class ProfileStoreTests: XCTestCase {
  func testConcurrentProfileEditsMergeByID() async throws {
    let suite = "RemoteStoreTest." + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let store = ProfileStore(suiteName: suite)
    let a = ComputerProfile(name: "First", host: "first.invalid")
    let b = ComputerProfile(name: "Second", host: "second.invalid")
    let updates = try await store.updates()
    async let first: Void = store.save(a, password: "")
    async let second: Void = store.save(b, password: "")
    _ = try await (first, second)
    var reader = updates.makeAsyncIterator()
    let published = await reader.next()
    XCTAssertEqual(Set(published?.map(\.id) ?? []), [a.id, b.id])
    let saved = try await store.load()
    XCTAssertEqual(Set(saved.map(\.id)), [a.id, b.id])
    try await store.remove(a)
    try await store.remove(b)
  }

  func testSavedComputerColorPreferenceSurvivesRelaunch() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var profile = ComputerProfile(name: "Test", host: "localhost")
    let existing = try encoder.encode(profile)
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: existing) as? [String: Any])
    XCTAssertNil(fields["reducedColor"])
    XCTAssertEqual(try decoder.decode(ComputerProfile.self, from: existing).pixelFormat, .rgb888)
    profile.reducedColor = true
    let reduced = try decoder.decode(ComputerProfile.self, from: encoder.encode(profile))
    XCTAssertEqual(reduced.pixelFormat, .rgb565)
  }

  func testSavedMacMediaPreferenceSurvivesMigrationAndRelaunch() throws {
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var profile = ComputerProfile(name: "Office", host: "localhost")
    let legacy = try encoder.encode(profile)
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
    XCTAssertNil(fields["highPerformance"])
    XCTAssertTrue(try decoder.decode(ComputerProfile.self, from: legacy).usesMacMedia)
    profile.highPerformance = false
    let standard = try decoder.decode(ComputerProfile.self, from: encoder.encode(profile))
    XCTAssertFalse(standard.usesMacMedia)
    for security in [SavedSecurity.tls, .veNCrypt] {
      profile.security = security
      profile.highPerformance = true
      XCTAssertFalse(profile.usesMacMedia)
    }
  }

  func testLegacyPasswordAndCAAreMigratedTogether() async throws {
    let suite = "ProfileMigration." + UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ProfileStore(suiteName: suite)
    let id = UUID()
    let anchor = Data("fixture CA".utf8)
    let original: [[String: String]] = [
      [
        "id": id.uuidString, "host": "fixture.invalid", "security": "tls",
        "caPEM": anchor.base64EncodedString(),
      ]
    ]
    let encoded = try JSONSerialization.data(withJSONObject: original)
    defaults.set(encoded, forKey: "remote.computers")
    let account: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "io.github.michaelhenkel.weitweg.credentials",
      kSecAttrAccount as String: id.uuidString,
    ]
    defer { SecItemDelete(account as CFDictionary) }
    var legacy = account
    legacy[kSecValueData as String] = Data("fixture password".utf8)
    XCTAssertEqual(SecItemAdd(legacy as CFDictionary, nil), errSecSuccess)
    let loaded = try await store.load()
    let profile = try XCTUnwrap(loaded.first)
    XCTAssertEqual(profile.id, id)
    XCTAssertEqual(profile.port, 5900)
    XCTAssertEqual(profile.caPEM, anchor)
    let password = try await store.password(for: profile)
    XCTAssertEqual(password, "fixture password")
    let metadata = try XCTUnwrap(defaults.data(forKey: "remote.computers"))
    XCTAssertTrue(try JSONDecoder().decode([ComputerProfile].self, from: metadata)[0].caPEM.isEmpty)
    let reopened = try await ProfileStore(suiteName: suite).load()
    XCTAssertEqual(reopened, loaded)
    try await store.saveTrustedKey("fixture A", for: profile)
    try await store.saveTrustedKey("fixture A", for: profile)
    do {
      try await store.saveTrustedKey("fixture B", for: profile)
      XCTFail("A changed identity was accepted")
    } catch StoreError.identityChanged {}
    try await store.remove(profile)
    let pin = try await store.trustedKey(for: profile)
    XCTAssertNil(pin)
  }
}

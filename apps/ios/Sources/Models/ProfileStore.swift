import Foundation
import Security

enum StoreError: Error, Equatable {
  case keychain(OSStatus)
  case identityChanged
  case invalidData
}

actor ProfileStore {
  static let shared = ProfileStore()
  /// Older versions stored the UTF-8 password alone at the same Keychain account.
  private struct Access: Codable {
    let password: String
    let certificate: Data
    static let marker = Data([0xff, 0x57, 0x01])
  }
  private let defaults: UserDefaults
  private var observers: [UUID: AsyncStream<[ComputerProfile]>.Continuation] = [:]
  init(suiteName: String? = nil) {
    defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
  }

  private let metadataKey = "remote.computers"
  private let service = "io.github.michaelhenkel.weitweg.credentials"

  func load() throws -> [ComputerProfile] {
    guard let data = defaults.data(forKey: metadataKey) else { return [] }
    let decoded: [ComputerProfile]
    do { decoded = try JSONDecoder().decode([ComputerProfile].self, from: data) } catch {
      throw StoreError.invalidData
    }
    var profiles = decoded
    for index in profiles.indices
    where profiles[index].security != .apple || !profiles[index].caPEM.isEmpty {
      let profile = profiles[index]
      let access = try access(for: profile)
      if !profile.caPEM.isEmpty {
        // Migrate the original defaults record before erasing its anchor.
        try writeAccess(access, for: profile)
      }
      profiles[index].caPEM = access.certificate
    }
    if decoded.contains(where: { !$0.caPEM.isEmpty }) {
      defaults.set(try metadata(profiles), forKey: metadataKey)
    }
    return profiles
  }
  func updates() throws -> AsyncStream<[ComputerProfile]> {
    let current = try load()
    let (stream, observer) = AsyncStream<[ComputerProfile]>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    observers[id] = observer
    observer.yield(current)
    observer.onTermination = { [weak self] _ in Task { await self?.unsubscribe(id) } }
    return stream
  }
  private func unsubscribe(_ id: UUID) { observers.removeValue(forKey: id) }
  func save(_ profile: ComputerProfile, password: String) throws {
    var profiles = try load()
    if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
      profiles[index] = profile
    } else {
      profiles.append(profile)
    }
    let encoded = try metadata(profiles)
    try writeAccess(Access(password: password, certificate: profile.caPEM), for: profile)
    defaults.set(encoded, forKey: metadataKey)
    for observer in observers.values { observer.yield(profiles) }
  }

  private func metadata(_ profiles: [ComputerProfile]) throws -> Data {
    try JSONEncoder().encode(
      profiles.map { profile in
        var record = profile
        record.caPEM = Data()
        return record
      })
  }

  func password(for profile: ComputerProfile) throws -> String { try access(for: profile).password }

  /// A missing Keychain record is different from an intentionally empty password.
  func connectionAccess(for profile: ComputerProfile, restoring: Bool) throws -> (
    password: String, trustedKey: String?
  ) {
    let access = try access(for: profile, required: restoring)
    let trustedKey = try trustedKey(for: profile)
    if restoring && profile.security == .apple && trustedKey == nil {
      throw StoreError.keychain(errSecItemNotFound)
    }
    return (access.password, trustedKey)
  }

  private func access(for profile: ComputerProfile, required: Bool = false) throws -> Access {
    var query = query(for: profile)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound && !required {
      return Access(password: "", certificate: profile.caPEM)
    }
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
    guard let data = result as? Data else { throw StoreError.invalidData }
    if data.starts(with: Access.marker) {
      return try PropertyListDecoder().decode(
        Access.self, from: data.dropFirst(Access.marker.count))
    }
    guard let legacy = String(data: data, encoding: .utf8) else { throw StoreError.invalidData }
    return Access(password: legacy, certificate: profile.caPEM)
  }
  func trustedKey(for profile: ComputerProfile) throws -> String? {
    var query = query(for: profile)
    query[kSecAttrAccount as String] = profile.id.uuidString + ".identity"
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
    guard let data = result as? Data,
      let value = String(data: data, encoding: .utf8)
    else { throw StoreError.invalidData }
    return value
  }
  func saveTrustedKey(_ fingerprint: String, for profile: ComputerProfile) throws {
    var item = query(for: profile)
    item[kSecAttrAccount as String] = profile.id.uuidString + ".identity"
    item[kSecValueData as String] = Data(fingerprint.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem {
      guard try trustedKey(for: profile) == fingerprint else { throw StoreError.identityChanged }
      return
    }
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
  }
  private func writeAccess(_ access: Access, for profile: ComputerProfile) throws {
    let data = Access.marker + (try PropertyListEncoder().encode(access))
    let query = query(for: profile)
    let values = [kSecValueData as String: data]
    let update = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if update == errSecSuccess { return }
    guard update == errSecItemNotFound else { throw StoreError.keychain(update) }
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
  }
  func remove(_ profile: ComputerProfile) throws {
    let remaining = try load().filter { $0.id != profile.id }
    let status = SecItemDelete(query(for: profile) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else {
      throw StoreError.keychain(status)
    }
    var identity = query(for: profile)
    identity[kSecAttrAccount as String] = profile.id.uuidString + ".identity"
    let identityStatus = SecItemDelete(identity as CFDictionary)
    guard identityStatus == errSecSuccess || identityStatus == errSecItemNotFound else {
      throw StoreError.keychain(identityStatus)
    }
    defaults.set(try metadata(remaining), forKey: metadataKey)
    for observer in observers.values { observer.yield(remaining) }
  }
  private func query(for profile: ComputerProfile) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: profile.id.uuidString,
    ]
  }
}

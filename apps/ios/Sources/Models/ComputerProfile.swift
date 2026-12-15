import Foundation
import Security

enum SavedSecurity: String, Codable, CaseIterable {
  case apple, veNCrypt, tls
  var label: String {
    switch self {
    case .apple: "Mac Screen Sharing"
    case .veNCrypt: "VNC with VeNCrypt"
    case .tls: "VNC with TLS"
    }
  }
  var connectionSecurity: Security {
    switch self {
    case .apple: .apple
    case .veNCrypt: .veNCrypt
    case .tls: .tls
    }
  }
}

struct ComputerProfile: Codable, Identifiable, Hashable {
  var id = UUID()
  var name: String
  var host: String
  var port: UInt16 = 5900
  var username = ""
  var security: SavedSecurity = .apple
  var caPEM = Data()
  var highPerformance: Bool?
  var usesMacMedia: Bool { security == .apple && highPerformance != false }
  var reducedColor: Bool?
  var pixelFormat: PixelFormat { reducedColor == true ? .rgb565 : .rgb888 }
}

enum StoreError: Error, LocalizedError {
  case keychain(OSStatus)
  case invalidData
  var errorDescription: String? {
    switch self {
    case .keychain: "The password could not be saved securely."
    case .invalidData: "The saved computer could not be read."
    }
  }
}

actor ProfileStore {
  static let shared = ProfileStore()
  private let defaults: UserDefaults
  private var observers: [UUID: AsyncStream<[ComputerProfile]>.Continuation] = [:]
  init(suiteName: String? = nil) {
    defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
  }

  private let metadataKey = "remote.computers"
  private let service = "com.communicator.remote.credentials"

  func load() throws -> [ComputerProfile] {
    guard let data = defaults.data(forKey: metadataKey) else { return [] }
    return try JSONDecoder().decode([ComputerProfile].self, from: data)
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
  func upsert(_ profile: ComputerProfile) throws {
    var current = try load()
    if let index = current.firstIndex(where: { $0.id == profile.id }) {
      current[index] = profile
    } else {
      current.append(profile)
    }
    try save(current)
  }
  private func save(_ profiles: [ComputerProfile]) throws {
    defaults.set(try JSONEncoder().encode(profiles), forKey: metadataKey)
    for observer in observers.values { observer.yield(profiles) }
  }
  func password(for profile: ComputerProfile) throws -> String {
    var query = query(for: profile)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return "" }
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
    guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
      throw StoreError.invalidData
    }
    return password
  }
  func trustedKey(for profile: ComputerProfile) throws -> String? {
    var query = query(for: profile)
    query[kSecAttrAccount as String] = profile.id.uuidString + ".identity"
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data,
      let value = String(data: data, encoding: .utf8)
    else { throw StoreError.keychain(status) }
    return value
  }
  func saveTrustedKey(_ fingerprint: String, for profile: ComputerProfile) throws {
    var item = query(for: profile)
    item[kSecAttrAccount as String] = profile.id.uuidString + ".identity"
    item[kSecValueData as String] = Data(fingerprint.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw StoreError.keychain(status) }
  }
  func savePassword(_ password: String, for profile: ComputerProfile) throws {
    let query = query(for: profile)
    let values = [kSecValueData as String: Data(password.utf8)]
    let update = SecItemUpdate(query as CFDictionary, values as CFDictionary)
    if update == errSecSuccess { return }
    guard update == errSecItemNotFound else { throw StoreError.keychain(update) }
    var item = query
    item[kSecValueData as String] = Data(password.utf8)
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
    try save(remaining)
  }
  private func query(for profile: ComputerProfile) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
      kSecAttrAccount as String: profile.id.uuidString,
    ]
  }
}

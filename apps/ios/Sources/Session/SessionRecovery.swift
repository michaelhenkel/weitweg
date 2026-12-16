import Foundation

/// Window identifiers survive process termination and are discarded with the window.
struct SessionBookmarks {
  var defaults: UserDefaults = .standard

  subscript(window: String) -> Data? {
    get { defaults.data(forKey: "remote.desktop." + window) }
    nonmutating set { defaults.set(newValue, forKey: "remote.desktop." + window) }
  }

  func remove(window: String) {
    self[window] = nil
  }
}

/// One window's last presented desktop. Resolve it only against saved computers.
struct SessionBookmark: Codable, Equatable {
  private let computer: UUID
  private let security: SavedSecurity
  private let highPerformance: Bool

  init(_ profile: ComputerProfile) {
    computer = profile.id
    security = profile.security
    highPerformance = profile.usesMacMedia
  }

  var data: Data? { try? PropertyListEncoder().encode(self) }

  static func resolve(_ data: Data, in profiles: [ComputerProfile]) -> ComputerProfile? {
    guard let saved = try? PropertyListDecoder().decode(Self.self, from: data),
      var profile = profiles.first(where: { $0.id == saved.computer }),
      profile.security == saved.security
    else { return nil }
    // "Use Standard mode" applies to this session without changing the saved default.
    if profile.usesMacMedia && !saved.highPerformance { profile.highPerformance = false }
    guard profile.usesMacMedia == saved.highPerformance else { return nil }
    return profile
  }
}

/// High Performance has one stream per Mac. A cancelled viewer still owns
/// its slot until its Rust control socket has closed.
@MainActor
final class SessionConnections {
  private struct Attempt {
    let id: UUID
    let task: Task<Void, Never>
  }

  private var viewers: [UUID: Attempt] = [:]

  func start(
    for profile: ComputerProfile, operation: @escaping @MainActor () async -> Void
  ) -> Task<Void, Never>? {
    guard profile.usesMacMedia else { return Task { await operation() } }
    let computer = profile.id
    let previous = viewers[computer]?.task
    if let previous, !previous.isCancelled { return nil }
    let id = UUID()
    let task = Task {
      await previous?.value
      if !Task.isCancelled { await operation() }
      if viewers[computer]?.id == id { viewers[computer] = nil }
    }
    viewers[computer] = Attempt(id: id, task: task)
    return task
  }
}

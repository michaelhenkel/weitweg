import CoreGraphics
import Foundation
import Observation

enum DesktopTouchMode: String {
  case trackpad, direct
}

@MainActor @Observable
final class SessionPreferences {
  private enum Key {
    static let mute = "remote.muteAudio"
    static let zoom = "remote.displayZoom"
    static let touchMode = "remote.desktopTouchMode"
    static let lastDisplay = "remote.lastDisplayMode"
    static let fps = "remote.showFPS"
    static let sharesClipboard = "remote.sharesClipboard"
    static let seenClipboard = "remote.seenClipboard"
  }
  private let defaults: UserDefaults
  var touchMode: DesktopTouchMode {
    didSet { defaults.set(touchMode.rawValue, forKey: Key.touchMode) }
  }
  var audioMuted: Bool { didSet { defaults.set(audioMuted, forKey: Key.mute) } }
  var zoom: CGFloat { didSet { defaults.set(zoom, forKey: Key.zoom) } }
  var showFPS: Bool { didSet { defaults.set(showFPS, forKey: Key.fps) } }
  var sharesClipboard: Bool {
    didSet { defaults.set(sharesClipboard, forKey: Key.sharesClipboard) }
  }
  /// The change count of the phone's clipboard, never its contents.
  var seenClipboard: Int? { didSet { defaults.set(seenClipboard, forKey: Key.seenClipboard) } }

  /// Remember accepted backing densities for the most recently connected Mac.
  /// A cold launch can then request a known mode in the initial handshake.
  private struct DisplayRecord: Codable {
    let profile: UUID
    let history: DesktopModeHistory
  }
  private var displayRecord: DisplayRecord?
  func history(for profile: UUID) -> DesktopModeHistory {
    guard let record = displayRecord, record.profile == profile else { return DesktopModeHistory() }
    return record.history
  }
  func rememberCreationMismatch(_ mode: DesktopMode, for profile: UUID) {
    var history = history(for: profile)
    history.rejectedAtCreation = mode
    save(history, for: profile)
  }
  private func save(_ history: DesktopModeHistory, for profile: UUID) {
    if displayRecord?.profile == profile, displayRecord?.history == history { return }
    let record = DisplayRecord(profile: profile, history: history)
    guard let data = try? PropertyListEncoder().encode(record) else { return }
    displayRecord = record
    defaults.set(data, forKey: Key.lastDisplay)
  }

  init(defaults: UserDefaults) {
    self.defaults = defaults
    if let data = defaults.data(forKey: Key.lastDisplay), data.count <= 16_384,
      let record = try? PropertyListDecoder().decode(DisplayRecord.self, from: data)
    {
      displayRecord = record
    }
    touchMode =
      defaults.string(forKey: Key.touchMode).flatMap(DesktopTouchMode.init(rawValue:)) ?? .trackpad
    audioMuted = defaults.bool(forKey: Key.mute)
    let stored = CGFloat(defaults.double(forKey: Key.zoom))
    zoom = DesktopPane.supportedZoom.contains(stored) ? stored : 1
    showFPS = FrameRate.isSupported && defaults.bool(forKey: Key.fps)
    sharesClipboard = defaults.object(forKey: Key.sharesClipboard) as? Bool ?? true
    seenClipboard = defaults.object(forKey: Key.seenClipboard) as? Int
  }
}

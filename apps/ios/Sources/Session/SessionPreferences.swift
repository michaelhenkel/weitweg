import CoreGraphics
import Foundation
import Observation

enum DesktopTouchMode: String {
  case trackpad, direct
}

extension DisplaySource {
  private static let storedMain = "main"
  private static let storedAll = "all"

  /// Nothing is stored for the default. A display has its place and its size.
  init(stored: String?) {
    let numbers = stored?.split(separator: " ").compactMap { UInt16($0) } ?? []
    switch stored {
    case Self.storedMain: self = .main
    case Self.storedAll: self = .all
    case _? where numbers.count == 4:
      self = .display(
        area: DesktopArea(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]))
    default: self = .virtual
    }
  }

  var stored: String? {
    switch self {
    case .virtual: nil
    case .main: Self.storedMain
    case .display(let area): "\(area.x) \(area.y) \(area.width) \(area.height)"
    case .all: Self.storedAll
    }
  }

  /// A Mac sends High Performance video only of a display it creates or of its
  /// main display.
  var hasVideo: Bool { self == .virtual || self == .main }
}

@MainActor @Observable
final class SessionPreferences {
  private enum Key {
    static let mute = "remote.muteAudio"
    static let zoom = "remote.displayZoom"
    static let touchMode = "remote.desktopTouchMode"
    static let lastDisplay = "remote.lastDisplayMode"
    static let hdr = "remote.hdr"
    static let pictureInPicture = "remote.pictureInPicture"
    static let displaySources = "remote.displaySources"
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
  var hdr: Bool { didSet { defaults.set(hdr, forKey: Key.hdr) } }
  var pictureInPicture: Bool {
    didSet { defaults.set(pictureInPicture, forKey: Key.pictureInPicture) }
  }
  /// Computers that show one of their own displays, by profile.
  private var displaySources: [String: String] {
    didSet { defaults.set(displaySources, forKey: Key.displaySources) }
  }
  func displaySource(for profile: UUID) -> DisplaySource {
    DisplaySource(stored: displaySources[profile.uuidString])
  }
  func setDisplaySource(_ source: DisplaySource, for profile: UUID) {
    displaySources[profile.uuidString] = source.stored
  }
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
    hdr = defaults.bool(forKey: Key.hdr)
    pictureInPicture = defaults.bool(forKey: Key.pictureInPicture)
    displaySources = defaults.dictionary(forKey: Key.displaySources) as? [String: String] ?? [:]
    showFPS = FrameRate.isSupported && defaults.bool(forKey: Key.fps)
    sharesClipboard = defaults.object(forKey: Key.sharesClipboard) as? Bool ?? true
    seenClipboard = defaults.object(forKey: Key.seenClipboard) as? Int
  }
}

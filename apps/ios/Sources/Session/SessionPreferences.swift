import CoreGraphics
import Foundation
import Observation

@MainActor @Observable
final class SessionPreferences {
  private enum Key {
    static let mute = "remote.muteAudio"
    static let zoom = "remote.displayZoom"
    static let touchMode = "remote.desktopTouchMode"
    static let fps = "remote.showFPS"
  }
  private let defaults: UserDefaults
  var touchMode: DesktopTouchMode? {
    didSet { defaults.set(touchMode?.rawValue, forKey: Key.touchMode) }
  }
  var audioMuted: Bool { didSet { defaults.set(audioMuted, forKey: Key.mute) } }
  var zoom: CGFloat { didSet { defaults.set(zoom, forKey: Key.zoom) } }
  var showFPS: Bool { didSet { defaults.set(showFPS, forKey: Key.fps) } }

  init(defaults: UserDefaults) {
    self.defaults = defaults
    touchMode = defaults.string(forKey: Key.touchMode).flatMap(DesktopTouchMode.init(rawValue:))
    audioMuted = defaults.bool(forKey: Key.mute)
    let stored = CGFloat(defaults.double(forKey: Key.zoom))
    zoom = DesktopPane.supportedZoom.contains(stored) ? stored : 1
    showFPS = FrameRate.isSupported && defaults.bool(forKey: Key.fps)
  }
}

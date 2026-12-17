import Foundation

enum DesktopModifier: String, CaseIterable {
  case control, option, command

  /// X11 Control, Alt and Super. The core translates Alt for a Mac.
  var keysym: UInt32 {
    switch self {
    case .control: 0xffe3
    case .option: 0xffe9
    case .command: 0xffeb
    }
  }

  var label: LocalizedStringResource {
    switch self {
    case .control: "Control"
    case .option: "Option"
    case .command: "Command"
    }
  }
}

/// Modifiers tapped on screen apply to the next key or click, or until unlocked
/// after a double tap. They stay on this device between keys, so a lost
/// connection cannot leave one pressed on the Mac.
struct ModifierLatch {
  private static let doubleTap: TimeInterval = 0.4
  private(set) var modifiers: [DesktopModifier] = []
  private(set) var locked: Set<DesktopModifier> = []
  private var lastTap: (modifier: DesktopModifier, time: TimeInterval)?

  mutating func tap(_ modifier: DesktopModifier, at time: TimeInterval) {
    let repeated = lastTap.map { $0.modifier == modifier && time - $0.time < Self.doubleTap }
    lastTap = (modifier, time)
    if !modifiers.contains(modifier) {
      modifiers.append(modifier)
    } else if repeated == true, !locked.contains(modifier) {
      locked.insert(modifier)
    } else {
      modifiers.removeAll { $0 == modifier }
      locked.remove(modifier)
    }
  }

  mutating func lock(_ modifier: DesktopModifier) {
    if !modifiers.contains(modifier) { modifiers.append(modifier) }
    locked.insert(modifier)
  }

  mutating func clear() {
    modifiers = []
    locked = []
  }

  private mutating func used() { modifiers.removeAll { !locked.contains($0) } }

  mutating func apply(to commands: [Command]) -> [Command] {
    let held = modifiers.map(\.keysym)
    used()
    return held.map { .key(keysym: $0, pressed: true) } + commands
      + held.reversed().map { .key(keysym: $0, pressed: false) }
  }

  /// Dictation and suggestions insert whole words. Holding Command for those
  /// would run one shortcut per letter, so only a single character combines.
  mutating func apply(toText text: String) -> [Command] {
    guard text.count == 1 else {
      used()
      return [.insertText(text: text)]
    }
    return apply(to: [.insertText(text: text)])
  }
}

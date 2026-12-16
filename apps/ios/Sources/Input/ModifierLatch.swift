enum DesktopModifier: String, CaseIterable {
  case option, command

  var keysym: UInt32 {
    switch self {
    case .option: 0xffe9
    case .command: 0xffe7
    }
  }
}

/// Modifiers tapped on screen apply to the next key or click. They stay on this
/// device until then, so a lost connection cannot leave one pressed on the Mac.
struct ModifierLatch {
  private(set) var modifiers: [DesktopModifier] = []

  mutating func toggle(_ modifier: DesktopModifier) {
    if let index = modifiers.firstIndex(of: modifier) {
      modifiers.remove(at: index)
    } else {
      modifiers.append(modifier)
    }
  }

  mutating func clear() { modifiers = [] }

  mutating func apply(to commands: [Command]) -> [Command] {
    let held = modifiers.map(\.keysym)
    clear()
    return held.map { .key(keysym: $0, pressed: true) } + commands
      + held.reversed().map { .key(keysym: $0, pressed: false) }
  }

  /// Dictation and suggestions insert whole words. Holding Command for those
  /// would run one shortcut per letter, so only a single character combines.
  mutating func apply(toText text: String) -> [Command] {
    if text.count != 1 { clear() }
    return apply(to: [.insertText(text: text)])
  }
}

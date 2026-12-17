import UIKit

class RemoteKeyResponder: UIView {
  weak var session: SessionModel?
  override var canBecomeFirstResponder: Bool { true }
  /// Three fingers control the Mac here, not iOS undo and copy.
  override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
  private var pressedKeys: [UIKeyboardHIDUsage: UInt32] = [:]
  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    guard session?.controlsVisible == false else {
      super.pressesBegan(presses, with: event)
      return
    }
    for press in presses {
      guard let key = press.key, let symbol = KeyMap.keysym(key) else { continue }
      pressedKeys[key.keyCode] = symbol
      if key.modifierFlags.contains(.command) {
        session?.prepareClipboard(forCommand: key.charactersIgnoringModifiers)
      }
      session?.send(.key(keysym: symbol, pressed: true))
    }
  }
  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if session?.controlsVisible == true { super.pressesEnded(presses, with: event) }
    for press in presses {
      if let key = press.key, let symbol = pressedKeys.removeValue(forKey: key.keyCode) {
        session?.send(.key(keysym: symbol, pressed: false))
      }
    }
  }
  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    pressesEnded(presses, with: event)
  }
  func releasePressedKeys() {
    session?.send(.releaseInput)
    session?.modifiers.clear()
    pressedKeys.removeAll()
  }
  override func resignFirstResponder() -> Bool {
    releasePressedKeys()
    return super.resignFirstResponder()
  }
}

@MainActor
final class DesktopKeyboard: RemoteKeyResponder, UIKeyInput, UITextInputTraits {
  var typed: (() -> Void)?
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
  override func layoutSubviews() {
    super.layoutSubviews()
    superview?.setNeedsLayout()
  }
  var hasText: Bool { true }
  var autocorrectionType: UITextAutocorrectionType = .no
  var autocapitalizationType: UITextAutocapitalizationType = .none
  var spellCheckingType: UITextSpellCheckingType = .no
  var smartQuotesType: UITextSmartQuotesType = .no
  var smartDashesType: UITextSmartDashesType = .no

  func insertText(_ text: String) {
    guard session?.controlsVisible == false else { return }
    typed?()
    session?.type(text)
  }
  func deleteBackward() {
    guard session?.controlsVisible == false else { return }
    typed?()
    session?.sendKeystroke(0xff08)
  }
}

@MainActor enum KeyMap {
  static func keysym(_ key: UIKey) -> UInt32? {
    keysym(code: key.keyCode, characters: key.charactersIgnoringModifiers)
  }
  static func keysym(code: UIKeyboardHIDUsage, characters: String) -> UInt32? {
    switch code {
    case .keyboardLeftGUI: return DesktopModifier.command.keysym
    case .keyboardRightGUI: return 0xffec
    case .keyboardLeftAlt: return DesktopModifier.option.keysym
    case .keyboardRightAlt: return 0xffea
    case .keyboardLeftControl: return DesktopModifier.control.keysym
    case .keyboardRightControl: return 0xffe4
    case .keyboardLeftShift: return 0xffe1
    case .keyboardRightShift: return 0xffe2
    case .keyboardReturnOrEnter: return 0xff0d
    case .keyboardEscape: return 0xff1b
    case .keyboardDeleteOrBackspace: return 0xff08
    case .keyboardTab: return 0xff09
    case .keyboardUpArrow: return DesktopArrow.up.keysym
    case .keyboardDownArrow: return DesktopArrow.down.keysym
    case .keyboardLeftArrow: return DesktopArrow.left.keysym
    case .keyboardRightArrow: return DesktopArrow.right.keysym
    case .keyboardHome: return 0xff50
    case .keyboardEnd: return 0xff57
    case .keyboardPageUp: return 0xff55
    case .keyboardPageDown: return 0xff56
    case .keyboardDeleteForward: return 0xffff
    case _
    where (UIKeyboardHIDUsage.keyboardF1.rawValue...UIKeyboardHIDUsage.keyboardF12.rawValue)
      .contains(code.rawValue):
      return 0xffbe + UInt32(code.rawValue - UIKeyboardHIDUsage.keyboardF1.rawValue)
    case _
    where (UIKeyboardHIDUsage.keypad1.rawValue...UIKeyboardHIDUsage.keypad9.rawValue).contains(
      code.rawValue):
      return 0xffb1 + UInt32(code.rawValue - UIKeyboardHIDUsage.keypad1.rawValue)
    case .keypad0: return 0xffb0
    case .keypadEnter: return 0xff8d
    case .keypadSlash: return 0xffaf
    case .keypadAsterisk: return 0xffaa
    case .keypadHyphen: return 0xffad
    case .keypadPlus: return 0xffab
    case .keypadPeriod: return 0xffae
    case .keypadEqualSign: return 0xffbd
    case .keypadNumLock: return 0xff7f
    default:
      guard characters.unicodeScalars.count == 1, let scalar = characters.unicodeScalars.first,
        !CharacterSet.controlCharacters.contains(scalar)
      else { return nil }
      return scalar.value <= 255 ? scalar.value : 0x0100_0000 | scalar.value
    }
  }
}

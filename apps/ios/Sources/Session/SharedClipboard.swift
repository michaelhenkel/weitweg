import UIKit
import UniformTypeIdentifiers

/// Decides whether the phone or the Mac holds the newer copy. The phone's change
/// count identifies its copies without reading them, because iOS asks the user
/// before an app reads what another app copied.
struct ClipboardOrder {
  /// The latest text from the Mac, or text that this phone sent to it.
  private(set) var remote = ""
  /// The phone's copy that the Mac already has or has replaced.
  private(set) var seen: Int?
  private var current = false
  private var hidden: Int?
  /// The phone's copy that a Mac copy may still replace when the app returns.
  private var replaceable: Int?

  init(seen: Int?) { self.seen = seen }

  /// Returns whether the text should go to the phone's clipboard now. The first
  /// report of a connection shows what the Mac already had. It must not replace
  /// something the user copied on the phone in the meantime.
  mutating func received(_ text: String, phone count: Int, visible: Bool) -> Bool {
    let first = !current
    current = true
    guard text != remote else { return false }
    remote = text
    replaceable = nil
    guard !text.isEmpty else { return false }
    if visible, !first { return true }
    replaceable = first ? seen : hidden
    return visible && returned(phone: count)
  }

  /// Returns whether the Mac's copy that arrived while hidden is still the newest.
  mutating func returned(phone count: Int) -> Bool {
    defer { replaceable = nil }
    return replaceable == count
  }

  mutating func hid(phone count: Int) { hidden = count }
  mutating func connected() { current = false }
  mutating func disconnected() {
    remote = ""
    current = false
    replaceable = nil
  }

  func isNewOnPhone(_ count: Int) -> Bool { count != seen }
  mutating func markSeen(_ count: Int) { seen = count }
  mutating func sent(_ text: String, phone count: Int) {
    remote = text
    seen = count
  }
}

extension SessionModel {
  private var sharing: Bool { sharesClipboard && profile?.security == .apple }

  func receiveClipboard(_ text: String) {
    let count = UIPasteboard.general.changeCount
    let newest = clipboard.received(text, phone: count, visible: viewerVisible)
    if newest, sharing { copyRemoteText() }
  }

  func clipboardVisibilityChanged() {
    let count = UIPasteboard.general.changeCount
    if !viewerVisible {
      clipboard.hid(phone: count)
    } else if clipboard.returned(phone: count), sharing {
      copyRemoteText()
    }
  }

  /// Universal Clipboard would send the text straight back to the Mac.
  func copyRemoteText() {
    let board = UIPasteboard.general
    board.setItems(
      [[UTType.utf8PlainText.identifier: clipboard.remote]], options: [.localOnly: true])
    clipboard.markSeen(board.changeCount)
  }

  func paste(_ text: String) {
    send(.clipboard(text: text))
    clipboard.sent(text, phone: UIPasteboard.general.changeCount)
  }

  /// Command-V pastes the newest copy from either device, so send the phone's
  /// first. After Command-C or Command-X the newest copy is on the Mac.
  func prepareClipboard(forCommand key: String) {
    guard sharing, status == .connected, viewerVisible else { return }
    let board = UIPasteboard.general
    switch key.lowercased() {
    case "c", "x": clipboard.markSeen(board.changeCount)
    case "v":
      guard clipboard.isNewOnPhone(board.changeCount), board.hasStrings else { return }
      let text = board.string
      clipboard.markSeen(board.changeCount)
      if let text, !text.isEmpty, text != clipboard.remote { paste(text) }
    default: break
    }
  }
}

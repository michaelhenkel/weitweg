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
  /// The phone's copy when the app was last hidden or checked.
  private var hidden: Int?
  /// The phone's copy that a Mac copy may still replace when the app returns.
  private var replaceable: Int?
  /// The phone's copy made in another app during this session.
  private var copiedAway: Int?
  /// Text read from the phone that has not reached the Mac yet.
  private var waiting: (text: String, count: Int)?

  init(seen: Int?) { self.seen = seen }

  /// Returns whether the text should go to the phone's clipboard now. The first
  /// report of a connection shows what the Mac already had. It must not replace
  /// something the user copied on the phone in the meantime.
  mutating func received(_ text: String, phone count: Int, visible: Bool) -> Bool {
    let first = !current
    current = true
    hidden = hidden ?? count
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

  /// Notice a copy made in another app. iOS can report it only after the return.
  mutating func cameBack(phone count: Int) {
    if let hidden, hidden != count, isNewOnPhone(count) { copiedAway = count }
    hidden = count
  }

  /// Returns whether to read this copy now. The Mac must have reported its own
  /// clipboard first. Each copy is read once, because iOS may ask the user.
  mutating func shouldRead(phone count: Int) -> Bool {
    guard current, let copy = copiedAway else { return false }
    copiedAway = nil
    return copy == count && isNewOnPhone(count)
  }

  /// Keep text until the Mac can take it. iOS makes the app inactive while it asks.
  mutating func read(_ text: String, phone count: Int) { waiting = (text, count) }

  /// Returns the text to send, unless the Mac already has it.
  mutating func takeWaiting() -> String? {
    guard let copy = waiting else { return nil }
    waiting = nil
    guard copy.text != remote else {
      markSeen(copy.count)
      return nil
    }
    return copy.text
  }

  /// Another computer must not receive text copied for this one.
  mutating func forgetPhoneCopy() {
    copiedAway = nil
    waiting = nil
  }

  mutating func connected() { current = false }
  mutating func disconnected() {
    remote = ""
    current = false
    replaceable = nil
  }

  func isNewOnPhone(_ count: Int) -> Bool { count != seen }
  mutating func markSeen(_ count: Int) {
    seen = count
    forgetPhoneCopy()
  }
  mutating func sent(_ text: String, phone count: Int) {
    remote = text
    markSeen(count)
  }
}

extension SessionModel {
  private var sharing: Bool { sharesClipboard && profile?.security == .apple }

  func receiveClipboard(_ text: String) {
    let count = UIPasteboard.general.changeCount
    let newest = clipboard.received(text, phone: count, visible: viewerVisible)
    if newest, sharing { copyRemoteText() }
    shareNewCopy()
  }

  func clipboardVisibilityChanged() {
    let count = UIPasteboard.general.changeCount
    guard viewerVisible else {
      clipboard.hid(phone: count)
      return
    }
    clipboard.cameBack(phone: count)
    if clipboard.returned(phone: count), sharing { copyRemoteText() }
    shareNewCopy()
  }

  func phoneClipboardChanged() {
    guard viewerVisible else { return }
    clipboard.cameBack(phone: UIPasteboard.general.changeCount)
    shareNewCopy()
  }

  /// Universal Clipboard would send the text straight back to the Mac.
  func copyRemoteText() {
    let board = UIPasteboard.general
    board.setItems(
      [[UTType.utf8PlainText.identifier: clipboard.remote]], options: [.localOnly: true])
    clipboard.markSeen(board.changeCount)
  }

  /// Text copied in another app goes to the Mac as soon as the user returns, so
  /// that the Mac's own Paste commands find it as well.
  private func shareNewCopy() {
    sendWaitingCopy()
    guard sharing, status == .connected, viewerVisible else { return }
    let count = UIPasteboard.general.changeCount
    guard clipboard.shouldRead(phone: count), UIPasteboard.general.hasStrings else { return }
    let computer = profile?.id
    // Reading waits for the user's answer, so it must not block this thread.
    Task { [weak self] in
      let text = await Task.detached { UIPasteboard.general.string }.value
      guard let self, let text, !text.isEmpty, computer == profile?.id,
        clipboard.isNewOnPhone(count),
        UIPasteboard.general.changeCount == count
      else { return }
      clipboard.read(text, phone: count)
      sendWaitingCopy()
    }
  }

  private func sendWaitingCopy() {
    guard sharing, status == .connected, viewerVisible, let text = clipboard.takeWaiting()
    else { return }
    paste(text)
  }

  func paste(_ text: String) {
    guard viewerVisible, status == .connected, write(.clipboard(text: text)) else { return }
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
      let count = board.changeCount
      guard let text = board.string, !text.isEmpty else {
        // The user declined. Do not ask again for the same copy.
        clipboard.markSeen(count)
        return
      }
      clipboard.read(text, phone: count)
      sendWaitingCopy()
    default: break
    }
  }
}

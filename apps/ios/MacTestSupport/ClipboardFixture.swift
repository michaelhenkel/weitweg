import AppKit
import Foundation

// Start after the phone reports DUO_CLIPBOARD_READY. Both processes take the same UUID.
enum ClipboardFixtureError: Error {
  case missingNonce, busy, unsupportedPasteboard, writeFailed, noReply, restoreFailed
}

func runClipboardFixture() throws {
  guard let argument = CommandLine.arguments.dropFirst().first,
    let nonce = UUID(uuidString: argument)?.uuidString
  else { throw ClipboardFixtureError.missingNonce }
  let board = NSPasteboard.general
  let initial = board.changeCount
  let items = board.pasteboardItems ?? []
  // Promised files, multiple items and concealed or transient data cannot safely be restored.
  // Limit this fixture to an empty clipboard or one text item with restorable representations.
  let formats: Set<NSPasteboard.PasteboardType> = [
    .string, .html, .rtf, .init("NSStringPboardType"),
    .init("com.apple.coredevice.dtpasteboardd.sync"),
  ]
  guard items.count <= 1, items.allSatisfy({ Set($0.types).isSubset(of: formats) })
  else { throw ClipboardFixtureError.unsupportedPasteboard }
  let snapshot = try items.map { original in
    let copy = NSPasteboardItem()
    for type in original.types {
      guard let data = original.data(forType: type), data.count <= 1_048_576,
        copy.setData(data, forType: type)
      else { throw ClipboardFixtureError.unsupportedPasteboard }
    }
    return copy
  }
  guard board.changeCount == initial else { throw ClipboardFixtureError.busy }
  let challenge = "Mac-ä-\(nonce)"
  let reply = "Duo-é-\(nonce)"
  let receipt = "Received-\(nonce)"
  var owned = initial
  func publish(_ text: String) throws {
    guard board.changeCount == owned else { throw ClipboardFixtureError.busy }
    owned = board.clearContents()
    guard board.setString(text, forType: .string) else { throw ClipboardFixtureError.writeFailed }
    owned = board.changeCount
  }
  func restore() throws {
    // An external copy takes precedence, including one made just before cleanup.
    if board.changeCount != owned {
      let revision = board.changeCount
      guard board.string(forType: .string) == reply, board.changeCount == revision else { return }
    }
    board.clearContents()
    guard snapshot.isEmpty || board.writeObjects(snapshot) else {
      throw ClipboardFixtureError.restoreFailed
    }
  }
  do {
    try publish(challenge)
    let deadline = ContinuousClock.now.advanced(by: .seconds(20))
    while board.changeCount == owned, ContinuousClock.now < deadline {
      // NSPasteboard exposes a change count but no general-pasteboard change notification.
      Thread.sleep(forTimeInterval: 0.05)
    }
    let revision = board.changeCount
    guard revision != owned else { throw ClipboardFixtureError.noReply }
    guard board.string(forType: .string) == reply, board.changeCount == revision else {
      throw ClipboardFixtureError.busy
    }
    owned = revision
    try publish(receipt)
    // The operator releases the receipt after XCTest observes it. EOF also restores the clipboard.
    _ = readLine()
  } catch {
    try restore()
    throw error
  }
  try restore()
}

do {
  try runClipboardFixture()
} catch {
  FileHandle.standardError.write(Data("Clipboard fixture: \(error)\n".utf8))
  exit(1)
}

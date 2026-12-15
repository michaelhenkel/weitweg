import CoreGraphics

/// A Mac can announce a new layout before delivering its first matching picture.
struct DesktopResizeNegotiator {
  private enum Pending {
    case announcement(DesktopMode, previous: CGSize)
    case picture(DesktopMode, previous: CGSize)
  }

  private var request: Pending?
  private(set) var confirmed: DesktopMode?
  private(set) var rejected: DesktopMode?

  var pending: DesktopMode? {
    switch request {
    case .announcement(let mode, _), .picture(let mode, _): mode
    case nil: nil
    }
  }
  var previousSize: CGSize? {
    switch request {
    case .announcement(_, let size), .picture(_, let size): size
    case nil: nil
    }
  }
  var awaitsAnnouncement: Bool {
    if case .announcement = request { return true }
    return false
  }

  mutating func request(_ mode: DesktopMode, currentSize: CGSize) {
    request =
      confirmed != nil && mode.pixels == currentSize
      ? .announcement(mode, previous: currentSize) : .picture(mode, previous: currentSize)
  }

  mutating func announce() {
    if case .announcement(let mode, let previous) = request {
      request = .picture(mode, previous: previous)
    }
  }

  mutating func accept(_ mode: DesktopMode) {
    guard !awaitsAnnouncement, pending == mode else { return }
    confirmed = mode
    rejected = nil
    request = nil
  }

  mutating func reject(_ mode: DesktopMode) {
    guard pending == mode else { return }
    rejected = mode
    request = nil
  }

  mutating func clearRejection() { rejected = nil }
  mutating func discardPending() { request = nil }
}

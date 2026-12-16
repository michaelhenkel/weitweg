import CoreGraphics

/// How far the whole desktop slides up so typing stays above the docked keyboard.
/// The pane, the Mac's display and its picture keep their size.
struct DesktopLift: Equatable {
  /// Room around the pointer for the line being typed and its neighbors.
  static let margin: CGFloat = 72

  private(set) var offset: CGFloat = 0
  private var pane = CGSize.zero
  private(set) var visibleHeight: CGFloat = 0
  var hiddenHeight: CGFloat { max(0, pane.height - visibleHeight) }

  /// Bring the pointer into view when the keyboard opens or the pane changes.
  /// A keyboard that only changes height respects a position chosen by hand.
  /// Returns whether the desktop starts from a new position.
  @discardableResult
  mutating func layout(pane: CGSize, visibleHeight: CGFloat, pointer: CGFloat) -> Bool {
    guard pane != self.pane || visibleHeight != self.visibleHeight else { return false }
    let opens = pane != self.pane || hiddenHeight == 0
    let follows = opens || (offset...offset + self.visibleHeight).contains(pointer)
    self.pane = pane
    self.visibleHeight = visibleHeight
    move(to: opens ? 0 : offset)
    if follows { reveal(pointer) }
    return opens
  }

  /// Slide by the shortest distance that shows this height in the pane.
  mutating func reveal(_ y: CGFloat) {
    let margin = min(Self.margin, visibleHeight / 3)
    move(to: min(max(offset, y + margin - visibleHeight), y - margin))
  }

  mutating func pan(by translation: CGFloat) { move(to: offset - translation) }

  private mutating func move(to offset: CGFloat) {
    self.offset = min(max(0, offset), hiddenHeight)
  }
}

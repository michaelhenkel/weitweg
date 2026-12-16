import CoreGraphics

/// A one-finger gesture selects its destination once, even if the finger changes direction.
struct DesktopSwipe {
  enum Destination { case undecided, menu, keyboard, pointer, pan, scroll }
  private static let edgeWidth: CGFloat = 22
  private var origin = CGPoint.zero
  private var edge = Destination.menu
  private var fallback = Destination.scroll
  private var destination = Destination.undecided

  static func isEdge(_ origin: CGPoint, in bounds: CGRect) -> Bool {
    origin.x >= bounds.maxX - edgeWidth
  }

  /// The upper half of the right edge opens the menu and the lower half the
  /// keyboard. Only the visible part counts, so a swipe can hide the keyboard.
  mutating func begin(
    at origin: CGPoint, in bounds: CGRect, visible: CGRect, relative: Bool, magnified: Bool
  ) {
    self.origin = origin
    edge = origin.y < visible.midY ? .menu : .keyboard
    fallback = relative ? .pointer : (magnified ? .pan : .scroll)
    destination = Self.isEdge(origin, in: bounds) ? .undecided : fallback
  }

  mutating func route(to location: CGPoint) -> Destination {
    guard destination == .undecided else { return destination }
    let inward = origin.x - location.x
    let vertical = abs(origin.y - location.y)
    if inward >= Self.edgeWidth && inward > vertical {
      destination = edge
    } else if vertical >= 8 && vertical >= inward {
      destination = fallback
    }
    return destination
  }
}

import CoreGraphics

/// A one-finger gesture selects its destination once, even if the finger changes direction.
struct DesktopSwipe {
  enum Destination { case undecided, menu, pointer, pan, scroll }
  private static let edgeWidth: CGFloat = 22
  private var origin = CGPoint.zero
  private var fallback = Destination.scroll
  private var destination = Destination.undecided

  static func isMenuEdge(_ origin: CGPoint, in bounds: CGRect) -> Bool {
    origin.x >= bounds.maxX - edgeWidth
  }

  mutating func begin(at origin: CGPoint, in bounds: CGRect, relative: Bool, magnified: Bool) {
    self.origin = origin
    fallback = relative ? .pointer : (magnified ? .pan : .scroll)
    destination = Self.isMenuEdge(origin, in: bounds) ? .undecided : fallback
  }

  mutating func route(to location: CGPoint) -> Destination {
    guard destination == .undecided else { return destination }
    let inward = origin.x - location.x
    let vertical = abs(origin.y - location.y)
    if inward >= Self.edgeWidth && inward > vertical {
      destination = .menu
    } else if vertical >= 8 && vertical >= inward {
      destination = fallback
    }
    return destination
  }
}

import CoreGraphics

/// A one-finger gesture selects its destination once, even if the finger changes direction.
struct DesktopSwipe {
  enum Destination { case undecided, menu, keyboard, touchMode, pointer, pan, scroll }

  /// What a swipe inward from each half of a side edge does. A half without an
  /// action keeps its normal input.
  struct EdgeActions {
    var upperLeft: Destination?
    var lowerLeft: Destination?
    var upperRight: Destination? = .menu
    var lowerRight: Destination? = .keyboard

    /// Only the visible part of the surface counts, so a swipe can hide the keyboard.
    func action(at origin: CGPoint, in bounds: CGRect, visible: CGRect) -> Destination? {
      let upper = origin.y < visible.midY
      if origin.x >= bounds.maxX - edgeWidth { return upper ? upperRight : lowerRight }
      if origin.x <= bounds.minX + edgeWidth { return upper ? upperLeft : lowerLeft }
      return nil
    }
  }

  private static let edgeWidth: CGFloat = 22
  private var origin = CGPoint.zero
  private var fromLeft = false
  private var edge: Destination?
  private var fallback = Destination.scroll
  private var destination = Destination.undecided

  mutating func begin(
    at origin: CGPoint, in bounds: CGRect, edge: Destination?, relative: Bool, magnified: Bool
  ) {
    self.origin = origin
    self.edge = edge
    fromLeft = origin.x < bounds.midX
    fallback = relative ? .pointer : (magnified ? .pan : .scroll)
    destination = edge == nil ? fallback : .undecided
  }

  mutating func route(to location: CGPoint) -> Destination {
    guard destination == .undecided, let edge else { return destination }
    let inward = fromLeft ? location.x - origin.x : origin.x - location.x
    let vertical = abs(origin.y - location.y)
    if inward >= Self.edgeWidth && inward > vertical {
      destination = edge
    } else if vertical >= 8 && vertical >= inward {
      destination = fallback
    }
    return destination
  }
}

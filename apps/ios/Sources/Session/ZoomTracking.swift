import CoreGraphics

/// A drag previews a scale locally until the thumb is released.
struct ZoomTracking {
  private(set) var preview: CGFloat?

  func value(saved: CGFloat, within range: ClosedRange<CGFloat>) -> CGFloat {
    min(range.upperBound, max(range.lowerBound, preview ?? saved))
  }
  mutating func begin(at value: CGFloat) { preview = value }
  mutating func move(to value: CGFloat, within range: ClosedRange<CGFloat>) -> Bool {
    guard preview != nil, value.isFinite else { return false }
    preview = min(range.upperBound, max(range.lowerBound, value))
    return true
  }
  mutating func finish(at value: CGFloat, within range: ClosedRange<CGFloat>) -> CGFloat {
    cancel()
    return self.value(saved: value, within: range)
  }
  mutating func cancel() { preview = nil }
}

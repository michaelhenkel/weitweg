import UIKit

final class DesktopPanRecognizer: UIPanGestureRecognizer {
  private(set) var origin = CGPoint.zero
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if let touch = touches.first { origin = touch.location(in: view) }
    super.touchesBegan(touches, with: event)
  }

  /// Navigation can also slide back from the left edge. It must not leave the
  /// desktop while a finger controls it.
  override func shouldBeRequiredToFail(by other: UIGestureRecognizer) -> Bool {
    other is UIPanGestureRecognizer && other.view !== view
  }
}

final class DesktopHoldRecognizer: UILongPressGestureRecognizer {
  private(set) var origin = CGPoint.zero
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    if state == .possible, let touch = touches.first { origin = touch.location(in: view) }
    super.touchesBegan(touches, with: event)
  }
}

/// A stationary hold becomes a context click on release. Crossing the touch
/// tolerance starts one primary drag at the original remote pixel.
struct HeldPointer {
  let start: CGPoint
  let anchor: CGPoint
  private(set) var dragging = false

  mutating func beginDrag(at point: CGPoint) -> Bool {
    guard !dragging, hypot(point.x - start.x, point.y - start.y) >= 3 else { return false }
    dragging = true
    return true
  }
}

/// UIKit creates a text input session only while the remote keyboard is open.
@MainActor
final class DesktopTapRecognizer: UITapGestureRecognizer {
  private(set) var fromMouse = false
  var contactBegan: (() -> Void)?
  #if REMOTE_MEASUREMENT
    private(set) var startTime: TimeInterval = 0
    private(set) var endTime: TimeInterval = 0
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
      endTime = touches.first?.timestamp ?? event.timestamp
      super.touchesEnded(touches, with: event)
    }
  #endif
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    #if REMOTE_MEASUREMENT
      startTime = touches.first?.timestamp ?? event.timestamp
    #endif
    fromMouse = touches.first?.type == .indirectPointer
    contactBegan?()
    super.touchesBegan(touches, with: event)
  }
}

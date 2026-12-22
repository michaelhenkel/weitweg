import CoreGraphics

/// Maps events from the visible picture into the Mac's latest announced framebuffer.
@MainActor
struct RemotePointerTarget {
  let session: SessionModel
  let viewport: Viewport
  let relative: Bool

  var position: CGPoint { session.pointer.position(in: viewport) }
  func point(at location: CGPoint) -> CGPoint {
    relative ? position : viewport.remotePoint(location)
  }

  private func serverPoint(_ point: CGPoint) -> (x: UInt16, y: UInt16)? {
    session.pointer.record(point, in: viewport.remoteSize)
    guard let target = session.pointer.position(in: session.display.remoteSize) else { return nil }
    return (UInt16(target.x.rounded()), UInt16(target.y.rounded()))
  }

  /// Carries a file drag from this device. Other input waits until its drop.
  func hold(_ point: CGPoint, pressed: Bool) {
    guard let target = serverPoint(point) else { return }
    session.send(.pointer(x: target.x, y: target.y, buttons: pressed ? .primaryOnly : .released))
  }

  func move(_ point: CGPoint, buttons: PointerButtons) {
    guard !session.uploads.holdsPointer, let target = serverPoint(point) else { return }
    session.send(.pointer(x: target.x, y: target.y, buttons: buttons))
  }

  func click(_ point: CGPoint, button: PointerButton) {
    if session.uploads.phase == .placing, button == .primary {
      session.uploads.place(at: point, move: hold)
      return
    }
    guard !session.uploads.holdsPointer, let target = serverPoint(point) else { return }
    session.click(x: target.x, y: target.y, button: button)
  }

  func scroll(dx: Int16, dy: Int16, phase: ScrollPhase) {
    guard !session.uploads.holdsPointer, let target = serverPoint(position) else { return }
    session.send(.scroll(x: target.x, y: target.y, deltaX: dx, deltaY: dy, phase: phase))
  }
}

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

  func move(_ point: CGPoint, buttons: PointerButtons) {
    guard let target = serverPoint(point) else { return }
    session.send(.pointer(x: target.x, y: target.y, buttons: buttons))
  }

  func click(_ point: CGPoint, button: PointerButton) {
    guard let target = serverPoint(point) else { return }
    session.send(.click(x: target.x, y: target.y, button: button))
  }

  func scroll(dx: Int16, dy: Int16, phase: ScrollPhase) {
    guard let target = serverPoint(position) else { return }
    session.send(.scroll(x: target.x, y: target.y, deltaX: dx, deltaY: dy, phase: phase))
  }
}

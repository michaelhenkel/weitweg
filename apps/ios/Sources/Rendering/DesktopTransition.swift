import CoreGraphics
import Foundation

/// UIKit rotates the window outside its layer tree. Its presentation bounds
/// carry the progress of the same turn, including a reversal in flight.
struct DesktopRotation {
  let id: UUID
  let start: CGSize
  let destination: CGSize
  let radians: CGFloat

  init?(id: UUID, from start: CGSize, to destination: CGSize, transform: CGAffineTransform) {
    guard start.width > 0, start.height > 0, destination.width > 0, destination.height > 0,
      transform.a < 0 || transform.b != 0
    else { return nil }
    self.id = id
    self.start = start
    self.destination = destination
    radians = atan2(transform.b, transform.a)
  }

  private func remainingAngle(in canvas: CGSize) -> CGFloat {
    let dx = start.width - destination.width
    let dy = start.height - destination.height
    guard dx != 0 || dy != 0 else { return radians }
    let remaining =
      abs(dx) >= abs(dy)
      ? (canvas.width - destination.width) / dx : (canvas.height - destination.height) / dy
    return radians * min(1, max(0, remaining))
  }

  func projection(canvas: CGRect, paneCenter: CGPoint) -> DesktopProjection {
    DesktopProjection(
      clip: destination, angle: start == destination ? 0 : remainingAngle(in: canvas.size),
      offset: CGPoint(x: paneCenter.x - canvas.midX, y: paneCenter.y - canvas.midY))
  }

  /// The drawable includes the area outside the desktop. Keep this padding
  /// outside the fit calculation, even when reversing a turn before a reply.
  func apertures(
    from canvas: CGSize, pane: CGRect, to end: CGRect, source: CGSize, previous: CGSize
  ) -> [CGSize] {
    let angle = remainingAngle(in: canvas)
    let steps = max(1, Int(ceil(abs(angle) * 360 / .pi)))
    let target = min(end.width / source.width, end.height / source.height)
    let prior = min(previous.width / source.width, previous.height / source.height)
    // A retained drawable can contain padding on the other axis. Both
    // drawables must fit at the same scale before the first Metal swap.
    let width = end.width / target
    let height = end.height / target
    let backing: CGSize
    if end.width * source.height > end.height * source.width {
      backing = CGSize(width: width, height: max(height, previous.height / prior))
    } else if end.width * source.height < end.height * source.width {
      backing = CGSize(width: max(width, previous.width / prior), height: height)
    } else {
      backing = CGSize(width: previous.width / prior, height: previous.height / prior)
    }
    return (0...steps).map { tick in
      let progress = CGFloat(tick) / CGFloat(steps)
      func interpolate(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
      let offset = CGPoint(
        x: interpolate(pane.midX - canvas.width / 2, end.midX - destination.width / 2),
        y: interpolate(pane.midY - canvas.height / 2, end.midY - destination.height / 2))
      let physical = DesktopProjection(
        clip: destination, angle: angle * (1 - progress), offset: offset)
      let fit = min(
        interpolate(pane.width, end.width) / source.width,
        interpolate(pane.height, end.height) / source.height)
      let visible = CGSize(width: source.width * fit, height: source.height * fit)
      let scale = physical.scale(for: visible) * fit
      return CGSize(width: backing.width * scale, height: backing.height * scale)
    }
  }
}

/// In the destination coordinate system, all four corners must also fit
/// the physical display. The keyboard or hinge can move the pane off center.
struct DesktopProjection {
  let clip: CGSize
  let angle: CGFloat
  let offset: CGPoint

  func scale(for size: CGSize) -> CGFloat {
    let c = cos(angle)
    let s = sin(angle)
    let width = clip.width - 2 * abs(c * offset.x - s * offset.y)
    let height = clip.height - 2 * abs(s * offset.x + c * offset.y)
    guard width > 0, height > 0 else { return 1 }
    let projectedWidth = abs(c) * size.width + abs(s) * size.height
    let projectedHeight = abs(s) * size.width + abs(c) * size.height
    return min(1, width / projectedWidth, height / projectedHeight)
  }
}

enum DesktopTransition {
  /// The system motion has ended. Keep the outgoing picture exactly where
  /// it was presented and change only opacity when the Mac reflows.
  struct Dissolve {
    let fit: SIMD4<Float>
    let start: TimeInterval
    static let duration: TimeInterval = 0.1

    init?(from previous: Viewport, to destination: CGSize, at time: TimeInterval) {
      guard previous.zoom == 1, previous.displayScale == .retaining,
        previous.remoteSize != destination, previous.presentationScale == 1
      else { return nil }
      fit = DesktopTransition.frame(for: previous, visible: previous.viewSize).rect
      start = time
    }

    func opacity(at time: TimeInterval) -> Float {
      let t = Float(max(0, min(1, (time - start) / Self.duration)))
      return 1 - t * t * (3 - 2 * t)
    }
  }

  struct Frame {
    let layout: Viewport
    let rect: SIMD4<Float>
  }

  /// A destination drawable includes its edge fill. Scale each dimension
  /// of the layer's bounds by that padding. Core Animation's aspect fit then
  /// reduces to min(pane.width / source.width, pane.height / source.height)
  /// even when the limiting dimension changes during a keyboard spring.
  static func aperture(in pane: CGSize, target: CGSize, source: CGSize) -> CGSize {
    let fit = min(target.width / source.width, target.height / source.height)
    return CGSize(
      width: pane.width * target.width / (source.width * fit),
      height: pane.height * target.height / (source.height * fit))
  }

  /// Map exactly one desktop into the drawable centered behind the pane.
  static func frame(
    for viewport: Viewport, visible: CGSize,
    projection: DesktopProjection? = nil
  ) -> Frame {
    let cover = max(
      visible.width / viewport.viewSize.width, visible.height / viewport.viewSize.height)
    let extent = CGSize(
      width: viewport.viewSize.width * cover, height: viewport.viewSize.height * cover)
    var layout = visible == viewport.viewSize ? viewport : viewport.fitted(in: visible)
    if let projection {
      let fitted = viewport.fitted(in: visible)
      let scale = projection.scale(for: fitted.desktopRect.size)
      if scale < 1 { layout = viewport.fitted(in: visible, scale: scale) }
    }
    if layout.drawsFullSource && layout.viewSize == extent {
      return Frame(layout: layout, rect: SIMD4(0, 0, 1, 1))
    }
    let desktop = layout.desktopRect
    let rect = SIMD4(
      Float(0.5 + (desktop.minX - visible.width / 2) / extent.width),
      Float(0.5 + (desktop.minY - visible.height / 2) / extent.height),
      Float(desktop.width / extent.width), Float(desktop.height / extent.height))
    return Frame(layout: layout, rect: rect)
  }
}

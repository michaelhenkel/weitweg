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

/// Move the retained desktop's origin to the destination origin after the
/// system turn. The two layouts share their top left corner. Fit determines
/// the scale throughout, so the menu, Dock and all four corners stay visible.
struct DesktopAlignment {
  let pane: Viewport
  let start: TimeInterval

  private func offset(at time: TimeInterval) -> CGPoint {
    let origin = pane.desktopRect.origin
    // Critically damped motion starts at rest and cannot overshoot. A reply
    // interrupts it at the last presentation, regardless of network timing.
    let phase = 4.5 * max(0, time - start)
    let remaining = (1 + phase) * exp(-phase)
    let offset = CGPoint(x: max(0, origin.x) * remaining, y: max(0, origin.y) * remaining)
    return max(offset.x, offset.y) < 0.1 ? .zero : offset
  }

  func isMoving(at time: TimeInterval) -> Bool {
    offset(at: time) != .zero
  }

  func layout(at time: TimeInterval) -> Viewport {
    pane.placing(at: offset(at: time))
  }
}

/// Expand the first accepted picture from the actual last on-screen bounds.
struct DesktopHandoff {
  let destination: Viewport
  private let origin: CGRect
  private let initialScale: CGFloat
  private let start: TimeInterval
  static let duration: TimeInterval = 0.24

  init?(
    from previous: Viewport, to destination: Viewport,
    oldDensity: CGFloat, newDensity: CGFloat, at time: TimeInterval
  ) {
    guard previous.zoom == 1, previous.displayScale == .retaining,
      destination.drawsFullSource, previous.viewSize == destination.viewSize,
      previous.remoteSize != destination.remoteSize,
      newDensity > 0, oldDensity > 0
    else { return nil }
    self.destination = destination
    self.origin = previous.visibleDesktop
    let fit = min(
      destination.viewSize.width / destination.remoteSize.width,
      destination.viewSize.height / destination.remoteSize.height)
    initialScale = min(1, previous.pointScale * oldDensity / (fit * newDensity))
    start = time
  }

  func layout(at time: TimeInterval) -> Viewport? {
    let fraction = max(0, (time - start) / Self.duration)
    guard fraction < 1 else { return nil }
    let t = CGFloat(fraction * fraction * (3 - 2 * fraction))
    let scale = initialScale + (1 - initialScale) * t
    let bounds = CGRect(origin: .zero, size: destination.viewSize)
    let opening = CGRect(
      x: origin.minX * (1 - t), y: origin.minY * (1 - t),
      width: origin.width + (bounds.width - origin.width) * t,
      height: origin.height + (bounds.height - origin.height) * t)
    return destination.revealing(in: opening, scale: scale)
  }
}

enum DesktopTransition {
  struct Frame {
    let layout: Viewport
    let rect: SIMD4<Float>
  }

  /// Interpolate from the last visible origin using the actual progress of
  /// the reversing pane. No time estimate or stale completion is involved.
  private static func resume(
    from previous: Viewport, in layout: Viewport, to end: CGSize, projection: DesktopProjection?
  ) -> Viewport {
    let pane = layout.viewSize
    let start = previous.viewSize
    let dx = start.width - end.width
    let dy = start.height - end.height
    guard dx != 0 || dy != 0, pane != end else { return layout }
    let remaining = min(
      1,
      max(
        0,
        abs(dx) > abs(dy)
          ? (pane.width - end.width) / dx : (pane.height - end.height) / dy))
    let visible = previous.visibleDesktop
    let opening = CGRect(
      x: visible.minX * remaining, y: visible.minY * remaining,
      width: pane.width - (start.width - visible.width) * remaining,
      height: pane.height - (start.height - visible.height) * remaining)
    let scale = 1 - (1 - previous.presentationScale) * remaining
    let placed = layout.revealing(in: opening, scale: scale)
    guard let projection else { return placed }
    let rect = placed.desktopRect
    let translated = DesktopProjection(
      clip: projection.clip, angle: projection.angle,
      offset: CGPoint(
        x: projection.offset.x + rect.midX - pane.width / 2,
        y: projection.offset.y + rect.midY - pane.height / 2))
    let limit = translated.scale(for: rect.size)
    guard limit < 1 else { return placed }
    let origin = CGPoint(
      x: rect.midX - rect.width * limit / 2, y: rect.midY - rect.height * limit / 2)
    return placed.placing(at: origin, scale: scale * limit)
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
    projection: DesktopProjection? = nil, interrupted: Viewport? = nil
  ) -> Frame {
    let cover = max(
      visible.width / viewport.viewSize.width, visible.height / viewport.viewSize.height)
    let extent = CGSize(
      width: viewport.viewSize.width * cover, height: viewport.viewSize.height * cover)
    var layout = visible == viewport.viewSize ? viewport : viewport.fitted(in: visible)
    if let interrupted, interrupted.remoteSize == layout.remoteSize, viewport.zoom == 1 {
      layout = resume(from: interrupted, in: layout, to: viewport.viewSize, projection: projection)
    } else if let projection {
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

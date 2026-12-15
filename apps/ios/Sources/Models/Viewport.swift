import CoreGraphics

/// A pane in UIKit points. Both framebuffer axes use the same density.
struct DesktopPane: Equatable {
  static let supportedZoom: ClosedRange<CGFloat> = 0.5...5
  // A shorter logical workspace can put macOS authentication fields below the display.
  private static let minimumTypingHeight: CGFloat = 600

  let size: CGSize
  let nativeScale: CGFloat
  private let singleHEVCPicture: Bool
  private let keyboardConstrained: Bool
  init?(
    size: CGSize, nativeScale: CGFloat, singleHEVCPicture: Bool = false,
    keyboardConstrained: Bool = false
  ) {
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
      nativeScale.isFinite, nativeScale > 0
    else { return nil }
    self.singleHEVCPicture = singleHEVCPicture
    self.keyboardConstrained = keyboardConstrained
    self.size = size
    self.nativeScale = nativeScale
  }

  private var maximumDensity: CGFloat {
    let edges = 4096 / max(size.width, size.height)
    guard singleHEVCPicture else { return edges }
    // HEVC level 5.1. Leave room for the even-pixel rounding of both axes.
    return min(edges, sqrt(8_912_896 / ((size.width + 1) * (size.height + 1))))
  }
  private var baseDensity: CGFloat { min(maximumDensity, nativeScale) }
  var zoomRange: ClosedRange<CGFloat> {
    let minimum = max(Self.supportedZoom.lowerBound, baseDensity / maximumDensity)
    let maximum = Self.supportedZoom.upperBound
    guard keyboardConstrained else { return minimum...maximum }
    let typingZoom = size.height * baseDensity / Self.minimumTypingHeight
    return minimum...max(minimum, min(maximum, typingZoom))
  }

  func presentationDensity(at zoom: CGFloat) -> CGFloat {
    baseDensity / min(max(zoomRange.lowerBound, zoom), zoomRange.upperBound)
  }

  func pixels(at zoom: CGFloat) -> CGSize {
    let density = presentationDensity(at: zoom)
    func even(_ points: CGFloat) -> CGFloat { max(2, (points * density / 2).rounded() * 2) }
    return CGSize(width: even(size.width), height: even(size.height))
  }

  func displayMode(at zoom: CGFloat) -> DesktopMode {
    let logical = pixels(at: zoom)
    let backing = DesktopMode(logical: logical, retina: true)
    // Request extra source detail when the virtual desktop is magnified on the panel.
    let retina =
      singleHEVCPicture && nativeScale > presentationDensity(at: zoom)
      && max(backing.pixels.width, backing.pixels.height) <= 4096
      && backing.pixels.width * backing.pixels.height <= 8_912_896
    return DesktopMode(logical: logical, retina: retina)
  }

}

struct DesktopMode: Codable, Equatable {
  let logical: CGSize
  var retina = false
  var backingScale: CGFloat { retina ? 2 : 1 }
  var pixels: CGSize {
    CGSize(width: logical.width * backingScale, height: logical.height * backingScale)
  }
  var command: Command? {
    guard let width = UInt16(exactly: logical.width), width > 0,
      let height = UInt16(exactly: logical.height), height > 0
    else { return nil }
    return retina
      ? .resizeRetina(logicalSize: DesktopSize(width: width, height: height))
      : .resize(width: width, height: height)
  }
}

/// Bounded history of backing densities negotiated for one Mac.
struct DesktopModeHistory: Codable, Equatable {
  private static let capacity = 32
  private var modes: [DesktopMode] = []
  var rejectedAtCreation: DesktopMode?

  var isValid: Bool {
    modes.count <= Self.capacity && modes.allSatisfy { $0.command != nil }
  }

  mutating func record(_ mode: DesktopMode) {
    modes.removeAll { $0.logical == mode.logical }
    if modes.count == Self.capacity { modes.removeFirst() }
    modes.append(mode)
  }

  func preferred(_ requested: DesktopMode, resizingPane: Bool) -> DesktopMode {
    guard requested.retina else { return requested }
    if let known = modes.last(where: { $0.logical == requested.logical }) { return known }
    // Keep the negotiated density through rotations and keyboard contraction.
    // A larger workspace or a new zoom can negotiate Retina again.
    if resizingPane, let active = modes.last, !active.retina {
      let from = active.logical
      let to = requested.logical
      if min(to.width, to.height) <= min(from.width, from.height),
        max(to.width, to.height) <= max(from.width, from.height)
      {
        return DesktopMode(logical: to)
      }
    }
    return requested
  }
}

enum DesktopScale: Equatable {
  case resizing
  case local(CGFloat)
  case matching(pixelsPerPoint: CGFloat)
}

/// One transform for GPU vertices and touch coordinates, including live resize previews.
struct Viewport: Equatable {
  var remoteSize = CGSize(width: 1, height: 1)
  var viewSize = CGSize(width: 1, height: 1)
  private(set) var zoom: CGFloat = 1
  private(set) var center = CGPoint(x: 0.5, y: 0.5)

  private(set) var displayScale = DesktopScale.local(1)

  /// Keep the whole source in the drawable while the compositor fills a changing pane.
  var drawsFullSource: Bool {
    displayScale == .resizing && zoom == 1
  }

  var isMagnified: Bool {
    if case .local(let factor) = displayScale { return factor * zoom > 1 }
    return zoom > 1
  }

  /// UIKit points per remote pixel, identical in both directions.
  var pointScale: CGFloat {
    let fill = max(viewSize.width / remoteSize.width, viewSize.height / remoteSize.height)
    switch displayScale {
    case .resizing: return fill * zoom
    case .local(let factor): return fill * factor * zoom
    case .matching(let density): return max(fill, 1 / density) * zoom
    }
  }

  /// Map a retained drawable into the pane while its replacement is in flight.
  func aspectFilled(to size: CGSize) -> Viewport {
    guard size != viewSize, size.width > 0, size.height > 0 else { return self }
    var copy = self
    if drawsFullSource {
      copy.resize(view: size, remote: remoteSize)
      return copy
    }
    let enlargement = max(size.width / viewSize.width, size.height / viewSize.height)
    let density = zoom / (pointScale * enlargement)
    copy.resize(view: size, remote: remoteSize, displayScale: .matching(pixelsPerPoint: density))
    return copy
  }

  var desktopRect: CGRect {
    let size = CGSize(
      width: remoteSize.width * pointScale, height: remoteSize.height * pointScale)
    return CGRect(
      x: viewSize.width / 2 - center.x * size.width,
      y: viewSize.height / 2 - center.y * size.height,
      width: size.width, height: size.height)
  }

  func remotePoint(_ point: CGPoint) -> CGPoint {
    let rect = desktopRect
    return CGPoint(
      x: min(max((point.x - rect.minX) / pointScale, 0), remoteSize.width - 1),
      y: min(max((point.y - rect.minY) / pointScale, 0), remoteSize.height - 1))
  }

  mutating func fit() {
    zoom = 1
    center = CGPoint(x: 0.5, y: 0.5)
    constrain()
  }

  mutating func magnify(
    by factor: CGFloat, at anchor: CGPoint, movingTo destination: CGPoint? = nil
  ) {
    guard factor.isFinite, factor > 0 else { return }
    let previousScale = pointScale
    let destination = destination ?? anchor
    zoom = min(max(zoom * factor, 1), 8)
    // Keep the same desktop coordinate under the moving midpoint of the fingers.
    let dx =
      (anchor.x - viewSize.width / 2) / previousScale - (destination.x - viewSize.width / 2)
      / pointScale
    let dy =
      (anchor.y - viewSize.height / 2) / previousScale
      - (destination.y - viewSize.height / 2) / pointScale
    center.x += dx / remoteSize.width
    center.y += dy / remoteSize.height
    constrain()
  }

  mutating func pan(by translation: CGPoint) {
    center.x -= translation.x / (remoteSize.width * pointScale)
    center.y -= translation.y / (remoteSize.height * pointScale)
    constrain()
  }

  mutating func resize(view: CGSize, remote: CGSize, displayScale: DesktopScale? = nil) {
    guard view.width > 0, view.height > 0, remote.width > 0, remote.height > 0 else { return }
    if let displayScale { self.displayScale = displayScale }
    viewSize = view
    remoteSize = remote
    constrain()
  }

  private mutating func constrain() {
    let visibleX = min(1, viewSize.width / (remoteSize.width * pointScale)) / 2
    let visibleY = min(1, viewSize.height / (remoteSize.height * pointScale)) / 2
    if drawsFullSource {
      // Keep the menu bar and window controls at their original corner during a reflow.
      center = CGPoint(x: visibleX, y: visibleY)
      return
    }
    center.x = min(max(center.x, visibleX), 1 - visibleX)
    center.y = min(max(center.y, visibleY), 1 - visibleY)
  }
}

/// Preserve the last pointer position across framebuffer changes. On first use,
/// place it in the visible desktop so a relative swipe can start in any direction.
struct DesktopPointer {
  private var unitPosition: CGPoint?

  func position(in viewport: Viewport) -> CGPoint {
    if let stored = position(in: viewport.remoteSize) { return stored }
    return viewport.remotePoint(
      CGPoint(x: viewport.viewSize.width / 2, y: viewport.viewSize.height / 2))
  }

  func position(in size: CGSize) -> CGPoint? {
    unitPosition.map { CGPoint(x: $0.x * (size.width - 1), y: $0.y * (size.height - 1)) }
  }

  mutating func record(_ point: CGPoint, in size: CGSize) {
    unitPosition = CGPoint(
      x: min(max(point.x / max(1, size.width - 1), 0), 1),
      y: min(max(point.y / max(1, size.height - 1), 0), 1))
  }
}

enum CanvasLayout {
  static func regions(in bounds: CGRect, division: CGRect?) -> (desktop: CGRect, trackpad: CGRect?)
  {
    guard let division, bounds.intersects(division) else { return (bounds, nil) }
    let cut = division.intersection(bounds)
    if cut.width > cut.height {
      let top = CGRect(
        x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(0, cut.minY - bounds.minY))
      let bottom = CGRect(
        x: bounds.minX, y: cut.maxY, width: bounds.width, height: max(0, bounds.maxY - cut.maxY))
      return top.isEmpty || bottom.isEmpty ? (bounds, nil) : (top, bottom)
    }
    let leading = CGRect(
      x: bounds.minX, y: bounds.minY, width: max(0, cut.minX - bounds.minX), height: bounds.height)
    let trailing = CGRect(
      x: cut.maxX, y: bounds.minY, width: max(0, bounds.maxX - cut.maxX), height: bounds.height)
    return leading.isEmpty || trailing.isEmpty ? (bounds, nil) : (leading, trailing)
  }
}

import CoreGraphics
import Foundation

/// A pane in UIKit points. Both framebuffer axes use the same density.
struct DesktopPane: Equatable {
  static let supportedZoom: ClosedRange<CGFloat> = 0.5...5
  /// macOS draws no Retina desktop below this size. It substitutes another
  /// layout at 1×.
  private static let minimumRetina = CGSize(width: 800, height: 600)

  let size: CGSize
  let nativeScale: CGFloat
  /// The screen of this pane can show colors brighter than white.
  let showsHDR: Bool
  private let singleHEVCPicture: Bool
  init?(
    size: CGSize, nativeScale: CGFloat, singleHEVCPicture: Bool = false, showsHDR: Bool = false
  ) {
    guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
      nativeScale.isFinite, nativeScale > 0
    else { return nil }
    self.singleHEVCPicture = singleHEVCPicture
    self.size = size
    self.nativeScale = nativeScale
    self.showsHDR = showsHDR
  }

  private var maximumDensity: CGFloat {
    let edges = 4096 / max(size.width, size.height)
    guard singleHEVCPicture else { return edges }
    // HEVC level 5.1. Leave room for the even-pixel rounding of both axes.
    return min(edges, sqrt(8_912_896 / ((size.width + 1) * (size.height + 1))))
  }
  private var baseDensity: CGFloat { min(maximumDensity, nativeScale) }
  /// The whole desktop fits the pane at every zoom in this range. Where macOS
  /// could no longer draw that desktop in Retina, only a pinch enlarges it.
  var zoomRange: ClosedRange<CGFloat> {
    var largest = Self.supportedZoom.upperBound
    if singleHEVCPicture {
      let retina = min(
        size.width * baseDensity / Self.minimumRetina.width,
        size.height * baseDensity / Self.minimumRetina.height)
      largest = min(largest, max(1, retina))
    }
    return max(Self.supportedZoom.lowerBound, baseDensity / maximumDensity)...largest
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
      && logical.width >= Self.minimumRetina.width && logical.height >= Self.minimumRetina.height
      && max(backing.pixels.width, backing.pixels.height) <= 4096
      && backing.pixels.width * backing.pixels.height <= 8_912_896
    return DesktopMode(logical: logical, retina: retina)
  }

}

struct DesktopMode: Codable, Equatable {
  let logical: CGSize
  var retina = false
  /// Never stored. The setting decides for each session.
  var hdr = false
  private enum CodingKeys: CodingKey { case logical, retina }
  var backingScale: CGFloat { retina ? 2 : 1 }
  var pixels: CGSize {
    CGSize(width: logical.width * backingScale, height: logical.height * backingScale)
  }
  var command: Command? {
    guard let width = UInt16(exactly: logical.width), width > 0,
      let height = UInt16(exactly: logical.height), height > 0
    else { return nil }
    return .resize(
      mode: VirtualDisplayMode(
        logicalSize: DesktopSize(width: width, height: height), retina: retina, hdr: hdr))
  }
}

/// A mode the Mac replaced when it created its virtual display.
struct DesktopModeHistory: Codable, Equatable {
  var rejectedAtCreation: DesktopMode?
}

enum DesktopScale: Equatable {
  case resizing
  case retaining
  /// The last picture, pinned to the top left corner at the size its windows
  /// will have in the layout the Mac is preparing.
  case reflowing(DesktopReflow)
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
    case .retaining:
      return min(viewSize.width / remoteSize.width, viewSize.height / remoteSize.height) * zoom
    case .reflowing(let reflow):
      return reflow.pointScale * reflow.source.width / remoteSize.width
    case .resizing: return fill * zoom
    case .local(let factor): return fill * factor * zoom
    case .matching(let density): return max(fill, 1 / density) * zoom
    }
  }

  var reflow: DesktopReflow? {
    if case .reflowing(let reflow) = displayScale { return reflow }
    return nil
  }

  /// Mac points across the layer that shows this picture.
  func span(of desktop: CGSize) -> CGFloat {
    if let reflow { return reflow.target.width }
    if drawsFullSource { return desktop.width }
    return viewSize.width / pointScale * desktop.width / remoteSize.width
  }

  /// Where a touch still reaches the control under the finger. During a reflow
  /// the status items and the Dock are drawn ahead of the Mac's own layout.
  func acceptsTouch(at point: CGPoint) -> Bool {
    guard let reflow else { return desktopRect.contains(point) }
    let menuBar = reflow.source.width == reflow.target.width ? 0 : 40 * reflow.pointScale
    let dock = 112 * reflow.pointScale
    let windows = CGRect(
      x: 0, y: menuBar, width: viewSize.width, height: max(0, viewSize.height - menuBar - dock))
    return windows.intersection(desktopRect).contains(point)
  }

  /// Keep every corner accessible until the Mac supplies the new layout.
  /// A matched mode is rounded to the nearest even pixel on both axes.
  static func reflowScale(view: CGSize, source: CGSize) -> DesktopScale {
    let error = abs(source.width * view.height - source.height * view.width)
    return error <= view.width + view.height ? .resizing : .retaining
  }

  /// Map a retained drawable into the pane while its replacement is in flight.
  func projected(to size: CGSize) -> Viewport {
    guard size != viewSize, size.width > 0, size.height > 0 else { return self }
    var copy = self
    if drawsFullSource || displayScale == .retaining {
      copy.resize(
        view: size, remote: remoteSize,
        displayScale: Self.reflowScale(view: size, source: remoteSize))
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
    guard factor.isFinite, factor > 0, reflow == nil else { return }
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
    guard reflow == nil else { return }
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
    if displayScale == .retaining && zoom == 1 {
      center = CGPoint(x: 0.5, y: 0.5)
      return
    }
    if reflow != nil {
      center = CGPoint(
        x: viewSize.width / (2 * remoteSize.width * pointScale),
        y: viewSize.height / (2 * remoteSize.height * pointScale))
      return
    }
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

/// Keep layout and network commits separate until UIKit supplies a coherent pane.
/// Only the most recent coordinator can release a superseded transition.
struct CanvasTransition {
  private var active: UUID?
  private var destinationBounds: CGSize?
  private var coverActive: Bool?
  private var retiringScreen = false
  var hasDestination: Bool { destinationBounds == nil && !retiringScreen }

  mutating func begin(to size: CGSize) -> UUID {
    let id = UUID()
    active = id
    destinationBounds = size
    return id
  }

  mutating func layout(_ id: UUID, bounds: CGSize) {
    if active == id, destinationBounds == bounds {
      destinationBounds = nil
      retiringScreen = false
    }
  }

  mutating func finish(_ id: UUID) {
    guard active == id else { return }
    active = nil
    destinationBounds = nil
    retiringScreen = false
  }

  // The outgoing screen can still lay out before UIKit moves the scene to the
  // other side of the hinge.
  mutating func hingeChanged(closed: Bool?) {
    if let closed, let coverActive, closed != coverActive {
      retiringScreen = true
    }
    coverActive = closed
  }

  mutating func detach() {
    retiringScreen = false
    coverActive = nil
  }

  /// Accept the current bounds when the expected layout never arrives.
  mutating func settle() {
    active = nil
    destinationBounds = nil
    retiringScreen = false
  }
}

enum CanvasLayout {
  static func accepts(_ division: CGRect?, in bounds: CGRect) -> Bool {
    guard let division, bounds.intersects(division) else { return true }
    // During a fold the incoming screen can still report the previous hinge.
    if division.width > division.height {
      return abs(division.width - bounds.width) < 1 && abs(division.minX - bounds.minX) < 1
    }
    return abs(division.height - bounds.height) < 1 && abs(division.minY - bounds.minY) < 1
  }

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

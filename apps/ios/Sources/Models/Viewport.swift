import CoreGraphics
import Foundation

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
  private var dockedFrame: CGRect?
  private var alternateFrame: CGRect?
  private var keyboardDestination: CGRect?
  private var keyboardInWindow: (size: CGSize, frame: CGRect)?
  // During a window handoff UIKit can start a second presentation before
  // completing the first. A nil count means the keyboard is attached.
  private var pendingShows: Int?

  mutating func begin(to size: CGSize) -> UUID {
    keyboardInWindow = nil
    let id = UUID()
    active = id
    destinationBounds = size
    keyboardDestination = nil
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

  // The outgoing screen can still report changes to its keyboard before
  // UIKit moves the scene to the other side of the hinge.
  mutating func hingeChanged(closed: Bool?) {
    if let closed, let coverActive, closed != coverActive {
      retiringScreen = true
    }
    coverActive = closed
  }

  mutating func keyboardFrame(
    expected: Bool, guide: CGRect, bounds: CGRect, bottomInset: CGFloat
  ) -> CGRect? {
    guard expected else { return nil }
    // The guide can catch up after the last keyboard notification. Reconcile
    // it on layout as well, including a return to the other confirmed pose.
    if pendingShows == nil, guide.height > bottomInset + 1, guide != dockedFrame {
      if guide == alternateFrame {
        confirmKeyboard(guide, guide: guide, bounds: bounds)
      } else if let keyboardDestination {
        confirmKeyboard(keyboardDestination, guide: guide, bounds: bounds)
      }
    }
    // Retain a confirmed typing pane when the keyboard temporarily retracts
    // on a half-turn. Never project the old height onto a new screen.
    if let dockedFrame, dockedFrame.maxY == bounds.maxY, dockedFrame.width == bounds.width {
      return dockedFrame
    }
    return guide.height > bottomInset + 1 ? guide : nil
  }

  mutating func detach() {
    keyboardInWindow = nil
    retiringScreen = false
    coverActive = nil
    alternateFrame = nil
    keyboardDestination = nil
    pendingShows = dockedFrame == nil ? nil : 0
  }

  mutating func resetKeyboard() {
    keyboardInWindow = nil
    dockedFrame = nil
    alternateFrame = nil
    keyboardDestination = nil
    pendingShows = nil
  }

  // A predicted end frame can change while the keyboard is opening.
  // The matching didShow event owns the first typing layout.
  mutating func keyboardOpening() {
    keyboardInWindow = nil
    if let pendingShows {
      self.pendingShows = pendingShows + 1
    } else if active == nil, dockedFrame == nil {
      pendingShows = 1
    }
  }

  // A keyboard notification can describe the new width with the old height.
  // Accept it only when all three frames agree in the same coordinate space.
  mutating func keyboardArrived(
    _ end: CGRect, guide: CGRect, bounds: CGRect, didShow: Bool = false
  ) {
    // UIKit reattaches the responder on a new screen. Its first frame change
    // can still contain the outgoing keyboard's insets.
    if let pendingShows {
      guard didShow else { return }
      if pendingShows > 1 {
        self.pendingShows = pendingShows - 1
        return
      }
      self.pendingShows = nil
    }
    guard !retiringScreen else { return }
    keyboardInWindow = nil
    keyboardDestination = end
    confirmKeyboard(end, guide: guide, bounds: bounds)
  }

  private mutating func confirmKeyboard(_ end: CGRect, guide: CGRect, bounds: CGRect) {
    guard hasDestination, guide.width > 0, guide.height > 0,
      guide.minX == bounds.minX, guide.maxX == bounds.maxX, guide.maxY == bounds.maxY,
      abs(end.minX - guide.minX) < 1, abs(end.maxX - guide.maxX) < 1,
      abs(end.minY - guide.minY) < 1, abs(end.maxY - guide.maxY) < 1
    else { return }
    keyboardDestination = nil
    if dockedFrame != guide { alternateFrame = dockedFrame }
    dockedFrame = guide
  }

  mutating func canCommit(
    keyboardExpected: Bool, keyboardConstrained: Bool, guide: CGRect, bounds: CGRect,
    window: CGRect? = nil
  ) -> Bool {
    guard hasDestination else { return false }
    if !keyboardExpected {
      resetKeyboard()
      return !keyboardConstrained
    }
    // Even a matching notification and guide may describe a keyboard in
    // transit. Only the coordinator's completion releases a typing layout.
    guard active == nil, pendingShows == nil else { return false }
    // UIKit withdraws the software keyboard during a half-turn. Its safe-area
    // guide must never replace the typing pane on the Mac.
    if keyboardConstrained {
      // UIKit can keep the window-wide guide when only the pane narrows.
      // Accept that exact keyboard or its intersection with the current pane.
      if let window, let keyboardInWindow, keyboardInWindow.size == window.size {
        let local = keyboardInWindow.frame.offsetBy(dx: window.minX, dy: window.minY)
        let clipped = local.intersection(bounds)
        if clipped.width == bounds.width, clipped.maxY == bounds.maxY,
          clipped.height == local.height, guide == local || guide == clipped
        {
          return true
        }
      }
      guard dockedFrame == guide, guide.minX == bounds.minX, guide.maxX == bounds.maxX,
        guide.maxY == bounds.maxY
      else { return false }
      if let window, window.minX == bounds.minX, window.maxX == bounds.maxX {
        keyboardInWindow = (window.size, guide.offsetBy(dx: -window.minX, dy: -window.minY))
      }
      return true
    }
    return dockedFrame == nil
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

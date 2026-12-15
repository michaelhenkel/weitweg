import MetalKit
import OSLog
import Observation

enum DisplayActivity { case inactive, connected, restoring }

@MainActor
protocol DesktopDisplayHost: AnyObject {
  var displayActivity: DisplayActivity { get }
  var viewerVisible: Bool { get }
  var usesMacMedia: Bool { get }
  var renderer: DesktopRenderer? { get }
  func write(_ command: Command) -> Bool
  func reportDisplayNotice(_ message: String)
  func requestVideoKeyframe()
}

@MainActor @Observable
final class SessionDisplay {
  @ObservationIgnored weak var host: (any DesktopDisplayHost)?
  private let preferences: SessionPreferences
  private let logger = Logger(subsystem: "com.communicator.remote", category: "Display")
  private var renderer: DesktopRenderer? { host?.renderer }
  private var activity: DisplayActivity { host?.displayActivity ?? .inactive }
  private var viewerVisible: Bool { host?.viewerVisible ?? false }
  private(set) var remoteSize = CGSize(width: 1, height: 1)
  private(set) var canResize = false

  init(preferences: SessionPreferences) { self.preferences = preferences }

  @ObservationIgnored private var fittingPane = true
  private var resize = DesktopResizeNegotiator()
  var pendingMode: DesktopMode? { resize.pending }
  private var confirmedMode: DesktopMode? { resize.confirmed }
  var sizeBeforeRequest: CGSize? { resize.previousSize }
  private var awaitingModeAnnouncement: Bool { resize.awaitsAnnouncement }
  @ObservationIgnored private var modeHistory = DesktopModeHistory()
  @ObservationIgnored private var originalSize: CGSize?
  @ObservationIgnored private var desiredMode: DesktopMode?
  @ObservationIgnored private var resizeDeadline: Task<Void, Never>?
  var logicalSize: CGSize {
    guard let confirmedMode, confirmedMode.pixels == remoteSize else { return remoteSize }
    return confirmedMode.logical
  }
  var desktopAccessibilityValue: String {
    pendingMode == nil ? resolutionText : String(localized: "Resizing desktop")
  }
  var resolutionText: String { "\(Int(logicalSize.width)) × \(Int(logicalSize.height))" }
  private(set) var fitGeneration = 0
  private(set) var resizeToWindow = true
  var displayZoom: CGFloat { preferences.zoom }
  private(set) var pane: DesktopPane?
  var zoomRange: ClosedRange<CGFloat> {
    resizeToWindow && canResize
      ? pane?.zoomRange ?? 1...1 : 1...DesktopPane.supportedZoom.upperBound
  }
  private var slider = ZoomTracking()
  var trackingZoom: CGFloat? { slider.preview }
  var effectiveZoom: CGFloat { slider.value(saved: displayZoom, within: zoomRange) }

  func beginZoomTracking() {
    slider.begin(at: effectiveZoom)
    #if REMOTE_MEASUREMENT
      if let renderer { renderer.zoomMeasurement.begin(scale: renderer.viewport.pointScale) }
    #endif
  }

  func previewZoom(_ value: CGFloat) {
    guard slider.move(to: value, within: zoomRange) else { return }
    #if REMOTE_MEASUREMENT
      renderer?.zoomMeasurement.moved()
    #endif
    if let pane { updateRenderScale(pane) }
  }

  func commitZoom(_ value: CGFloat) {
    guard value.isFinite else {
      cancelZoomTracking()
      return
    }
    #if REMOTE_MEASUREMENT
      if trackingZoom != nil { renderer?.zoomMeasurement.released() }
    #endif
    let zoom = slider.finish(at: value, within: zoomRange)
    fittingPane = false
    if zoom != displayZoom {
      preferences.zoom = zoom
    }
    if let pane { updateDisplay(pane) }
  }

  func fit() {
    commitZoom(1)
    fitGeneration += 1
  }

  func cancelZoomTracking() {
    guard trackingZoom != nil else { return }
    slider.cancel()
    if let pane { updateDisplay(pane) }
  }

  private func updateRenderScale(_ pane: DesktopPane) {
    guard let renderer else { return }
    let picture = renderer.viewport.remoteSize
    let mode: DesktopScale
    if resizeToWindow && (canResize || host?.usesMacMedia == true) {
      let target = displayMode(for: pane)
      if confirmedMode == target && picture == target.pixels && remoteSize == picture {
        fittingPane = false
      }
      let backing = pendingMode?.pixels == picture ? pendingMode : confirmedMode
      let scale = backing?.pixels == picture ? backing?.backingScale ?? 1 : 1
      let matching = DesktopScale.matching(
        pixelsPerPoint: pane.presentationDensity(at: effectiveZoom) * scale)
      mode =
        trackingZoom == nil && fittingPane
        ? .resizing : matching
    } else {
      mode = .local(max(1, effectiveZoom))
    }
    renderer.viewport.resize(view: pane.size, remote: picture, displayScale: mode)
  }

  func setMatchResolution(_ enabled: Bool) {
    guard resizeToWindow != enabled else { return }
    slider.cancel()
    resizeToWindow = enabled
    fittingPane = enabled
    resize.clearRejection()
    if !enabled {
      desiredMode = originalSize.map { DesktopMode(logical: $0) }
      applyDesiredSize()
    }
  }

  func updateDisplay(_ pane: DesktopPane) {
    guard viewerVisible else { return }
    if self.pane != pane {
      fittingPane = true
      self.pane = pane
    }
    updateRenderScale(pane)
    guard trackingZoom == nil, activity == .connected, resizeToWindow, canResize else { return }
    let mode = displayMode(for: pane)
    desiredMode = mode
    applyDesiredSize()
  }

  private func displayMode(for pane: DesktopPane) -> DesktopMode {
    modeHistory.preferred(pane.displayMode(at: displayZoom), resizingPane: fittingPane)
  }

  private func applyDesiredSize() {
    guard
      (viewerVisible && activity == .connected)
        || activity == .restoring, canResize,
      trackingZoom == nil, let desiredMode
    else { return }
    if let pendingMode {
      // Once the Mac announces an obsolete request, its video need not arrive
      // before the writer can send the latest pane's dimensions.
      guard pendingMode != desiredMode, !awaitingModeAnnouncement,
        remoteSize == pendingMode.pixels
      else { return }
      resizeDeadline?.cancel()
      resize.accept(pendingMode)
    }
    guard desiredMode != resize.rejected || activity == .restoring else { return }
    if desiredMode.pixels == remoteSize,
      desiredMode == (confirmedMode ?? DesktopMode(logical: remoteSize))
    {
      if activity == .restoring {
        closeViewer()
      } else if !resizeToWindow {
        cancelResize()
      }
      return
    }
    if originalSize == nil { originalSize = remoteSize }
    guard let command = desiredMode.command else {
      host?.reportDisplayNotice(String(localized: "This desktop size cannot be requested."))
      if activity == .restoring { closeViewer() }
      return
    }
    if host?.write(command) == true { waitForResize(desiredMode) }
  }

  func confirmResize(at size: CGSize, picture: CGSize?) {
    // Restoring the host on disconnect only needs its layout acknowledgement.
    // The canvas has already stopped presenting by this point.
    if activity == .restoring, !awaitingModeAnnouncement, let pendingMode,
      pendingMode == desiredMode, pendingMode.pixels == size
    {
      closeViewer()
      return
    }
    guard !awaitingModeAnnouncement, renderer?.awaitingNewModePicture != true,
      let pendingMode, picture == size
    else { return }
    guard pendingMode.pixels == size else {
      if pendingMode.retina && size != sizeBeforeRequest {
        retryStandardDensity(pendingMode)
      }
      return
    }
    resizeDeadline?.cancel()
    resize.accept(pendingMode)
    if let pane, pane.displayMode(at: displayZoom).retina,
      pendingMode.logical == pane.pixels(at: displayZoom)
    {
      modeHistory.record(pendingMode)
    }
    if let pane { updateRenderScale(pane) }
    applyDesiredSize()
  }

  /// Screen Sharing can substitute another mode when it cannot render the
  /// requested point size at 2×. Keep the user's layout on that Mac at 1×.
  private func retryStandardDensity(_ mode: DesktopMode) {
    let standard = DesktopMode(logical: mode.logical)
    modeHistory.record(standard)
    if desiredMode == mode { desiredMode = standard }
    if remoteSize == standard.pixels {
      // The Mac has already applied this mode. Sending it again tears down the
      // new encoder while its first picture is still in flight.
      waitForResize(standard)
      resize.announce()
      confirmResize(at: remoteSize, picture: renderer?.viewport.remoteSize)
      return
    }
    resize.discardPending()
    resizeDeadline?.cancel()
    applyDesiredSize()
  }

  private func waitForResize(_ mode: DesktopMode) {
    logger.info(
      "Awaiting display \(Int(mode.logical.width)) × \(Int(mode.logical.height)) at \(Int(mode.backingScale))×"
    )
    resize.request(mode, currentSize: remoteSize)
    armResizeDeadline(mode)
  }

  private func armResizeDeadline(_ mode: DesktopMode) {
    resizeDeadline?.cancel()
    guard viewerVisible else { return }
    resizeDeadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(8)) } catch { return }
      guard let self, self.pendingMode == mode else { return }
      if self.activity == .restoring {
        self.closeViewer()
      } else {
        self.resizeFailed(mode)
      }
    }
  }

  private func resizeFailed(_ mode: DesktopMode) {
    resizeDeadline?.cancel()
    if mode.retina {
      retryStandardDensity(mode)
      return
    }
    resize.reject(mode)
    if desiredMode == mode {
      fittingPane = true
      host?.reportDisplayNotice(String(localized: "This computer kept its current display size."))
    }
    if let pane { updateDisplay(pane) }
  }

  private func cancelResize(keepOriginal: Bool = false) {
    slider.cancel()
    resizeDeadline?.cancel()
    resizeDeadline = nil
    resize = DesktopResizeNegotiator()
    desiredMode = nil
    modeHistory = DesktopModeHistory()
    fittingPane = true
    if !keepOriginal { originalSize = nil }
  }
  func receivedGeometry(width: UInt16, height: UInt16, canResize: Bool, requested: DesktopSize?) {
    self.canResize = canResize
    let size = CGSize(width: Int(width), height: Int(height))
    if pendingMode == nil && size != remoteSize { fittingPane = true }
    remoteSize = size
    if let requested {
      if originalSize == nil { originalSize = remoteSize }
      waitForResize(
        DesktopMode(
          logical: CGSize(width: Int(requested.width), height: Int(requested.height))))
    } else if pendingMode?.pixels == remoteSize {
      if awaitingModeAnnouncement {
        renderer?.awaitNewModePicture()
        host?.requestVideoKeyframe()
      }
      resize.announce()
      confirmResize(at: remoteSize, picture: renderer?.viewport.remoteSize)
    } else if let pending = pendingMode, pending.retina,
      remoteSize == pending.logical, remoteSize != sizeBeforeRequest
    {
      retryStandardDensity(pending)
    }
    if let pane { updateDisplay(pane) }
  }

  func restore() {
    slider.cancel()
    guard canResize, let originalSize else {
      closeViewer()
      return
    }
    desiredMode = DesktopMode(logical: originalSize)
    applyDesiredSize()
  }

  func closeViewer() {
    cancelResize()
    _ = host?.write(.finish)
  }

  func connected(toNewProfile: Bool) {
    if toNewProfile { resizeToWindow = true }
    canResize = false
  }

  func reset(reconnecting: Bool = false) {
    cancelResize(keepOriginal: reconnecting)
    canResize = false
    if !reconnecting { remoteSize = CGSize(width: 1, height: 1) }
  }

  func setSource(size: CGSize, resizable: Bool) {
    remoteSize = size
    canResize = resizable
  }

  func sourcePictureChanged(_ size: CGSize) {
    if let pane { updateRenderScale(pane) }
    confirmResize(at: remoteSize, picture: size)
  }

  func rejected() {
    if let pendingMode { resizeFailed(pendingMode) }
  }

  func resume() {
    if let pendingMode { armResizeDeadline(pendingMode) }
    if let pane { updateDisplay(pane) }
  }

  func suspend() {
    slider.cancel()
    resizeDeadline?.cancel()
  }
}

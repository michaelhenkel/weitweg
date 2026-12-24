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
  private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Display")
  private var renderer: DesktopRenderer? { host?.renderer }
  private var activity: DisplayActivity { host?.displayActivity ?? .inactive }
  private var viewerVisible: Bool { host?.viewerVisible ?? false }
  private(set) var remoteSize = CGSize(width: 1, height: 1)
  private(set) var canResize = false

  init(preferences: SessionPreferences) { self.preferences = preferences }

  /// High dynamic range needs a display that the Mac creates for this session.
  var canShowHDR: Bool { pane?.showsHDR == true && canResize && host?.usesMacMedia == true }
  var hdr: Bool { preferences.hdr && !hdrStopped }
  /// This session went back to standard range by itself.
  private var hdrStopped = false

  func setHDR(_ enabled: Bool) {
    preferences.hdr = enabled
    hdrStopped = false
    if let pane { updateDisplay(pane) }
  }

  /// The Mac has no low bitrate for HDR. Without it the desktop stays usable.
  func stopHDR() {
    guard hdr else { return }
    hdrStopped = true
    host?.reportDisplayNotice(
      String(localized: "HDR is off. It needs a faster connection to this Mac."))
    if let pane { updateDisplay(pane) }
  }

  @ObservationIgnored private var fittingPane = true
  private var resize = DesktopResizeNegotiator()
  var pendingMode: DesktopMode? { resize.pending }
  private var confirmedMode: DesktopMode? { resize.confirmed }
  @ObservationIgnored private var creatingMode: DesktopMode?
  private var sizeBeforeRequest: CGSize? { resize.previousSize }
  private var awaitingModeAnnouncement: Bool { resize.awaitsAnnouncement }
  @ObservationIgnored private var profileID: UUID?
  @ObservationIgnored private var modeHistory = DesktopModeHistory()
  /// Layouts this session has to show at 1× because the Mac declined Retina.
  @ObservationIgnored private var standardDensity: [DesktopMode] = []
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
  @ObservationIgnored private var previewOnly = false
  @ObservationIgnored private var withheldPicture: CGSize?
  @ObservationIgnored private var openingFallback: CGSize?

  func beginLayoutChange() {
    guard !previewOnly else { return }
    previewOnly = true
    if pendingMode != nil { renderer?.discardQueuedVideo() }
  }

  func layout(_ pane: DesktopPane) {
    previewOnly = false
    updateDisplay(pane)
    guard let withheldPicture else { return }
    self.withheldPicture = nil
    // A static desktop may have supplied its only update before layout settled.
    if withheldPicture == desiredMode?.pixels && remoteSize == withheldPicture {
      if host?.usesMacMedia == true {
        host?.requestVideoKeyframe()
      } else {
        _ = host?.write(.refresh)
      }
    }
  }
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
      // A new zoom can negotiate Retina again.
      standardDensity = []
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
      let matched = confirmedMode == target && picture == target.pixels && remoteSize == picture
      if matched { fittingPane = false }
      let backing = pendingMode?.pixels == picture ? pendingMode : confirmedMode
      let scale = backing?.pixels == picture ? backing?.backingScale ?? 1 : 1
      let matching = DesktopScale.matching(
        pixelsPerPoint: pane.presentationDensity(at: effectiveZoom) * scale)
      if trackingZoom == nil && (fittingPane || matched) {
        mode =
          matched
          ? .resizing
          : reflow(to: target, in: pane.size)
            ?? Viewport.reflowScale(view: pane.size, source: picture)
      } else {
        mode = matching
      }
    } else {
      mode = .local(max(1, effectiveZoom))
    }
    renderer.viewport.resize(view: pane.size, remote: picture, displayScale: mode)
  }

  /// Show the next layout while the Mac prepares it. Both desktops are known
  /// as soon as the pane is, long before the first matching picture.
  private func reflow(to target: DesktopMode, in pane: CGSize) -> DesktopScale? {
    guard canResize, activity == .connected, resize.rejected != target,
      let renderer, renderer.canReflow
    else { return nil }
    let picture = renderer.viewport.remoteSize
    guard picture != target.pixels else { return nil }
    let source = confirmedMode.flatMap { $0.pixels == picture ? $0 : nil }
    return DesktopReflow(from: source ?? DesktopMode(logical: picture), to: target, in: pane)
      .map(DesktopScale.reflowing)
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
      // The Mac arranges its windows for the new shape. Show all of them.
      if resizeToWindow && canResize { renderer?.viewport.fit() }
    }
    updateRenderScale(pane)
    guard !previewOnly, trackingZoom == nil, activity == .connected, resizeToWindow, canResize
    else { return }
    let mode = displayMode(for: pane)
    if desiredMode != mode {
      openingFallback = nil
      renderer?.discardQueuedVideo()
    }
    desiredMode = mode
    applyDesiredSize()
  }

  var initialMode: DesktopMode? {
    guard resizeToWindow, !previewOnly, let pane else { return nil }
    var mode = displayMode(for: pane)
    mode.hdr = false
    // macOS picks its own backing for a new display. Retina and HDR follow as a resize.
    return mode.retina || mode == modeHistory.rejectedAtCreation
      ? DesktopMode(logical: pane.pixels(at: 1)) : mode
  }

  private func displayMode(for pane: DesktopPane) -> DesktopMode {
    let standard = DesktopMode(logical: pane.pixels(at: displayZoom))
    var mode =
      standardDensity.contains(standard) ? standard : pane.displayMode(at: displayZoom)
    mode.hdr = canShowHDR && hdr
    return mode
  }

  private func applyDesiredSize() {
    guard
      (viewerVisible && activity == .connected && (!resizeToWindow || !previewOnly))
        || activity == .restoring, canResize,
      trackingZoom == nil, let desiredMode
    else { return }
    if let pendingMode {
      guard pendingMode != desiredMode else { return }
      if remoteSize == pendingMode.pixels && !awaitingModeAnnouncement {
        resize.accept(pendingMode)
      } else if remoteSize != sizeBeforeRequest {
        // The Mac answered the obsolete request with a substitute. The next
        // pane can proceed as soon as that geometry arrives.
        resize.discardPending()
        creatingMode = nil
      } else {
        return
      }
      resizeDeadline?.cancel()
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

  /// Admission is an equality check, independent of past or unexpected modes.
  /// A presentation can never select its own desktop from the encoded dimensions.
  func permitsPicture(_ size: CGSize) -> Bool {
    guard size == remoteSize else { return false }
    guard resizeToWindow, canResize else { return true }
    guard !previewOnly, !awaitingModeAnnouncement else { return false }
    guard let desiredMode, pendingMode == nil || pendingMode == desiredMode else { return false }
    if size == desiredMode.pixels { return true }
    // If the server explicitly keeps the old desktop, let it stay live.
    guard resize.rejected == desiredMode, pendingMode == nil else { return false }
    return size == (renderer?.presentedViewport?.remoteSize ?? openingFallback)
  }

  func acceptsPicture(_ size: CGSize) -> Bool {
    if permitsPicture(size) { return true }
    guard resizeToWindow, canResize, size == remoteSize else { return false }
    if previewOnly {
      withheldPicture = size
      return false
    }
    guard let mode = pendingMode, mode == desiredMode, !awaitingModeAnnouncement,
      size != mode.pixels, size != sizeBeforeRequest
    else { return false }
    if mode.retina {
      retryStandardDensity(mode)
    } else if creatingMode == nil, renderer?.hasContent != true, confirmedMode == nil {
      // An initial server substitution can open a session on a Mac that
      // declined the first mode. Never substitute for an existing desktop.
      confirmResize(at: size, picture: size)
      if resize.rejected == mode, pendingMode == nil { openingFallback = size }
    }
    return permitsPicture(size)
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
      // A changed announcement and matching pixels are a completed host
      // decision, even when the Mac substituted a mode we never requested.
      guard size != sizeBeforeRequest else { return }
      if let desiredMode, desiredMode != pendingMode {
        applyDesiredSize()
      } else {
        resizeFailed(pendingMode)
      }
      return
    }
    resizeDeadline?.cancel()
    resize.accept(pendingMode)
    creatingMode = nil
    if let pane { updateRenderScale(pane) }
    applyDesiredSize()
  }

  /// Screen Sharing can substitute another mode when it cannot render the
  /// requested point size at 2×. Keep the user's layout on that Mac at 1×
  /// for this session.
  private func retryStandardDensity(_ mode: DesktopMode) {
    var standard = DesktopMode(logical: pane?.pixels(at: displayZoom) ?? mode.logical)
    standardDensity.append(standard)
    standard.hdr = mode.hdr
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
      if host?.usesMacMedia == true { host?.requestVideoKeyframe() }
    }
    if let pane { updateDisplay(pane) }
  }

  private func cancelResize(keepOriginal: Bool = false) {
    slider.cancel()
    resizeDeadline?.cancel()
    resizeDeadline = nil
    resize = DesktopResizeNegotiator()
    desiredMode = nil
    standardDensity = []
    creatingMode = nil
    previewOnly = false
    withheldPicture = nil
    openingFallback = nil
    fittingPane = true
    if !keepOriginal { originalSize = nil }
  }
  func receivedGeometry(
    width: UInt16, height: UInt16, canResize: Bool, requested: VirtualDisplayMode?
  ) {
    let size = CGSize(width: Int(width), height: Int(height))
    let changed = size != remoteSize
    if pendingMode == nil && changed { fittingPane = true }
    setSource(size: size, resizable: canResize)
    if changed {
      logger.info("Mac display geometry \(Int(size.width)) × \(Int(size.height))")
    }
    if let requested {
      if originalSize == nil { originalSize = remoteSize }
      let mode = DesktopMode(
        logical: CGSize(
          width: Int(requested.logicalSize.width),
          height: Int(requested.logicalSize.height)), retina: requested.retina,
        hdr: requested.hdr)
      creatingMode = mode
      waitForResize(mode)
    } else if let mode = creatingMode, mode == pendingMode, !mode.retina,
      size != mode.pixels, size != sizeBeforeRequest
    {
      // A Mac can halve its initial backing and ignore a repeat of the same mode.
      // Establish the server's advertised display before applying the saved workspace.
      creatingMode = nil
      modeHistory.rejectedAtCreation = mode
      if let profileID { preferences.rememberCreationMismatch(mode, for: profileID) }
      if let originalSize {
        let baseline = DesktopMode(logical: originalSize)
        if let command = baseline.command, host?.write(command) == true {
          waitForResize(baseline)
        }
      }
    } else if pendingMode?.pixels == remoteSize {
      if awaitingModeAnnouncement {
        renderer?.awaitNewModePicture()
      }
      if host?.usesMacMedia == true,
        awaitingModeAnnouncement || (changed && renderer?.viewport.remoteSize != size)
      {
        host?.requestVideoKeyframe()
      }
      resize.announce()
      confirmResize(at: remoteSize, picture: renderer?.viewport.remoteSize)
    } else if let pending = pendingMode, pending.retina,
      remoteSize == pending.logical, remoteSize != sizeBeforeRequest,
      desiredMode == nil || desiredMode == pending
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

  func connected(to profile: UUID) {
    if profileID != profile {
      profileID = profile
      resizeToWindow = true
      hdrStopped = false
      modeHistory = preferences.history(for: profile)
    }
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

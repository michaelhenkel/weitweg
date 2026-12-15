import MetalKit
import OSLog
import Observation

@MainActor @Observable
final class SessionModel {
  enum Status: Equatable {
    case disconnected, connecting, connected, reconnecting, waitingForMedia, disconnecting
    case failed(String)
  }
  private(set) var status: Status = .disconnected
  private(set) var viewerVisible = true
  private(set) var profile: ComputerProfile?
  private(set) var remoteSize = CGSize(width: 1, height: 1)
  private(set) var videoPixels: CGSize?
  private(set) var canResize = false
  private(set) var desktopReady = false
  var audioMuted: Bool { preferences.audioMuted }
  @ObservationIgnored private let audioOutput = MacAudioOutput()
  private var audioInterrupted = false
  var soundEnabled: Bool { !audioMuted && !audioInterrupted }
  @ObservationIgnored private var media: MacMediaPlayback?
  @ObservationIgnored private(set) var connectionGeneration: UInt64 = 0
  #if REMOTE_MEASUREMENT
    var measurementConnectionID: String { "\(generation.uuidString)/\(connectionGeneration)" }
    var measurementPlayback: MacMediaPlayback? { media }
    @ObservationIgnored private var retiredDecodedFrames: UInt64 = 0
    var measurementDecodedFrames: UInt64 {
      retiredDecodedFrames + (media?.decodedFrameCount ?? 0)
    }
  #endif
  @ObservationIgnored private var playback: Playback?
  @ObservationIgnored private var inputPriorityTask: Task<Void, Never>?
  @ObservationIgnored private var videoTask: Task<Void, Never>?
  @ObservationIgnored private var audioPreferenceTask: Task<Void, Never>?

  func setAudioMuted(_ value: Bool) {
    preferences.audioMuted = value
    if !value { audioInterrupted = false }
    applyAudioPreference()
  }
  func audioInterruption(began: Bool, resume: Bool) {
    audioInterrupted = began || !resume
    applyAudioPreference()
  }
  private func applyAudioPreference() {
    let muted = !viewerVisible || audioMuted || audioInterrupted
    audioPreferenceTask?.cancel()
    guard let media else { return }
    audioPreferenceTask = Task { await media.setMuted(muted) }
  }
  private(set) var remoteClipboard = ""
  private(set) var notice: String?
  var trustFingerprint: String?
  var showKeyboard = false
  var laptopInput: LaptopInputMode?
  var controlsVisible = false
  @ObservationIgnored var pointer = DesktopPointer()
  var logicalSize: CGSize {
    guard let confirmedMode, confirmedMode.pixels == remoteSize else { return remoteSize }
    return confirmedMode.logical
  }
  var desktopAccessibilityValue: String { pendingMode == nil ? resolutionText : "Resizing desktop" }
  var resolutionText: String { "\(Int(logicalSize.width)) × \(Int(logicalSize.height))" }
  var fitGeneration = 0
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
    if resizeToWindow && (canResize || profile?.usesMacMedia == true) {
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

  var showFPS: Bool {
    get { preferences.showFPS }
    set {
      preferences.showFPS = newValue
      renderer?.frameRate.enabled = newValue
    }
  }
  @ObservationIgnored var renderer: DesktopRenderer?
  @ObservationIgnored private weak var canvas: CanvasContainer?
  @ObservationIgnored private var connection: Connection?
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private var fittingPane = true
  private var resize = DesktopResizeNegotiator()
  private var pendingMode: DesktopMode? { resize.pending }
  private var confirmedMode: DesktopMode? { resize.confirmed }
  private var sizeBeforeRequest: CGSize? { resize.previousSize }
  private var awaitingModeAnnouncement: Bool { resize.awaitsAnnouncement }
  @ObservationIgnored private var modeHistory = DesktopModeHistory()
  @ObservationIgnored private var originalSize: CGSize?
  @ObservationIgnored private var desiredMode: DesktopMode?
  @ObservationIgnored private var resizeDeadline: Task<Void, Never>?
  @ObservationIgnored private let store: ProfileStore
  @ObservationIgnored private let logger = Logger(
    subsystem: "com.communicator.remote", category: "Session")

  private let preferences: SessionPreferences
  init(store: ProfileStore, defaults: UserDefaults = .standard) {
    self.store = store
    preferences = SessionPreferences(defaults: defaults)
  }

  func attachCanvas(_ canvas: CanvasContainer, view: DesktopSurface) throws -> DesktopRenderer {
    let active: DesktopRenderer
    if let renderer {
      self.canvas?.detachCanvas()
      renderer.attach(to: view)
      active = renderer
    } else {
      active = try DesktopRenderer(view: view)
      renderer = active
      if status == .connected { send(.refresh) }
    }
    active.videoSizeChanged = { [weak self] size in
      guard let self else { return }
      if let pane { updateRenderScale(pane) }
      confirmResize(at: remoteSize, picture: size)
    }
    active.layoutPresented = { [weak self] _, _ in
      guard let self, status == .connected, !desktopReady else { return }
      desktopReady = true
    }
    active.setViewerVisible(viewerVisible)
    active.frameRate.enabled = showFPS
    active.mediaClock = media?.clock
    self.canvas = canvas
    return active
  }

  func connect(_ profile: ComputerProfile) {
    disconnect()
    if self.profile?.id != profile.id { resizeToWindow = true }
    self.profile = profile
    audioInterrupted = false
    status = .connecting
    notice = nil
    canResize = false
    let generation = self.generation
    task = Task { [weak self, store] in
      do {
        try Task.checkCancellation()
        let password = try await store.password(for: profile)
        let trustedKey = try await store.trustedKey(for: profile)
        // Establish the virtual display at the pane's native density. macOS can
        // choose a half-size backing mode if created at a magnified resolution.
        // Apply the saved zoom once the initial display is confirmed.
        let initialSize = self.flatMap { model in
          model.resizeToWindow && profile.usesMacMedia
            ? model.pane?.pixels(at: 1) : nil
        }
        let config = ConnectionConfig(
          host: profile.host, port: profile.port,
          security: profile.security.connectionSecurity, highPerformance: profile.usesMacMedia,
          initialDesktop: initialSize.map {
            DesktopSize(width: UInt16($0.width), height: UInt16($0.height))
          },
          pixelFormat: profile.pixelFormat,
          trustedServerKey: trustedKey,
          username: profile.username,
          password: password, caPem: profile.caPEM,
          connectTimeoutMs: 10_000, messageTimeoutMs: 30_000)
        let connection = try await Task.detached { try Connection(configuration: config) }.value
        guard let self, !Task.isCancelled, self.generation == generation else {
          connection.disconnect()
          return
        }
        connection.setViewerVisible(visible: self.viewerVisible)
        self.connection = connection
        while !Task.isCancelled {
          let event: Event
          if let media = self.media {
            event = try await media.nextControlEvent(from: connection)
          } else {
            event = try await connection.nextEvent()
          }
          guard self.generation == generation else { return }
          switch event {
          case .trustRequired(let fingerprint):
            self.trustFingerprint = fingerprint
            self.status = .disconnected
            connection.disconnect()
            return
          case .state(let state):
            switch state {
            case .connecting: self.status = .connecting
            case .connected:
              self.connectionGeneration += 1
              if self.status != .waitingForMedia { self.status = .connected }
            case .reconnecting, .waitingForMedia:
              if self.status == .disconnecting {
                self.disconnect()
                return
              }
              self.stopMedia()
              self.cancelResize(keepOriginal: true)
              self.renderer?.clear()
              self.canResize = false
              self.desktopReady = false
              self.status = state == .waitingForMedia ? .waitingForMedia : .reconnecting
            case .disconnected:
              self.stopMedia()
              if self.status == .disconnecting {
                self.disconnect()
                return
              }
              if case .failed = self.status {} else { self.status = .disconnected }
              return
            }
            self.logger.info("Connection state changed")
          case .desktopGeometry(let width, let height, let canResize, let requested):
            self.canResize = canResize
            let size = CGSize(width: Int(width), height: Int(height))
            if self.pendingMode == nil && size != self.remoteSize { self.fittingPane = true }
            self.remoteSize = size
            if let requested {
              if self.originalSize == nil { self.originalSize = self.remoteSize }
              self.waitForResize(
                DesktopMode(
                  logical: CGSize(width: Int(requested.width), height: Int(requested.height))))
            } else if self.pendingMode?.pixels == self.remoteSize {
              if self.awaitingModeAnnouncement {
                self.renderer?.awaitNewModePicture()
                self.playback?.requestKeyframe()
              }
              self.resize.announce()
              self.confirmResize(at: self.remoteSize, picture: self.renderer?.viewport.remoteSize)
            } else if let pending = self.pendingMode, pending.retina,
              self.remoteSize == pending.logical, self.remoteSize != self.sizeBeforeRequest
            {
              self.retryStandardDensity(pending)
            }
            if let pane = self.pane { self.updateDisplay(pane) }
          case .mediaStarted(let width, let height, let tiles, let canResize, let playback):
            if self.status == .waitingForMedia { self.status = .connected }
            self.stopMedia()
            let media = try MacMediaPlayback(
              muted: !self.viewerVisible || self.audioMuted || self.audioInterrupted,
              route: self.audioOutput)
            self.media = media
            self.renderer?.mediaClock = media.clock
            self.canResize = canResize
            self.playback = playback
            self.remoteSize = CGSize(width: Int(width), height: Int(height))
            if let pane = self.pane { self.updateDisplay(pane) }
            await media.start(width: width, height: height, tiles: tiles, playback: playback)
            self.videoTask = Task { [weak self] in
              for await image in media.images {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                guard self.viewerVisible, let renderer = self.renderer else { continue }
                do {
                  let desktopSize = self.remoteSize
                  guard
                    let pixels = try await renderer.displayVideo(
                      image, desktopSize: desktopSize, pendingSize: self.pendingMode?.pixels,
                      previousSize: self.sizeBeforeRequest)
                  else { continue }
                  guard self.generation == generation, !Task.isCancelled else { return }
                  if self.videoPixels != pixels { self.videoPixels = pixels }
                  self.confirmResize(at: desktopSize, picture: renderer.viewport.remoteSize)
                } catch {
                  guard self.generation == generation, !Task.isCancelled else { return }
                  if !self.viewerVisible { continue }
                  self.disconnect()
                  self.status = .failed("The video frame could not be displayed.")
                  return
                }
              }
            }
          case .mediaClock, .mediaPackets:
            // A retired media receiver can leave an event queued during reconnect.
            continue
          case .frame(let frame):
            if profile.usesMacMedia || !self.viewerVisible { continue }
            let size = CGSize(width: Int(frame.width), height: Int(frame.height))
            // A geometry announcement may precede its desktop pixels.
            if frame.patches.isEmpty {
              if self.remoteSize == size { self.canResize = frame.canResize }
              continue
            }
            if !self.desktopReady {
              // Input uses the coordinates of the currently displayed desktop.
              self.remoteSize = size
              self.canResize = frame.canResize
              if let pane = self.pane { self.updateDisplay(pane) }
            }
            if let renderer = self.renderer {
              do { try await renderer.upload(frame) } catch  where !self.viewerVisible { continue }
            }
            guard self.generation == generation else { return }
            self.remoteSize = size
            self.canResize = frame.canResize
            self.confirmResize(at: size, picture: self.renderer?.viewport.remoteSize)
          case .clipboard(let text): self.remoteClipboard = text
          case .bell:
            UIAccessibility.post(notification: .announcement, argument: "Remote computer alert")
          case .resizeRejected:
            if self.status == .disconnecting {
              self.disconnect()
              return
            }
            if let pending = self.pendingMode {
              self.resizeFailed(pending)
            }
          case .failed(let failure): throw failure
          }
        }
      } catch {
        guard let self, self.generation == generation, !Task.isCancelled else { return }
        self.stopMedia()
        self.status = .failed(Failure.message(for: error))
        self.connection?.disconnect()
        self.connection = nil
        if let failure = error as? Failure {
          self.logger.error("Connection failed: \(String(describing: failure), privacy: .public)")
        } else {
          self.logger.error("Connection failed")
        }
      }
    }
  }

  func send(_ command: Command) {
    guard viewerVisible, status == .connected else { return }
    write(command)
  }
  func sendKeystroke(_ keysym: UInt32) {
    send(.key(keysym: keysym, pressed: true))
    send(.key(keysym: keysym, pressed: false))
  }

  func toggleKeyboard() { canvas?.toggleKeyboard() }

  func selectLaptopInput(_ mode: LaptopInputMode) {
    guard laptopInput != nil else { return }
    canvas?.setLaptopMode(mode)
    controlsVisible = false
  }

  func prepareForInput() {
    guard let media, status == .connected else { return }
    renderer?.prioritizeRemoteInput()
    playback?.prioritizeInput()
    if inputPriorityTask == nil {
      inputPriorityTask = Task {
        await media.prioritizeInput()
        if self.media === media { self.inputPriorityTask = nil }
      }
    }
  }

  @discardableResult private func write(_ command: Command) -> Bool {
    guard let connection else { return false }
    do {
      try connection.send(command: command)
      switch command {
      case .pointer, .click, .key, .insertText, .scroll: prepareForInput()
      default: break
      }
      #if REMOTE_MEASUREMENT
        switch command {
        case .resize, .resizeRetina: renderer?.zoomMeasurement.sentResize()
        default: break
        }
      #endif
      return true
    } catch Failure.Configuration, Failure.Unsupported {
      notice = "This computer cannot apply that input or display setting."
    } catch Failure.Limit {
      notice = "The input is too large to send."
    } catch Failure.Backpressure {
      notice = "The computer is catching up. Repeat the last input."
    } catch {
      status = .failed(Failure.message(for: error))
      connection.disconnect()
    }
    return false
  }
  func paste(_ text: String) {
    guard text.utf8.count <= 1_048_576 else {
      notice = "The text is too large to send."
      return
    }
    guard text.unicodeScalars.allSatisfy({ $0.value <= 255 }) else {
      notice = "This connection’s clipboard cannot send some of these characters."
      return
    }
    send(.clipboard(text: text))
  }
  func trustComputer(fingerprint: String) {
    guard let profile else { return }
    trustFingerprint = nil
    let requestedGeneration = generation
    Task {
      do {
        try await store.saveTrustedKey(fingerprint, for: profile)
        guard generation == requestedGeneration else { return }
        connect(profile)
      } catch {
        guard generation == requestedGeneration else { return }
        status = .failed(error.localizedDescription)
      }
    }
  }
  func finishSession() {
    guard status == .connected else {
      disconnect()
      return
    }
    send(.releaseInput)
    canvas?.releaseFocus()
    status = .disconnecting
    slider.cancel()
    guard canResize, let originalSize else {
      closeViewer()
      return
    }
    desiredMode = DesktopMode(logical: originalSize)
    applyDesiredSize()
  }

  private func closeViewer() {
    cancelResize()
    write(.finish)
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

  private func stopMedia() {
    videoPixels = nil
    #if REMOTE_MEASUREMENT
      retiredDecodedFrames += media?.decodedFrameCount ?? 0
    #endif
    playback = nil
    inputPriorityTask?.cancel()
    inputPriorityTask = nil
    renderer?.mediaClock = nil
    audioPreferenceTask?.cancel()
    audioPreferenceTask = nil
    videoTask?.cancel()
    videoTask = nil
    if let media { Task { await media.stop() } }
    media = nil
  }
  func disconnect() {
    stopMedia()
    // End the input session while the canvas is still visible. Hiding a
    // first responder during SwiftUI reconciliation can stall the main thread.
    canvas?.releaseFocus()
    generation = UUID()
    task?.cancel()
    task = nil
    connection?.disconnect()
    connection = nil
    status = .disconnected
    trustFingerprint = nil
    showKeyboard = false
    laptopInput = nil
    controlsVisible = false
    pointer = DesktopPointer()
    remoteClipboard = ""
    cancelResize()
    desktopReady = false
    remoteSize = CGSize(width: 1, height: 1)
    renderer?.clear()
  }
  /// Scene visibility affects presentation. The authenticated connection belongs to the session.
  func setViewerVisible(_ visible: Bool) {
    guard viewerVisible != visible else { return }
    viewerVisible = visible
    connection?.setViewerVisible(visible: visible)
    renderer?.setViewerVisible(visible)
    applyAudioPreference()
    if visible {
      if let pendingMode { armResizeDeadline(pendingMode) }
      if let pane { updateDisplay(pane) }
      if status == .connected, profile?.usesMacMedia == false { send(.refresh) }
    } else {
      if status == .disconnecting {
        closeViewer()
        return
      }
      if status == .connected { write(.releaseInput) }
      slider.cancel()
      resizeDeadline?.cancel()
      canvas?.releaseFocus()
    }
  }
  func forgetComputer() {
    disconnect()
    profile = nil
  }
  func updateDisplay(_ pane: DesktopPane) {
    guard viewerVisible else { return }
    if self.pane != pane {
      fittingPane = true
      self.pane = pane
    }
    updateRenderScale(pane)
    guard trackingZoom == nil, status == .connected, resizeToWindow, canResize else { return }
    let mode = displayMode(for: pane)
    desiredMode = mode
    applyDesiredSize()
  }

  private func displayMode(for pane: DesktopPane) -> DesktopMode {
    modeHistory.preferred(pane.displayMode(at: displayZoom), resizingPane: fittingPane)
  }

  private func applyDesiredSize() {
    guard
      (viewerVisible && status == .connected)
        || status == .disconnecting, canResize,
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
    guard desiredMode != resize.rejected || status == .disconnecting else { return }
    if desiredMode.pixels == remoteSize,
      desiredMode == (confirmedMode ?? DesktopMode(logical: remoteSize))
    {
      if status == .disconnecting {
        closeViewer()
      } else if !resizeToWindow {
        cancelResize()
      }
      return
    }
    if originalSize == nil { originalSize = remoteSize }
    guard let command = desiredMode.command else {
      notice = "This desktop size cannot be requested."
      if status == .disconnecting { closeViewer() }
      return
    }
    if write(command) { waitForResize(desiredMode) }
  }

  private func confirmResize(at size: CGSize, picture: CGSize?) {
    // Restoring the host on disconnect only needs its layout acknowledgement.
    // The canvas has already stopped presenting by this point.
    if status == .disconnecting, !awaitingModeAnnouncement, let pendingMode,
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
      if self.status == .disconnecting {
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
      notice = "This computer kept its current display size."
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
}

import MetalKit
import OSLog
import Observation

@MainActor @Observable
final class SessionModel: DesktopDisplayHost {
  let display: SessionDisplay
  var displayActivity: DisplayActivity {
    switch status {
    case .connected: .connected
    case .disconnecting: .restoring
    default: .inactive
    }
  }
  /// What the Mac shows in this session.
  private(set) var source = DisplaySource.virtual
  /// The displays of the current Mac.
  private(set) var macDisplays: [MacDisplay] = []
  private(set) var videoIsHDR = false
  var usesMacMedia: Bool { profile?.usesMacMedia == true && source.hasVideo }
  func requestVideoKeyframe() { media.playback?.requestKeyframe() }
  func reportDisplayNotice(_ message: String) { notice = message }

  enum Status: Equatable {
    case disconnected, connecting, connected, reconnecting, waitingForMedia, disconnecting
    case failed(SessionFailure)
  }
  var viewing: Bool {
    switch status {
    case .connected, .connecting, .reconnecting, .waitingForMedia: true
    case .disconnected, .disconnecting, .failed: false
    }
  }

  private(set) var status: Status = .disconnected {
    didSet {
      if !viewing { bookmark = nil }
      externalDisplay.isWanted = viewing
      updatePictureInPicture()
    }
  }
  private(set) var bookmark: SessionBookmark? {
    didSet {
      if let windowID { bookmarks[windowID] = bookmark?.data }
    }
  }
  @ObservationIgnored private let bookmarks: SessionBookmarks
  @ObservationIgnored private var windowID: String?
  private(set) var viewerVisible = true
  private(set) var profile: ComputerProfile?
  private(set) var videoPixels: CGSize?
  private(set) var desktopReady = false { didSet { updatePictureInPicture() } }
  @ObservationIgnored let externalDisplay = ExternalDisplay()
  @ObservationIgnored let pictureInPicture = PictureInPicture()
  var usesPictureInPicture: Bool {
    get { preferences.pictureInPicture }
    set {
      preferences.pictureInPicture = newValue
      updatePictureInPicture()
    }
  }
  var audioMuted: Bool { preferences.audioMuted }
  @ObservationIgnored private let media = SessionMedia()
  private var audioInterrupted = false
  var soundEnabled: Bool { !audioMuted && !audioInterrupted }
  /// iOS suspends a hidden app and can then close its sockets. Playing the
  /// Mac's sound keeps the app running and the desktop connected.
  var playsInBackground: Bool {
    status == .connected && usesMacMedia && (soundEnabled || pictureInPicture.isActive)
  }
  /// Someone sees the desktop, in the app or in a Picture in Picture window.
  private var streamVisible: Bool { viewerVisible || pictureInPicture.isActive }
  @ObservationIgnored private let backgroundTime = BackgroundTime()
  @ObservationIgnored private var hiddenLimit: Task<Void, Never>?
  @ObservationIgnored private(set) var connectionGeneration: UInt64 = 0
  #if REMOTE_MEASUREMENT
    var measurementConnectionID: String { "\(generation.uuidString)/\(connectionGeneration)" }
    var measurementPlayback: MacMediaPlayback? { media.player }
    var measurementDecodedFrames: UInt64 { media.decodedFrames }
  #endif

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
    media.setMuted(!soundEnabled || pictureInPicture.isPaused)
  }
  var clipboard: ClipboardOrder {
    didSet {
      if clipboard.seen != oldValue.seen { preferences.seenClipboard = clipboard.seen }
    }
  }
  var sharesClipboard: Bool {
    get { preferences.sharesClipboard }
    set { preferences.sharesClipboard = newValue }
  }
  private(set) var notice: String?
  var trustFingerprint: String?
  var showKeyboard = false
  var desktopTouchMode: DesktopTouchMode {
    get { preferences.touchMode }
    set { preferences.touchMode = newValue }
  }
  var laptopInput: LaptopInputMode?
  var controlsVisible = false
  var modifiers = ModifierLatch()
  let files: FileDownloads
  let uploads: FileUploads
  @ObservationIgnored var pointer = DesktopPointer()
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
  @ObservationIgnored private let connections: SessionConnections
  @ObservationIgnored private var generation = UUID()
  @ObservationIgnored private let store: ProfileStore
  @ObservationIgnored private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Weitweg", category: "Session")

  private let preferences: SessionPreferences
  init(
    store: ProfileStore, defaults: UserDefaults = .standard,
    connections: SessionConnections = SessionConnections()
  ) {
    self.store = store
    self.connections = connections
    bookmarks = SessionBookmarks(defaults: defaults)
    preferences = SessionPreferences(defaults: defaults)
    clipboard = ClipboardOrder(seen: preferences.seenClipboard)
    display = SessionDisplay(preferences: preferences)
    let ids = TransferIDs()
    files = FileDownloads(ids: ids)
    uploads = FileUploads(ids: ids)
    display.host = self
    pictureInPicture.changed = { [weak self] in self?.pictureInPictureChanged() }
    uploads.send = { [weak self] command in
      guard let self, status == .connected else { return false }
      return write(command)
    }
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
    active.permitsVideo = { [weak display] size in
      display?.permitsPicture(size) == true
    }
    active.videoSizeChanged = { [weak self] size in
      guard let self else { return }
      display.sourcePictureChanged(size)
    }
    active.layoutPresented = { [weak self] _, _ in
      guard let self, status == .connected, !desktopReady else { return }
      desktopReady = true
      bookmark = profile.map(SessionBookmark.init)
    }
    active.setViewerVisible(viewerVisible)
    active.frameRate.enabled = showFPS
    active.mediaClock = media.player?.clock
    self.canvas = canvas
    return active
  }

  /// Attach the model to this window before resolving any saved computer.
  func bindWindow(_ id: String) {
    windowID = id
    if profile != nil { bookmarks[id] = bookmark?.data }
  }

  /// Window attachment, activation and profile loading may arrive in any order.
  /// Assign the profile synchronously before starting any asynchronous work.
  func restore(from profiles: [ComputerProfile]?) {
    guard viewerVisible, profile == nil, let windowID, let profiles else { return }
    guard let data = bookmarks[windowID] else {
      if bookmark != nil { forgetComputer() }
      return
    }
    guard let saved = SessionBookmark.resolve(data, in: profiles) else {
      forgetComputer()
      return
    }
    open(saved, restoring: true)
  }

  func connect(_ profile: ComputerProfile) {
    guard !viewing || self.profile != profile else { return }
    open(profile, restoring: false)
  }

  private func open(_ profile: ComputerProfile, restoring: Bool) {
    resetSession()
    modifiers.clear()
    if !restoring { clipboard.forgetPhoneCopy() }
    display.connected(to: profile.id)
    self.profile = profile
    source = profile.security == .apple ? preferences.displaySource(for: profile.id) : .virtual
    let source = self.source
    let usesMacMedia = self.usesMacMedia
    bookmark = restoring ? SessionBookmark(profile) : nil
    audioInterrupted = false
    status = .connecting
    notice = nil
    let generation = self.generation
    task = connections.start(for: profile) { [weak self, store] in
      var opened: Connection?
      do {
        try Task.checkCancellation()
        let access = try await store.connectionAccess(for: profile, restoring: restoring)
        try Task.checkCancellation()
        let initialMode = usesMacMedia ? self?.display.initialMode : nil
        let config = ConnectionConfig(
          host: profile.host, port: profile.port,
          security: profile.security.connectionSecurity, highPerformance: usesMacMedia,
          initialMode: initialMode.map {
            VirtualDisplayMode(
              logicalSize: DesktopSize(
                width: UInt16($0.logical.width), height: UInt16($0.logical.height)),
              retina: $0.retina)
          }, display: source,
          pixelFormat: profile.pixelFormat,
          trustedServerKey: access.trustedKey,
          username: profile.username,
          password: access.password, caPem: profile.caPEM,
          connectTimeoutMs: 10_000, messageTimeoutMs: 30_000)
        let connection = try await Task.detached { try Connection(configuration: config) }.value
        opened = connection
        if let media = self?.attach(connection, generation: generation) {
          while !Task.isCancelled {
            let event = try await media.nextEvent(from: connection)
            guard let self, self.generation == generation,
              try await self.receive(event, from: connection, generation: generation)
            else { break }
          }
        } else {
          connection.disconnect()
        }
      } catch {
        if let self, self.generation == generation, !Task.isCancelled {
          self.stopMedia()
          self.files.connectionEnded()
          self.uploads.connectionEnded()
          self.status = .failed(SessionFailure(error))
          self.connection = nil
          if let failure = error as? Failure {
            self.logger.error("Connection failed: \(String(describing: failure), privacy: .public)")
          } else {
            self.logger.error("Connection failed")
          }
        }
      }
      // Cancellation of the viewer must not cancel the teardown acknowledgement.
      if let opened { await Task { await opened.releaseAndDisconnect() }.value }
    }
    if task == nil { status = .failed(.setup(.alreadyViewing)) }
  }

  private func attach(_ connection: Connection, generation: UUID) -> SessionMedia? {
    guard !Task.isCancelled, self.generation == generation else { return nil }
    connection.setViewerVisible(visible: streamVisible)
    self.connection = connection
    return media
  }

  isolated deinit {
    task?.cancel()
    hiddenLimit?.cancel()
    connection?.disconnect()
    media.stop()
  }

  func send(_ command: Command) {
    guard viewerVisible, status == .connected else { return }
    write(command)
  }
  func sendKeystroke(_ keysym: UInt32) {
    modifiers.apply(to: [
      .key(keysym: keysym, pressed: true), .key(keysym: keysym, pressed: false),
    ]).forEach(send)
  }
  /// Press a complete shortcut, independent of modifiers tapped on screen.
  func press(_ keys: [UInt32]) {
    if keys.count == 2, keys[0] == DesktopModifier.command.keysym,
      let key = Unicode.Scalar(keys[1])
    {
      prepareClipboard(forCommand: String(key))
    }
    for key in keys { send(.key(keysym: key, pressed: true)) }
    for key in keys.reversed() { send(.key(keysym: key, pressed: false)) }
  }
  func type(_ text: String) {
    if modifiers.modifiers.contains(.command) { prepareClipboard(forCommand: text) }
    modifiers.apply(toText: text).forEach(send)
  }
  func click(x: UInt16, y: UInt16, button: PointerButton) {
    modifiers.apply(to: [.click(x: x, y: y, button: button)]).forEach(send)
  }

  /// The files go to this device instead of the place under the pointer. Escape
  /// ends the drag on the Mac, so call this before releasing the button.
  func saveDraggedFiles() {
    let downloads = files.save()
    guard !downloads.isEmpty else { return }
    let escape: UInt32 = 0xff1b
    send(.key(keysym: escape, pressed: true))
    send(.key(keysym: escape, pressed: false))
    for download in downloads where !write(download) {
      if case .download(let id, _, _) = download { _ = files.failed(id, .refused) }
    }
  }
  func cancelDownloads() {
    for command in files.cancel() { write(command) }
  }

  /// Another source needs a new connection. The Mac's own displays return only
  /// after it has removed the one it created for this session.
  func show(_ source: DisplaySource) {
    guard let profile, source != self.source else { return }
    preferences.setDisplaySource(source, for: profile.id)
    open(profile, restoring: false)
  }

  private func updatePictureInPicture() {
    let enabled =
      usesPictureInPicture && viewing && usesMacMedia
      && (desktopReady || pictureInPicture.isActive)
    if enabled, !pictureInPicture.isEnabled { media.preparePictureInPicture() }
    pictureInPicture.isEnabled = enabled
  }

  private func pictureInPictureChanged() {
    connection?.setViewerVisible(visible: streamVisible)
    applyAudioPreference()
    if !viewerVisible { limitHiddenSession() }
  }

  func toggleKeyboard() { canvas?.toggleKeyboard() }

  func selectLaptopInput(_ mode: LaptopInputMode) {
    guard laptopInput != nil else { return }
    canvas?.setLaptopMode(mode)
    controlsVisible = false
  }

  func prepareForInput() {
    guard status == .connected, media.player != nil else { return }
    renderer?.prioritizeRemoteInput()
    media.prioritizeInput()
  }

  @discardableResult func write(_ command: Command) -> Bool {
    guard let connection else { return false }
    do {
      try connection.send(command: command)
      switch command {
      case .pointer, .click, .key, .insertText, .scroll: prepareForInput()
      default: break
      }
      #if REMOTE_MEASUREMENT
        switch command {
        case .resize: renderer?.zoomMeasurement.sentResize()
        default: break
        }
      #endif
      return true
    } catch {
      if let failure = error as? Failure, let message = failure.notice(for: command) {
        notice = message
        return false
      }
      status = .failed(SessionFailure(error))
      connection.disconnect()
    }
    return false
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
        status = .failed(SessionFailure(error))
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
    display.restore()
  }

  private func stopMedia() {
    videoPixels = nil
    renderer?.mediaClock = nil
    media.stop()
  }
  func disconnect() {
    resetSession()
    status = .disconnected
  }

  /// The system may reclaim a hidden scene. Keep its bookmark, not a second socket.
  func relinquishHiddenSession() {
    guard !viewerVisible, viewing else { return }
    guard bookmark != nil else {
      disconnect()
      return
    }
    resetSession()
    profile = nil
    status = .reconnecting
  }

  private func resetSession() {
    stopMedia()
    // End the input session while the canvas is still visible. Hiding a
    // first responder during SwiftUI reconciliation can stall the main thread.
    canvas?.releaseFocus()
    generation = UUID()
    task?.cancel()
    task = nil
    connection?.disconnect()
    connection = nil
    trustFingerprint = nil
    showKeyboard = false
    laptopInput = nil
    controlsVisible = false
    pointer = DesktopPointer()
    clipboard.disconnected()
    files.connectionEnded()
    uploads.connectionEnded()
    display.reset()
    desktopReady = false
    macDisplays = []
    pictureInPicture.isEnabled = false
    renderer?.clear()
  }

  /// A forgotten session ends after a while, unless its window shows it.
  private func limitHiddenSession() {
    hiddenLimit?.cancel()
    guard viewing, !pictureInPicture.isActive else { return }
    hiddenLimit = Task { [weak self] in
      do { try await Task.sleep(for: BackgroundTime.limit) } catch { return }
      self?.relinquishHiddenSession()
    }
  }
  /// Scene visibility affects presentation. The authenticated connection belongs to the session.
  func setViewerVisible(_ visible: Bool) {
    guard viewerVisible != visible else { return }
    viewerVisible = visible
    if visible { pictureInPicture.stop() }
    connection?.setViewerVisible(visible: streamVisible)
    renderer?.setViewerVisible(visible)
    media.setViewerVisible(visible)
    canvas?.visibilityChanged()
    clipboardVisibilityChanged()
    hiddenLimit?.cancel()
    if visible {
      backgroundTime.end()
      display.resume()
      if status == .connected, !usesMacMedia { send(.refresh) }
    } else {
      if viewing { backgroundTime.begin() }
      limitHiddenSession()
      if status == .disconnecting {
        display.closeViewer()
        return
      }
      if status == .connected { write(.releaseInput) }
      display.suspend()
      canvas?.releaseFocus()
    }
  }
  func forgetComputer() {
    disconnect()
    profile = nil
  }
  private func receive(_ event: Event, from connection: Connection, generation: UUID) async throws
    -> Bool
  {
    switch event {
    case .trustRequired(let fingerprint):
      trustFingerprint = fingerprint
      status = .disconnected
      connection.disconnect()
      return false
    case .state(let state):
      return receive(state)
    case .desktopGeometry(let width, let height, let canResize, let requested):
      display.receivedGeometry(
        width: width, height: height, canResize: canResize, requested: requested)
    case .displays(let displays):
      // A session with its own display first gets the ones it replaces.
      if source != .virtual || macDisplays.isEmpty { macDisplays = displays }
    case .hdrUnsustained: display.stopHDR()
    case .mediaStarted(let width, let height, let tiles, let canResize, let hdr, let playback):
      videoIsHDR = hdr
      if status == .waitingForMedia { status = .connected }
      stopMedia()
      display.setSource(size: CGSize(width: Int(width), height: Int(height)), resizable: canResize)
      if let pane = display.pane { display.updateDisplay(pane) }
      try await self.media.start(
        width: width, height: height, tiles: tiles, playback: playback,
        muted: !self.soundEnabled,
        installed: { self.renderer?.mediaClock = $0.clock },
        show: { [weak self] image in
          guard let self, self.generation == generation else { return }
          await self.displayVideo(image, generation: generation)
        })
    case .mediaClock, .mediaPackets:
      // A retired media receiver can leave an event queued during reconnect.
      break
    case .frame(let frame):
      try await receive(frame, generation: generation)
    case .clipboard(let text): receiveClipboard(text)
    case .draggedFiles(let paths):
      // The Mac also announces a drag that this device started.
      files.announced(uploads.holdsPointer ? [] : paths)
    case .downloadProgress(let id, let received, let total):
      files.progressed(id, received: received, total: total)
    case .downloaded(let id, let path, let complete):
      files.arrived(id, path: path, complete: complete)
    case .downloadFailed(let id, let failure):
      for command in files.failed(id, failure) { write(command) }
    case .filesDropped(let id, let folder): uploads.foundFolder(folder, for: id)
    case .uploadProgress(let id, let sent, let total):
      uploads.progressed(id, sent: sent, total: total)
    case .uploaded(let id, let failure): uploads.ended(id, failure)
    case .bell:
      UIAccessibility.post(
        notification: .announcement, argument: String(localized: "Remote computer alert"))
    case .resizeRejected:
      if status == .disconnecting {
        disconnect()
        return false
      }
      display.rejected()
    case .failed(let failure): throw failure
    }
    return true
  }

  private func receive(_ state: ConnectionState) -> Bool {
    switch state {
    case .connecting: status = .connecting
    case .connected:
      connectionGeneration += 1
      clipboard.connected()
      if status != .waitingForMedia { status = .connected }
    case .reconnecting, .waitingForMedia:
      if status == .disconnecting {
        disconnect()
        return false
      }
      stopMedia()
      files.connectionEnded()
      uploads.connectionEnded()
      display.reset(reconnecting: true)
      renderer?.clear()
      desktopReady = false
      status = state == .waitingForMedia ? .waitingForMedia : .reconnecting
    case .disconnected:
      stopMedia()
      files.connectionEnded()
      uploads.connectionEnded()
      if status == .disconnecting {
        disconnect()
        return false
      }
      if case .failed = status { return false }
      status = .disconnected
      return false
    }
    logger.info("Connection state changed")
    return true
  }

  private func receive(_ frame: Frame, generation: UUID) async throws {
    if usesMacMedia || !viewerVisible { return }
    let size = CGSize(width: Int(frame.width), height: Int(frame.height))
    // A geometry announcement may precede its desktop pixels.
    if frame.patches.isEmpty {
      if display.remoteSize == size { display.setSource(size: size, resizable: frame.canResize) }
      return
    }
    if !desktopReady || display.remoteSize != size || display.canResize != frame.canResize {
      display.setSource(size: size, resizable: frame.canResize)
      if let pane = display.pane { display.updateDisplay(pane) }
    }
    if let renderer, display.acceptsPicture(size) {
      do {
        // The pane can change while the upload worker prepares the patches.
        try await renderer.upload(frame) { self.display.acceptsPicture(size) }
      } catch  where !viewerVisible { return }
    }
    guard self.generation == generation else { return }
    display.setSource(size: size, resizable: frame.canResize)
    display.confirmResize(at: size, picture: renderer?.viewport.remoteSize)
  }

  private func displayVideo(_ image: DecodedDesktop, generation: UUID) async {
    pictureInPicture.show(image, desktop: display.remoteSize)
    guard viewerVisible, let renderer else {
      if pictureInPicture.isActive { image.playback?.presented() }
      return
    }
    do {
      let desktopSize = display.remoteSize
      guard
        let pixels = try await renderer.displayVideo(
          image, desktopSize: desktopSize,
          acceptsPicture: display.acceptsPicture)
      else { return }
      guard self.generation == generation, !Task.isCancelled else { return }
      if videoPixels != pixels { videoPixels = pixels }
      display.confirmResize(at: desktopSize, picture: renderer.viewport.remoteSize)
    } catch {
      guard self.generation == generation, !Task.isCancelled else { return }
      if !viewerVisible { return }
      disconnect()
      status = .failed(SessionFailure(error))
      return
    }
  }

}

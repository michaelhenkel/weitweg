import CoreGraphics
import Foundation
import Observation

/// Numbers for copies in both directions. The Mac tells them apart by these.
@MainActor
final class TransferIDs {
  private var next: UInt32 = 1

  /// The first of consecutive numbers that no earlier copy has used.
  func reserve(_ count: Int) -> UInt32 {
    let count = UInt32(clamping: count)
    if next > .max - count { next = 1 }
    defer { next += count }
    return next
  }
}

/// Moves the Mac's pointer with its primary button held or released.
typealias HeldPointerMove = @MainActor (_ point: CGPoint, _ pressed: Bool) -> Void

/// Files on their way from this device to a folder on the Mac.
///
/// Weitweg never chooses that folder. It starts a drag on the Mac, drops it where
/// the user points and learns from the Mac which folder is there.
@MainActor @Observable
final class FileUploads {
  enum Picker { case files, photos }

  enum Phase: Equatable {
    case idle
    /// Reading the chosen files, which iCloud may have to download first.
    case preparing
    /// Waiting until the user points at a place on the Mac.
    case placing
    /// Files from another app hover over the desktop.
    case hovering
    /// Waiting for the Mac to name the folder and for the files to be read.
    case dropping
    case copying
    case finished
  }

  private(set) var phase = Phase.idle
  private(set) var name = ""
  /// Nil until the first part has been sent.
  private(set) var fraction: Double?
  /// The Mac's button is down for a file drag, so other input has to wait.
  private(set) var holdsPointer = false
  var picker: Picker?
  var problem: String?
  @ObservationIgnored var send: (Command) -> Bool = { _ in false }
  @ObservationIgnored private let ids: TransferIDs
  @ObservationIgnored private let root: URL
  @ObservationIgnored private let dropDelay: Duration
  @ObservationIgnored private var folder: URL?
  @ObservationIgnored private var files: [URL]?
  @ObservationIgnored private var remoteFolder: String?
  @ObservationIgnored private var drag: (id: UInt32, point: CGPoint, move: HeldPointerMove)?
  @ObservationIgnored private var dropped: UInt32?
  @ObservationIgnored private var upload: UInt32?
  @ObservationIgnored private var staging: Task<Void, Never>?
  @ObservationIgnored private var waiting: Task<Void, Never>?

  init(
    ids: TransferIDs, root: URL = FileUploads.temporaryRoot,
    dropDelay: Duration = .milliseconds(100)
  ) {
    self.ids = ids
    self.root = root
    self.dropDelay = dropDelay
  }

  nonisolated static let temporaryRoot = FileManager.default.temporaryDirectory
    .appending(path: "Uploads", directoryHint: .isDirectory)

  /// Read files into a new temporary folder, then ask where they should go.
  func prepare(_ load: @escaping @Sendable (URL) async throws -> [URL]) {
    guard phase == .idle || phase == .finished else { return }
    reset()
    phase = .preparing
    stage(load)
  }

  private func stage(_ load: @escaping @Sendable (URL) async throws -> [URL]) {
    let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    self.folder = folder
    staging = Task { [weak self] in
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = try await load(folder)
        guard !Task.isCancelled, let self else { return }
        guard !files.isEmpty else { throw CocoaError(.fileReadUnknown) }
        self.files = files
        name = Self.name(of: files.map(\.lastPathComponent))
        if phase == .preparing { phase = .placing } else { uploadIfReady() }
      } catch {
        guard !Task.isCancelled else { return }
        self?.fail(UploadFailure.unreadable.message)
      }
    }
  }

  static func name(of names: [String]) -> String {
    names.count == 1 ? names[0] : String(localized: "\(names.count) items")
  }

  // MARK: - Drop

  /// Drop the prepared files at this point of the Mac's desktop.
  func place(at point: CGPoint, move: @escaping HeldPointerMove) {
    guard phase == .placing, let files else { return }
    let items = files.map { DraggedItem(name: $0.lastPathComponent, isFolder: $0.hasDirectoryPath) }
    guard beginDrag(items, at: point, move: move) else { return }
    phase = .dropping
    waiting = Task { [weak self, dropDelay] in
      // Folders and windows accept a drop once the drag has moved over them.
      for step in 1...6 {
        do { try await Task.sleep(for: dropDelay) } catch { return }
        move(CGPoint(x: point.x + CGFloat(step % 2), y: point.y), true)
      }
      self?.release(at: point)
    }
  }

  /// Files from another app entered the desktop.
  func hover(_ items: [DraggedItem], at point: CGPoint, move: @escaping HeldPointerMove) -> Bool {
    guard phase == .idle || phase == .finished, !items.isEmpty else { return false }
    reset()
    guard beginDrag(items, at: point, move: move) else { return false }
    name = Self.name(of: items.map(\.name))
    phase = .hovering
    return true
  }

  func hoverMoved(to point: CGPoint) {
    guard phase == .hovering, let drag else { return }
    self.drag?.point = point
    drag.move(point, true)
  }

  func hoverEnded() {
    guard phase == .hovering else { return }
    reset()
  }

  func hoverDropped(at point: CGPoint, load: @escaping @Sendable (URL) async throws -> [URL]) {
    guard phase == .hovering else { return }
    phase = .dropping
    release(at: point)
    stage(load)
  }

  private func beginDrag(
    _ items: [DraggedItem], at point: CGPoint, move: @escaping HeldPointerMove
  ) -> Bool {
    let id = ids.reserve(1)
    holdsPointer = true
    // The Mac starts the drag at its pointer and drops with the next release.
    move(point, false)
    guard send(.beginFileDrag(id: id, items: items)) else {
      holdsPointer = false
      fail(UploadFailure.refused.message)
      return false
    }
    move(point, true)
    drag = (id, point, move)
    return true
  }

  private func release(at point: CGPoint) {
    guard let drag else { return }
    drag.move(point, true)
    drag.move(point, false)
    dropped = drag.id
    self.drag = nil
    holdsPointer = false
    waiting = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(20)) } catch { return }
      guard let self, remoteFolder == nil else { return }
      fail(
        String(
          localized: "The Mac does not accept files there. Choose the desktop or a Finder folder."))
    }
  }

  // MARK: - Copy

  func foundFolder(_ path: String, for id: UInt32) {
    guard id == dropped, phase == .dropping, remoteFolder == nil else { return }
    remoteFolder = path
    waiting?.cancel()
    uploadIfReady()
  }

  private func uploadIfReady() {
    guard phase == .dropping, upload == nil, let files, let remoteFolder else { return }
    let id = ids.reserve(files.count)
    upload = id
    phase = .copying
    let paths = files.map { $0.path(percentEncoded: false) }
    if !send(.upload(id: id, sources: paths, folder: remoteFolder)) {
      fail(UploadFailure.refused.message)
    }
  }

  func progressed(_ id: UInt32, sent: UInt64, total: UInt64) {
    guard id == upload, total > 0 else { return }
    fraction = min(1, Double(sent) / Double(total))
  }

  func ended(_ id: UInt32, _ failure: UploadFailure?) {
    guard id == upload else { return }
    upload = nil
    if let failure {
      fail(failure.message)
      return
    }
    let name = name
    reset()
    self.name = name
    phase = .finished
    waiting = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      if self?.phase == .finished { self?.reset() }
    }
  }

  func cancel() { reset() }

  func connectionEnded() {
    let interrupted = phase == .dropping || phase == .copying
    // The Mac ends its drag and its copy with the connection.
    drag = nil
    upload = nil
    reset()
    if interrupted { problem = String(localized: "The copy ended before everything arrived.") }
  }

  private func fail(_ message: String) {
    reset()
    problem = message
  }

  private func reset() {
    staging?.cancel()
    waiting?.cancel()
    if let drag {
      _ = send(.cancelFileDrag(id: drag.id))
      drag.move(drag.point, false)
    }
    if let upload { _ = send(.cancelUpload(id: upload)) }
    if let folder {
      Task.detached(priority: .utility) { [staging] in
        await staging?.value
        try? FileManager.default.removeItem(at: folder)
      }
    }
    staging = nil
    waiting = nil
    drag = nil
    dropped = nil
    upload = nil
    folder = nil
    files = nil
    remoteFolder = nil
    fraction = nil
    holdsPointer = false
    name = ""
    phase = .idle
  }
}

extension UploadFailure {
  var message: String {
    switch self {
    case .refused, .cancelled: String(localized: "The Mac could not store the files.")
    case .diskFull: String(localized: "The Mac’s disk is full.")
    case .notPermitted: String(localized: "You cannot save files in that folder on the Mac.")
    case .unreadable: String(localized: "This device could not read the files.")
    case .unconfirmed:
      String(localized: "The Mac did not confirm the files. Check them before deleting anything.")
    }
  }
}

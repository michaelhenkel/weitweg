import CoreGraphics
import Foundation
import Observation

/// Files that a drag on the Mac holds, and their way onto this device.
///
/// A drop on the save area starts one transfer. Its items arrive in a temporary
/// folder that stays until the user has chosen where to keep them.
@MainActor @Observable
final class FileDownloads {
  struct Transfer {
    fileprivate struct Progress {
      var received: UInt64 = 0
      var total: UInt64 = 0
    }
    let name: String
    fileprivate let folder: URL
    fileprivate var open: Set<UInt32>
    fileprivate var progress: [UInt32: Progress] = [:]
    fileprivate var files: [URL] = []
    fileprivate var complete = true
    fileprivate var failure: DownloadFailure?

    /// Nil until the Mac has told the size.
    var fraction: Double? {
      let total = progress.values.reduce(0) { $0 + Double($1.total) }
      guard total > 0 else { return nil }
      return min(1, progress.values.reduce(0) { $0 + Double($1.received) } / total)
    }
  }

  /// Copied files that wait for the user's choice.
  struct Arrival: Identifiable {
    var id: URL { folder }
    let files: [URL]
    fileprivate let folder: URL
    fileprivate let complete: Bool
  }

  private(set) var draggedPaths: [String] = []
  private(set) var isOverSaveArea = false
  private(set) var transfer: Transfer?
  private(set) var arrival: Arrival?
  var problem: String?
  /// Where files can be dropped, in window coordinates.
  @ObservationIgnored var saveArea = CGRect.null
  @ObservationIgnored private let ids: TransferIDs
  @ObservationIgnored private let root: URL

  init(ids: TransferIDs, root: URL = FileDownloads.temporaryRoot) {
    self.ids = ids
    self.root = root
  }

  nonisolated static let temporaryRoot = FileManager.default.temporaryDirectory
    .appending(path: "Downloads", directoryHint: .isDirectory)

  /// The app can be closed before the user has chosen a place.
  static func removeLeftovers() {
    let folders = [temporaryRoot, FileUploads.temporaryRoot]
    Task.detached(priority: .utility) {
      for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }
  }

  var draggedName: String { Self.name(of: draggedPaths) }

  private static func name(of paths: [String]) -> String {
    if paths.count == 1 { return (paths[0] as NSString).lastPathComponent }
    return String(localized: "\(paths.count) items")
  }

  /// The Mac announces a drag with its files and its end without any.
  func announced(_ paths: [String]) {
    // Finish one transfer before offering the next.
    draggedPaths = transfer == nil && arrival == nil ? paths : []
    if draggedPaths.isEmpty { isOverSaveArea = false }
  }

  func dragMoved(to point: CGPoint?) {
    let over = !draggedPaths.isEmpty && point.map(saveArea.contains) == true
    if over != isOverSaveArea { isOverSaveArea = over }
  }

  /// Returns the requests for the Mac, one per dragged item.
  func save() -> [Command] {
    let paths = draggedPaths
    announced([])
    guard !paths.isEmpty else { return [] }
    let folder = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    var commands: [Command] = []
    var open: Set<UInt32> = []
    do {
      for path in paths {
        let id = ids.reserve(1)
        // Items from different folders can have the same name.
        let place = folder.appending(path: String(id), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        open.insert(id)
        commands.append(
          .download(id: id, path: path, folder: place.path(percentEncoded: false)))
      }
    } catch {
      remove(folder)
      problem = DownloadFailure.storage.message
      return []
    }
    transfer = Transfer(name: Self.name(of: paths), folder: folder, open: open)
    return commands
  }

  func progressed(_ id: UInt32, received: UInt64, total: UInt64) {
    guard transfer?.open.contains(id) == true else { return }
    transfer?.progress[id] = .init(received: received, total: max(received, total))
  }

  func arrived(_ id: UInt32, path: String, complete: Bool) {
    guard transfer?.open.remove(id) != nil else { return }
    if let progress = transfer?.progress[id] {
      transfer?.progress[id]?.received = progress.total
    }
    transfer?.files.append(URL(filePath: path, directoryHint: .checkFileSystem))
    if !complete { transfer?.complete = false }
    finishIfDone()
  }

  /// Returns a request that stops the Mac from sending the rest.
  func failed(_ id: UInt32, _ failure: DownloadFailure) -> [Command] {
    guard transfer?.open.remove(id) != nil else { return [] }
    transfer?.failure = failure
    finishIfDone()
    return [.cancelDownload(id: id)]
  }

  func cancel() -> [Command] {
    guard let transfer else { return [] }
    self.transfer = nil
    remove(transfer.folder)
    return transfer.open.sorted().map { .cancelDownload(id: $0) }
  }

  func connectionEnded() {
    announced([])
    guard let transfer else { return }
    self.transfer = nil
    remove(transfer.folder)
    problem = DownloadFailure.incomplete.message
  }

  /// The user has stored the files or closed the sheet.
  func removeArrival() {
    guard let arrival else { return }
    self.arrival = nil
    remove(arrival.folder)
    if !arrival.complete {
      problem = String(localized: "Links inside the folder were left out. Everything else is here.")
    }
  }

  private func finishIfDone() {
    guard let transfer, transfer.open.isEmpty else { return }
    self.transfer = nil
    if let failure = transfer.failure { problem = failure.message }
    guard !transfer.files.isEmpty else {
      remove(transfer.folder)
      return
    }
    arrival = Arrival(files: transfer.files, folder: transfer.folder, complete: transfer.complete)
  }

  private func remove(_ folder: URL) {
    Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: folder) }
  }
}

extension DownloadFailure {
  var message: String {
    switch self {
    case .refused: String(localized: "The Mac could not read or send this item.")
    case .storage: String(localized: "This device could not store the item. Check its free space.")
    case .incomplete: String(localized: "The copy ended before everything arrived.")
    }
  }
}

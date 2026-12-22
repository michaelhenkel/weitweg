import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Reads files that the user picked or dropped into a temporary folder. The
/// system withdraws access to the originals soon after the choice.
enum UploadSources {
  /// Files with the same name can come from different places.
  private static func place(for name: String, index: Int, in folder: URL) throws -> URL {
    let slot = folder.appending(path: String(index), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
    return slot.appending(path: name)
  }

  static func copy(_ urls: [URL], into folder: URL) throws -> [URL] {
    try urls.enumerated().map { index, url in
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let target = try place(for: url.lastPathComponent, index: index, in: folder)
      var coordination: NSError?
      var result: Result<Void, any Error> = .failure(CocoaError(.fileReadUnknown))
      // This downloads an iCloud file and waits for apps that still write to it.
      NSFileCoordinator().coordinate(readingItemAt: url, error: &coordination) { readable in
        result = Result { try FileManager.default.copyItem(at: readable, to: target) }
      }
      if let coordination { throw coordination }
      try result.get()
      return URL(
        filePath: target.path(percentEncoded: false), directoryHint: .checkFileSystem)
    }
  }

  static func load(_ photos: [PhotosPickerItem], into folder: URL) async throws -> [URL] {
    var files: [URL] = []
    for (index, photo) in photos.enumerated() {
      guard let media = try await photo.loadTransferable(type: PickedMedia.self) else {
        throw CocoaError(.fileReadUnknown)
      }
      let target = try place(for: media.file.lastPathComponent, index: index, in: folder)
      try FileManager.default.moveItem(at: media.file, to: target)
      files.append(target)
    }
    return files
  }

  static func load(_ items: [DroppedFile], into folder: URL) async throws -> [URL] {
    var files: [URL] = []
    for (index, item) in items.enumerated() {
      let target = try place(for: item.item.name, index: index, in: folder)
      try await item.load(to: target)
      files.append(
        URL(
          filePath: target.path(percentEncoded: false), directoryHint: .checkFileSystem))
    }
    return files
  }
}

/// A photo or video as a file with its original name.
private struct PickedMedia: Transferable {
  let file: URL

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(importedContentType: .movie) { try PickedMedia(received: $0.file) }
    FileRepresentation(importedContentType: .image) { try PickedMedia(received: $0.file) }
  }

  /// The received file disappears once this returns.
  private init(received: URL) throws {
    let slot = FileUploads.temporaryRoot
      .appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
    file = slot.appending(path: received.lastPathComponent)
    try FileManager.default.copyItem(at: received, to: file)
  }
}

/// A file that another app offers in a drag.
struct DroppedFile: @unchecked Sendable {
  let item: DraggedItem
  private let type: UTType
  // The provider is thread safe, but not declared so.
  private let provider: NSItemProvider

  /// Text snippets and links have no file name and stay out.
  init?(_ provider: NSItemProvider) {
    let types = provider.registeredContentTypes
    guard let name = provider.suggestedName, !name.isEmpty,
      let type = types.first(where: { $0.conforms(to: .item) })
    else { return nil }
    let folder = type.conforms(to: .directory) && !type.conforms(to: .package)
    let suffix = type.preferredFilenameExtension
    let hasSuffix = !(name as NSString).pathExtension.isEmpty
    self.type = type
    self.provider = provider
    item = DraggedItem(
      name: (folder || hasSuffix ? name : suffix.map { "\(name).\($0)" } ?? name)
        .replacingOccurrences(of: "/", with: ":"),
      isFolder: folder)
  }

  func load(to target: URL) async throws {
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
      _ = provider.loadFileRepresentation(for: type) { file, _, error in
        done.resume(
          with: Result {
            guard let file else { throw error ?? CocoaError(.fileReadUnknown) }
            // The file disappears once this returns.
            try FileManager.default.copyItem(at: file, to: target)
          })
      }
    }
  }
}

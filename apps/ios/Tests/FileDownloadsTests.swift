import XCTest

@testable import Weitweg

@MainActor
final class FileDownloadsTests: XCTestCase {
  private var root: URL!
  private var files: FileDownloads!

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    files = FileDownloads(ids: TransferIDs(), root: root)
    files.saveArea = CGRect(x: 100, y: 10, width: 200, height: 60)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
  }

  /// Start a copy the way a drop does and return the ID and folder of each item.
  private func drop(_ paths: [String]) -> [(id: UInt32, folder: URL)] {
    files.announced(paths)
    files.dragMoved(to: CGPoint(x: 150, y: 30))
    XCTAssertTrue(files.isOverSaveArea)
    return files.save().compactMap {
      guard case .download(let id, _, let folder) = $0 else { return nil }
      return (id, URL(filePath: folder))
    }
  }

  private func isCancel(_ command: Command?, of id: UInt32) -> Bool {
    guard case .cancelDownload(let cancelled)? = command else { return false }
    return cancelled == id
  }

  func testOnlyAFileDragReachesTheSaveArea() {
    let inside = CGPoint(x: 150, y: 30)
    files.dragMoved(to: inside)
    XCTAssertFalse(files.isOverSaveArea)
    files.announced(["/Users/me/Report.pdf"])
    XCTAssertEqual(files.draggedName, "Report.pdf")
    files.dragMoved(to: CGPoint(x: 150, y: 90))
    XCTAssertFalse(files.isOverSaveArea)
    files.dragMoved(to: inside)
    XCTAssertTrue(files.isOverSaveArea)
    files.dragMoved(to: nil)
    XCTAssertFalse(files.isOverSaveArea)
    files.dragMoved(to: inside)
    // The Mac reports the end of the drag without files.
    files.announced([])
    XCTAssertFalse(files.isOverSaveArea)
    XCTAssertTrue(files.save().isEmpty)
    XCTAssertNil(files.transfer)
  }

  func testCopiedItemsWaitForTheUserInSeparateFolders() throws {
    let items = drop(["/a/Same.txt", "/b/Same.txt"])
    XCTAssertEqual(items.count, 2)
    XCTAssertNotEqual(items[0].folder, items[1].folder)
    XCTAssertNil(files.transfer?.fraction)
    files.progressed(items[0].id, received: 50, total: 100)
    files.progressed(items[1].id, received: 0, total: 100)
    XCTAssertEqual(try XCTUnwrap(files.transfer?.fraction), 0.25, accuracy: 0.001)
    // A second drag has to wait.
    files.announced(["/c/Other.txt"])
    XCTAssertTrue(files.draggedPaths.isEmpty)
    var stored: [URL] = []
    for item in items {
      let file = item.folder.appending(path: "Same.txt")
      try Data("text".utf8).write(to: file)
      files.arrived(item.id, path: file.path(percentEncoded: false), complete: true)
      stored.append(file)
    }
    XCTAssertNil(files.transfer)
    XCTAssertEqual(files.arrival?.files.map(\.path), stored.map(\.path))
    files.removeArrival()
    XCTAssertNil(files.arrival)
    XCTAssertNil(files.problem)
  }

  func testAFailureStopsTheMacAndKeepsWhatArrived() throws {
    let items = drop(["/a/Good.txt", "/a/Bad.txt"])
    let file = items[0].folder.appending(path: "Good.txt")
    files.arrived(items[0].id, path: file.path(percentEncoded: false), complete: false)
    XCTAssertTrue(isCancel(files.failed(items[1].id, .storage).first, of: items[1].id))
    XCTAssertEqual(files.problem, DownloadFailure.storage.message)
    XCTAssertEqual(files.arrival?.files.count, 1)
    XCTAssertTrue(files.failed(items[1].id, .storage).isEmpty)
    files.problem = nil
    files.removeArrival()
    XCTAssertNotNil(files.problem, "Missing links are reported.")
  }

  func testCancelAndALostConnectionEndTheCopy() {
    let first = drop(["/a/One.txt"])
    XCTAssertTrue(isCancel(files.cancel().first, of: first[0].id))
    XCTAssertNil(files.transfer)
    XCTAssertNil(files.problem)
    let second = drop(["/a/Two.txt"])
    XCTAssertNotEqual(first[0].id, second[0].id)
    files.connectionEnded()
    XCTAssertNil(files.transfer)
    XCTAssertEqual(files.problem, DownloadFailure.incomplete.message)
    files.arrived(second[0].id, path: "/late", complete: true)
    XCTAssertNil(files.arrival)
  }
}

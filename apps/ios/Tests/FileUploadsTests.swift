import UniformTypeIdentifiers
import XCTest

@testable import Weitweg

@MainActor
final class FileUploadsTests: XCTestCase {
  /// What reaches the Mac, in order.
  private enum Step: Equatable {
    case pointer(CGPoint, Bool)
    case begin([String])
    case cancelDrag
    case upload([String], String)
    case cancelUpload
  }

  private var root: URL!
  private var uploads: FileUploads!
  private var steps: [Step] = []
  private var dragID: UInt32 = 0
  private var uploadID: UInt32 = 0
  private let place = CGPoint(x: 40, y: 50)

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    uploads = FileUploads(ids: TransferIDs(), root: root, dropDelay: .milliseconds(1))
    steps = []
    uploads.send = { [unowned self] command in
      switch command {
      case .beginFileDrag(let id, let items):
        dragID = id
        steps.append(.begin(items.map { $0.name + ($0.isFolder ? "/" : "") }))
      case .cancelFileDrag: steps.append(.cancelDrag)
      case .upload(let id, let sources, let folder):
        uploadID = id
        steps.append(.upload(sources.map { ($0 as NSString).lastPathComponent }, folder))
      case .cancelUpload: steps.append(.cancelUpload)
      default: XCTFail("unexpected command")
      }
      return true
    }
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func move(_ point: CGPoint, _ pressed: Bool) { steps.append(.pointer(point, pressed)) }

  private func wait(for phase: FileUploads.Phase) async throws {
    for _ in 0..<500 where uploads.phase != phase { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(uploads.phase, phase)
  }

  private func waitForDrop() async throws {
    for _ in 0..<500 where uploads.holdsPointer { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertFalse(uploads.holdsPointer)
  }

  /// Two files with one name and a folder, as the pickers deliver them.
  private func makeSources() throws -> [URL] {
    let source = root.appending(path: "source")
    var urls: [URL] = []
    for folder in ["a", "b"] {
      let place = source.appending(path: folder)
      try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
      let file = place.appending(path: "Same.txt")
      try Data(folder.utf8).write(to: file)
      urls.append(file)
    }
    urls.append(URL(filePath: source.appending(path: "a").path(percentEncoded: false)))
    return urls
  }

  func testChosenFilesGoWhereTheUserTaps() async throws {
    let sources = try makeSources()
    uploads.prepare { try UploadSources.copy(sources, into: $0) }
    XCTAssertEqual(uploads.phase, .preparing)
    try await wait(for: .placing)
    XCTAssertTrue(steps.isEmpty, "The Mac learns nothing before the tap.")
    uploads.place(at: place, move: move)
    XCTAssertTrue(uploads.holdsPointer)
    XCTAssertEqual(
      steps,
      [.pointer(place, false), .begin(["Same.txt", "Same.txt", "a/"]), .pointer(place, true)]
    )
    try await waitForDrop()
    XCTAssertEqual(steps.last, .pointer(place, false))
    XCTAssertEqual(
      steps.dropFirst().filter { $0 == .pointer(place, false) }.count, 1,
      "An early release would drop the files too soon.")
    uploads.foundFolder("/Users/me/Other", for: dragID + 1)
    XCTAssertEqual(uploads.phase, .dropping)
    uploads.foundFolder("/Users/me/Desktop", for: dragID)
    XCTAssertEqual(uploads.phase, .copying)
    XCTAssertEqual(steps.last, .upload(["Same.txt", "Same.txt", "a"], "/Users/me/Desktop"))
    XCTAssertNotEqual(uploadID, dragID)
    uploads.progressed(uploadID, sent: 1, total: 4)
    XCTAssertEqual(uploads.fraction, 0.25)
    uploads.ended(uploadID, nil)
    XCTAssertEqual(uploads.phase, .finished)
    XCTAssertNil(uploads.problem)
  }

  func testFilesFromAnotherAppFollowTheFinger() async throws {
    let sources = try makeSources()
    let item = DraggedItem(name: "Same.txt", isFolder: false)
    XCTAssertTrue(uploads.hover([item], at: place, move: move))
    XCTAssertFalse(uploads.hover([item], at: place, move: move))
    uploads.hoverMoved(to: CGPoint(x: 60, y: 70))
    uploads.hoverDropped(at: CGPoint(x: 61, y: 71)) {
      try UploadSources.copy([sources[0]], into: $0)
    }
    // The end of the system's drag must not cancel the drop.
    uploads.hoverEnded()
    XCTAssertEqual(uploads.phase, .dropping)
    XCTAssertEqual(steps.last, .pointer(CGPoint(x: 61, y: 71), false))
    // The Mac can answer before the files have been read.
    uploads.foundFolder("/Users/me/Desktop", for: dragID)
    try await wait(for: .copying)
    XCTAssertEqual(steps.last, .upload(["Same.txt"], "/Users/me/Desktop"))
    uploads.ended(uploadID, .diskFull)
    XCTAssertEqual(uploads.phase, .idle)
    XCTAssertEqual(uploads.problem, UploadFailure.diskFull.message)
  }

  func testLeavingAndCancellingReleaseTheMac() async throws {
    let item = DraggedItem(name: "Same.txt", isFolder: false)
    XCTAssertTrue(uploads.hover([item], at: place, move: move))
    uploads.hoverEnded()
    XCTAssertEqual(steps.suffix(2), [.cancelDrag, .pointer(place, false)])
    XCTAssertFalse(uploads.holdsPointer)

    let sources = try makeSources()
    uploads.prepare { try UploadSources.copy([sources[0]], into: $0) }
    try await wait(for: .placing)
    uploads.place(at: place, move: move)
    try await waitForDrop()
    uploads.foundFolder("/Users/me/Desktop", for: dragID)
    uploads.cancel()
    XCTAssertEqual(steps.last, .cancelUpload)
    XCTAssertEqual(uploads.phase, .idle)
    XCTAssertNil(uploads.problem)
  }

  func testAMissingFileAndALostConnectionAreReported() async throws {
    let missing = root.appending(path: "missing.txt")
    uploads.prepare { try UploadSources.copy([missing], into: $0) }
    try await wait(for: .idle)
    XCTAssertEqual(uploads.problem, UploadFailure.unreadable.message)
    uploads.problem = nil

    let sources = try makeSources()
    uploads.prepare { try UploadSources.copy([sources[0]], into: $0) }
    try await wait(for: .placing)
    uploads.place(at: place, move: move)
    let sent = steps.count
    uploads.connectionEnded()
    XCTAssertNotNil(uploads.problem)
    XCTAssertFalse(uploads.holdsPointer)
    XCTAssertEqual(steps.count, sent, "A new connection must not receive old commands.")
  }

  func testDraggedFilesKeepTheirNames() {
    func provider(_ name: String?, _ type: UTType) -> NSItemProvider {
      let provider = NSItemProvider()
      provider.suggestedName = name
      provider.registerFileRepresentation(for: type) { done in
        done(nil, false, CocoaError(.fileReadUnknown))
        return nil
      }
      return provider
    }
    XCTAssertEqual(DroppedFile(provider("Report.pdf", .pdf))?.item.name, "Report.pdf")
    XCTAssertEqual(DroppedFile(provider("IMG_1", .jpeg))?.item.name, "IMG_1.jpeg")
    XCTAssertEqual(DroppedFile(provider("a/b", .png))?.item.name, "a:b.png")
    XCTAssertEqual(DroppedFile(provider("Trip", .folder))?.item.isFolder, true)
    XCTAssertNil(DroppedFile(provider(nil, .plainText)), "A text snippet is not a file.")
  }
}

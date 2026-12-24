import CoreImage
import CoreVideo
import XCTest

@testable import Weitweg

/// Checks which displays and which dynamic range a real Mac sends. Prints only
/// sizes, formats and levels, never pixels or names.
final class MacPictureTests: XCTestCase {
  private struct Seen: Sendable {
    var displays: [[MacDisplay]] = []
    var layouts: [String] = []
    var hdr: [Bool] = []
    var pictures: [String] = []
  }

  @MainActor
  private func watch(
    _ configuration: ConnectionConfig, seconds: Double,
    afterFirstPicture commands: [Command] = []
  ) async throws -> Seen {
    let connection = try await Task.detached { try Connection(configuration: configuration) }.value
    let playback = try MacMediaPlayback(muted: true)
    let pictures = Task { () -> [String] in
      var seen: [String] = []
      var levels: [Int] = []
      var next = commands
      for await image in playback.images {
        image.playback?.presented()
        let text = Self.describe(image.buffer)
        if image.isHDR { levels = Self.levels(image.buffer) }
        if seen.last != text { seen.append(text) }
        if !next.isEmpty { Self.send(next, to: connection) }
        next = []
      }
      if !levels.isEmpty { seen.append("levels \(levels) nits") }
      return seen
    }
    let limit = Task {
      try await Task.sleep(for: .seconds(seconds))
      connection.disconnect()
    }
    defer { limit.cancel() }
    var seen = Seen()
    var askedInStandard = configuration.highPerformance
    do {
      loop: while true {
        switch try await connection.nextEvent() {
        case .displays(let displays): seen.displays.append(displays)
        case .desktopGeometry(let width, let height, let canResize, _):
          seen.layouts.append("\(width)x\(height) resizable \(canResize)")
        case .frame(let frame):
          if !frame.patches.isEmpty, !askedInStandard {
            askedInStandard = true
            Self.send(commands, to: connection)
          }
          let text = "\(frame.width)x\(frame.height) frame"
          if seen.layouts.last != text { seen.layouts.append(text) }
        case .mediaStarted(let width, let height, let tiles, _, let hdr, let feedback):
          seen.hdr.append(hdr)
          await playback.start(width: width, height: height, tiles: tiles, playback: feedback)
        case .mediaPackets(let kind, let batch):
          await playback.receive(try batch.datagrams(), kind: kind)
        case .failed(let failure): throw failure
        case .state(.disconnected): break loop
        default: continue
        }
      }
    } catch Failure.Closed {}
    await playback.stop()
    seen.pictures = await pictures.value
    await connection.releaseAndDisconnect()
    return seen
  }

  /// macOS ignores the pointer for a moment after a session starts.
  private static func send(_ commands: [Command], to connection: Connection) {
    Task {
      do {
        try await Task.sleep(for: .seconds(1.5))
        for command in commands { try connection.send(command: command) }
      } catch { XCTFail("Could not send a command: \(error)") }
    }
  }

  /// The most common levels of an HDR picture in nits, brightest first.
  private static func levels(_ buffer: CVPixelBuffer) -> [Int] {
    guard let space = CGColorSpace(name: CGColorSpace.displayP3_PQ) else { return [] }
    let picture = CIImage(cvPixelBuffer: buffer)
    let (columns, rows) = (96, 64)
    let small = picture.samplingNearest().transformed(
      by: CGAffineTransform(
        scaleX: CGFloat(columns) / picture.extent.width, y: CGFloat(rows) / picture.extent.height))
    var pixels = [SIMD4<Float>](repeating: .zero, count: columns * rows)
    CIContext().render(
      small, toBitmap: &pixels, rowBytes: 16 * columns,
      bounds: CGRect(x: 0, y: 0, width: columns, height: rows), format: .RGBAf, colorSpace: space)
    let nits = pixels.map { pixel in
      let code = pow(pixel.y, 32 / 2523)
      let light = max(code - 3424 / 4096, 0) / (2413 / 128 - 2392 / 128 * code)
      return Int((10_000 * pow(light, 16384 / 2610)).rounded())
    }
    let counts = Dictionary(grouping: nits, by: \.self).mapValues(\.count)
    return counts.sorted { $0.value > $1.value }.prefix(6).map(\.key).sorted(by: >)
  }

  /// The format, the primaries and the transfer function.
  private static func describe(_ buffer: CVPixelBuffer) -> String {
    let format = CVPixelBufferGetPixelFormatType(buffer)
    let name = String(
      decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: format >> $0) }, as: UTF8.self)
    let transfer =
      CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String ?? "none"
    let primaries =
      CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String ?? "none"
    let size = CVImageBufferGetCleanRect(buffer).size
    return "\(name) \(Int(size.width))x\(Int(size.height)) \(primaries) \(transfer)"
  }

  private func report(_ name: String, _ seen: Seen) {
    for displays in seen.displays {
      let list = displays.map {
        "\($0.logicalSize.width)x\($0.logicalSize.height) at \($0.area)\($0.isMain ? " main" : "")"
      }
      print("DUO \(name) displays \(list)")
    }
    print("DUO \(name) layouts \(seen.layouts)")
    print("DUO \(name) hdr \(seen.hdr)")
    print("DUO \(name) pictures \(seen.pictures)")
  }

  @MainActor
  func testDisplaySources() async throws {
    let saved = try await MacSessionTests.savedMac()
    for (name, source, video) in [
      ("virtual", DisplaySource.virtual, true), ("main", .main, true),
      ("main-standard", .main, false), ("all-standard", .all, false),
    ] {
      var configuration = saved
      configuration.display = source
      configuration.highPerformance = video
      if source == .virtual {
        configuration.initialMode = VirtualDisplayMode(
          logicalSize: DesktopSize(width: 1200, height: 800), retina: false)
      }
      let seen = try await watch(configuration, seconds: 6)
      report(name, seen)
      XCTAssertFalse(seen.layouts.isEmpty)
    }
  }

  /// Moves the pointer to one point on each display. A Mac with two displays
  /// must show it there, wherever the displays are.
  @MainActor
  func testSeveralDisplays() async throws {
    var configuration = try await MacSessionTests.savedMac()
    configuration.display = .main
    let displays = try await watch(configuration, seconds: 3).displays.last ?? []
    guard displays.count > 1, let other = displays.first(where: { !$0.isMain }) else {
      throw XCTSkip("Connect a second display to the Mac.")
    }
    for (name, source, video, size) in [
      ("main", DisplaySource.main, true, nil), ("main-standard", .main, false, nil),
      ("other", .display(area: other.area), false, other.logicalSize), ("all", .all, false, nil),
    ] as [(String, DisplaySource, Bool, DesktopSize?)] {
      configuration.display = source
      configuration.highPerformance = video
      let seen = try await watch(
        configuration, seconds: 5,
        afterFirstPicture: [
          .pointerControl(active: true),
          .pointer(
            x: 100, y: 50, buttons: PointerButtons(primary: false, middle: false, secondary: false)),
          .pointerControl(active: false),
        ])
      report(name, seen)
      if let size {
        XCTAssertEqual(seen.layouts.last, "\(size.width)x\(size.height) frame")
      }
    }
  }

  @MainActor
  func testHighDynamicRange() async throws {
    var configuration = try await MacSessionTests.savedMac()
    configuration.highPerformance = true
    let size = DesktopSize(width: 1200, height: 800)
    configuration.initialMode = VirtualDisplayMode(logicalSize: size, retina: false)
    let seen = try await watch(
      configuration, seconds: 12,
      afterFirstPicture: [
        .resize(mode: VirtualDisplayMode(logicalSize: size, retina: true, hdr: true))
      ])
    report("hdr", seen)
    XCTAssertEqual(seen.hdr.last, true)
  }
}

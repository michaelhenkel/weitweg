#if REMOTE_MEASUREMENT
  import Metal
  import UIKit
  import XCTest

  @testable import Weitweg

  @MainActor
  final class VideoReplayTests: XCTestCase {
    private final class MovieController: UIViewController {
      var orientations: UIInterfaceOrientationMask = .all
      override var supportedInterfaceOrientations: UIInterfaceOrientationMask { orientations }
    }

    private func makeDisplay() throws -> (UIWindow, DesktopRenderer) {
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let window = UIWindow(windowScene: scene)
      let controller = UIViewController()
      let surface = DesktopSurface()
      controller.view = surface
      window.rootViewController = controller
      window.makeKeyAndVisible()
      surface.layoutIfNeeded()
      let renderer = try DesktopRenderer(view: surface)
      XCTAssertGreaterThan(surface.bounds.width, 1)
      XCTAssertGreaterThan(surface.metalLayer.drawableSize.height, 1)
      renderer.viewport.resize(view: surface.bounds.size, remote: renderer.viewport.remoteSize)
      renderer.setActive(true)
      return (window, renderer)
    }

    func testVideoOnPhysicalMacConnection() async throws {
      guard FrameRate.isSupported,
        let host = ProcessInfo.processInfo.environment["REMOTE_TEST_HOST"]
      else { throw XCTSkip("Select a saved Mac and run on a physical device.") }
      let store = ProfileStore()
      let profiles = try await store.load().filter { $0.host == host && $0.security == .apple }
      let profile = try XCTUnwrap(profiles.count == 1 ? profiles.first : nil)
      let identity = try await store.trustedKey(for: profile)
      let reduced = ProcessInfo.processInfo.environment["REMOTE_VIDEO_COLOR"] == "565"
      let configuration = ConnectionConfig(
        host: profile.host, port: profile.port, security: .apple,
        pixelFormat: reduced ? .rgb565 : .rgb888,
        trustedServerKey: try XCTUnwrap(identity), username: profile.username,
        password: try await store.password(for: profile), caPem: Data(),
        connectTimeoutMs: 10000, messageTimeoutMs: 15000)
      let (window, renderer) = try makeDisplay()
      defer {
        renderer.setActive(false)
        window.isHidden = true
      }
      renderer.frameRate.enabled = true
      let connection = try await Task.detached { try Connection(configuration: configuration) }
        .value
      defer { connection.disconnect() }
      let deadline = Task {
        try await Task.sleep(for: .seconds(65))
        connection.disconnect()
      }
      defer { deadline.cancel() }

      var requested = false
      var finishing = false
      var start: TimeInterval?
      var samples: [(time: TimeInterval, milliseconds: Double)] = []
      let trackMarkers = ProcessInfo.processInfo.environment["REMOTE_TEST_VIDEO_MARKERS"] == "1"
      var marker = VideoFrameMarker()
      var frameMarkers: [Int?] = []
      var displayedMarkers: [Int] = []
      var validMarkers = 0
      var lastSequence: UInt64 = 0
      renderer.videoFramePresented = { sequence, time, milliseconds in
        guard sequence > lastSequence else { return }
        lastSequence = sequence
        if let start, time >= start + 2, time < start + 14 {
          samples.append((time, milliseconds))
          if trackMarkers, sequence <= UInt64(frameMarkers.count),
            let code = frameMarkers[Int(sequence - 1)]
          {
            validMarkers += 1
            if displayedMarkers.last != code { displayedMarkers.append(code) }
          }
        }
      }
      while !Task.isCancelled {
        switch try await connection.nextEvent() {
        case .frame(let frame) where !frame.patches.isEmpty && !finishing:
          if !requested {
            guard frame.canResize else { continue }
            requested = true
            if frame.width != 1920 || frame.height != 1080 {
              try connection.send(command: .resize(width: 1920, height: 1080))
            }
          }
          guard frame.width == 1920 && frame.height == 1080 else { continue }
          if trackMarkers {
            guard frameMarkers.count < 8192 else {
              XCTFail("Replay exceeded its frame budget")
              return
            }
            frameMarkers.append(marker.read(frame))
          }
          try await renderer.upload(frame)
          let now = CACurrentMediaTime()
          if let start {
            if now >= start + 14 {
              finishing = true
              try connection.send(command: .finish)
            }
          } else {
            start = now
            print("VIDEO_PHYSICAL_BEGIN")
          }
        case .resizeRejected:
          XCTFail("The Mac declined the 1080p display")
          return
        case .failed(let failure):
          print("VIDEO_PROTOCOL_FAILURE \(failure)")
          throw failure
        case .state(.disconnected):
          XCTAssertTrue(finishing)
          guard samples.count >= 2 else {
            XCTFail("Too few confirmed presentations")
            return
          }
          if trackMarkers {
            print(
              "VIDEO_SOURCE changes=\(displayedMarkers.count) recognized=\(validMarkers)/\(samples.count)"
            )
            XCTAssertGreaterThan(
              validMarkers, samples.count / 2, "The frame marker must be visible on the shared Mac."
            )
          }
          let durations = samples.map(\.milliseconds).sorted()
          let intervals = zip(samples, samples.dropFirst()).map { ($1.time - $0.time) * 1000 }
            .sorted()
          func percentile(_ values: [Double], _ fraction: Double) -> Double {
            values[Int(ceil(Double(values.count) * fraction)) - 1]
          }
          print(
            String(
              format:
                "VIDEO_PHYSICAL draws=%d fps=%.2f render_ms_p50=%.2f render_ms_p95=%.2f gap_ms_p50=%.2f gap_ms_p95=%.2f",
              samples.count, Double(samples.count) / 12, percentile(durations, 0.5),
              percentile(durations, 0.95), percentile(intervals, 0.5), percentile(intervals, 0.95)))
          return
        default: continue
        }
      }
    }

    func testNativeMovieCadence() async throws {
      let env = ProcessInfo.processInfo.environment
      guard FrameRate.isSupported, env["REMOTE_TEST_VIDEO_MARKERS"] == "1",
        let host = env["REMOTE_TEST_HOST"]
      else { throw XCTSkip("Play the marked movie on the saved Mac and select a physical Duo.") }
      let store = ProfileStore()
      let profiles = try await store.load().filter { $0.host == host && $0.security == .apple }
      var profile = try XCTUnwrap(profiles.count == 1 ? profiles.first : nil)
      if let address = env["REMOTE_MOVIE_ROUTE_HOST"] {
        let identity = try await store.trustedKey(for: profile)
        _ = try XCTUnwrap(identity, "The alternate route must reach the pinned Mac.")
        profile.host = address
      }
      profile.highPerformance = true
      let defaults = UserDefaults.standard
      let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
      if let value = env["REMOTE_MOVIE_ZOOM"].flatMap(Double.init),
        DesktopPane.supportedZoom.contains(CGFloat(value))
      {
        defaults.setVolatileDomain(
          arguments.merging(["remote.displayZoom": value]) { _, next in next },
          forName: UserDefaults.argumentDomain)
      }
      defer { defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain) }
      let session = SessionModel(store: store)
      let canvas = CanvasContainer(
        session: session, configuration: CanvasConfiguration(session: session))
      let scene = try XCTUnwrap(
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      let window = UIWindow(windowScene: scene)
      let controller = MovieController()
      let landscape = env["REMOTE_MOVIE_LANDSCAPE"] == "1"
      if landscape { controller.orientations = .landscape }
      controller.view = canvas
      window.rootViewController = controller
      window.makeKeyAndVisible()
      if landscape { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) }
      defer {
        window.isHidden = true
        if landscape { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .all)) }
        session.disconnect()
      }
      let renderer = try XCTUnwrap(session.renderer)
      session.connect(profile)
      canvas.setNeedsLayout()
      canvas.layoutIfNeeded()
      let ready = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            canvas.update(configuration: CanvasConfiguration(session: session))
            guard session.desktopReady, !landscape || canvas.bounds.width > canvas.bounds.height
            else { return false }
            if session.display.resizeToWindow, session.display.canResize,
              let pane = session.display.pane
            {
              return session.display.logicalSize == pane.pixels(at: session.display.displayZoom)
            }
            return true
          }
        }, object: nil)
      await fulfillment(of: [ready], timeout: 20)
      canvas.update(configuration: CanvasConfiguration(session: session))
      renderer.frameRate.enabled = true
      var identities: [UInt64: Int] = [:]
      var times: [TimeInterval] = []
      var durations: [Double] = []
      var sequences: [UInt64] = []
      var drawn: Set<UInt64> = []
      var lastSequence: UInt64 = 0
      if env["REMOTE_MOVIE_VERIFY_PROFILE_CHANGE"] == "1" {
        let firstPlayback = try XCTUnwrap(session.measurementPlayback)
        let size = session.display.remoteSize
        let resumed = XCTNSPredicateExpectation(
          predicate: NSPredicate { _, _ in
            MainActor.assumeIsolated {
              guard let current = session.measurementPlayback else { return false }
              return current !== firstPlayback && session.display.remoteSize == size
                && current.decodedFrameCount >= 5
            }
          }, object: nil)
        await fulfillment(of: [resumed], timeout: 20)
      }
      let measureChange = env["REMOTE_MOVIE_INCLUDE_PROFILE_CHANGE"] == "1"
      if !measureChange { try await Task.sleep(for: .seconds(2)) }
      let sampledPlayback = try XCTUnwrap(session.measurementPlayback)
      await sampledPlayback.beginMeasurement()
      let first = CACurrentMediaTime()
      let connection = session.connectionGeneration
      let decoded = session.measurementDecodedFrames
      let initialSize = session.display.remoteSize
      var ticks: [UInt64: (TimeInterval, TimeInterval, TimeInterval, Int)] = [:]
      if env["REMOTE_MOVIE_TRACE"] == "1" {
        renderer.movieTick = { id, received, target, period, depth in
          ticks[id] = (received, target, period, depth)
        }
      }
      renderer.videoDrawCompleted = { id, _ in drawn.insert(id) }
      renderer.sampleVideoTexture = { id, texture, command in
        VideoFrameMarker.sample(texture, in: command) { code in
          if let code { identities[id] = code }
        }
      }
      renderer.videoFramePresented = { id, time, milliseconds in
        guard id > lastSequence, (first..<(first + 12)).contains(time) else { return }
        lastSequence = id
        times.append(time)
        durations.append(milliseconds)
        sequences.append(id)
      }
      try await Task.sleep(for: .seconds(12))
      renderer.movieTick = nil
      renderer.videoDrawCompleted = nil
      renderer.sampleVideoTexture = nil
      renderer.videoFramePresented = nil
      if let sample = await sampledPlayback.endMeasurement(),
        session.measurementPlayback === sampledPlayback
      {
        print(
          String(
            format:
              "MOVIE input_pictures=%d source_worst_ms=%.2f reception_worst_ms=%.2f swift_unpack_us_per_batch=%.2f",
            sample.pictures, sample.longestSourceInterval, sample.longestArrivalInterval,
            Double(sample.unpackNanos) / 1000 / Double(max(1, sample.batches))))
      }
      if measureChange {
        XCTAssertFalse(
          session.measurementPlayback === sampledPlayback,
          "The sample must span an accepted profile change at the same desktop size.")
      }
      let totalDecoded = session.measurementDecodedFrames
      let stable =
        session.status == .connected && session.connectionGeneration == connection
        && session.display.remoteSize == initialSize
      let size = session.display.resolutionText
      session.finishSession()
      let closed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated { session.status == .disconnected }
        }, object: nil)
      await fulfillment(of: [closed], timeout: 12)
      guard stable, totalDecoded >= decoded else {
        return XCTFail("The Mac display size or VNC connection changed during the sample.")
      }
      let completed = totalDecoded - decoded
      var previousCode: Int?
      var changes: [TimeInterval] = []
      for (sequence, time) in zip(sequences, times) {
        if let t = ticks[sequence] {
          print(String(format: "MOVIE_TICK %.6f %.6f %.6f %.6f %d", t.0, t.1, time, t.2, t.3))
        }
        if let code = identities[sequence], code != previousCode {
          changes.append(time)
          previousCode = code
        }
      }
      print(
        "MOVIE size=\(size) decoded=\(completed) marked=\(identities.count) drawn=\(drawn.count) presented=\(times.count) distinct=\(changes.count)"
      )
      guard changes.count > 60 else { return XCTFail("The source frame marker must be visible.") }
      guard times.count > 1 else { return XCTFail("The movie did not present.") }
      XCTAssertGreaterThanOrEqual(
        Double(times.count), 0.94 * Double(completed),
        "The renderer lost more than 6% of the pictures supplied by the decoder.")
      let fps = try XCTUnwrap(
        env["REMOTE_MOVIE_FPS"].flatMap(Int.init), "Supply the marked clip’s frame rate.")
      guard [24, 25, 30, 60].contains(fps) else { return XCTFail("Unsupported source frame rate.") }
      XCTAssertGreaterThanOrEqual(
        Double(changes.count), 0.98 * Double(12 * fps),
        "More than 2% of numbered pictures missed the display.")
      let gaps = zip(changes, changes.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
      let latency = durations.sorted()
      func percentile(_ values: [Double], _ fraction: Double) -> Double {
        values[Int(ceil(Double(values.count) * fraction)) - 1]
      }
      let frameBudget = 1000 / Double(fps)
      let longest = try XCTUnwrap(gaps.last)
      let p99 = percentile(gaps, 0.99)
      print(String(format: "MOVIE worst_gap_ms=%.2f p99_gap_ms=%.2f", longest, p99))
      XCTAssertLessThanOrEqual(p99, 1.6 * frameBudget, "Uneven playback at the 99th percentile.")
      XCTAssertLessThanOrEqual(longest, 2.1 * frameBudget, "Visible playback stall.")
      print(
        String(
          format: "MOVIE frame_gap_ms p50=%.2f p95=%.2f render_ms p50=%.2f p95=%.2f",
          percentile(gaps, 0.5), percentile(gaps, 0.95), percentile(latency, 0.5),
          percentile(latency, 0.95)))
    }

    func testMotionStreamThroughMetal() async throws {
      let environment = ProcessInfo.processInfo.environment
      guard let port = environment["REMOTE_VIDEO_PORT"].flatMap(UInt16.init),
        let certificate = environment["REMOTE_VIDEO_CA"],
        let count = environment["REMOTE_VIDEO_FRAMES"].flatMap(Int.init), (2...3600).contains(count)
      else { throw XCTSkip("Start the loopback video replay fixture.") }
      let (window, renderer) = try makeDisplay()
      defer {
        renderer.setActive(false)
        window.isHidden = true
      }
      let finished = expectation(description: "GPU completes the final video frame")
      var samples: [UInt64: TimeInterval] = [:]
      renderer.videoDrawCompleted = { sequence, time in
        guard sequence > 0, samples[sequence] == nil else { return }
        samples[sequence] = time
        if sequence == UInt64(count) { finished.fulfill() }
      }
      let config = ConnectionConfig(
        host: "localhost", port: port, security: .tls, pixelFormat: .rgb888, trustedServerKey: nil,
        username: "",
        password: "", caPem: Data(certificate.utf8), connectTimeoutMs: 5000, messageTimeoutMs: 15000
      )
      let connection = try await Task.detached { try Connection(configuration: config) }.value
      defer { connection.disconnect() }
      let deadline = Task {
        try await Task.sleep(for: .seconds(Double(count) / 60 + 20))
        connection.disconnect()
      }
      defer { deadline.cancel() }
      var received: [TimeInterval] = []
      var frames = 0
      while frames < count {
        switch try await connection.nextEvent() {
        case .frame(let frame) where !frame.patches.isEmpty:
          received.append(CACurrentMediaTime())
          XCTAssertEqual(frame.patches.count, 1)
          try await renderer.upload(frame)
          frames += 1
        case .failed(let failure): throw failure
        case .state(.disconnected):
          XCTFail("Stream ended at frame \(frames)")
          return
        default: continue
        }
      }
      await fulfillment(of: [finished], timeout: 5)
      for (sequence, time) in samples.sorted(by: { $0.key < $1.key }) {
        print("VIDEO_DRAW \(sequence) \(time) \(received[Int(sequence) - 1])")
      }
    }
  }

  /// The diagnostic movie uses eight binary cells and an inverted copy.
  /// A partly updated marker has no value until both rows agree.
  private struct VideoFrameMarker {
    private var cells = [Bool?](repeating: nil, count: 16)
    /// Read only the sixteen diagnostic cells from the converted texture.
    /// Decoder IOSurfaces can use GPU-compressed formats with no CPU rows.
    private struct Readback: @unchecked Sendable { let buffer: any MTLBuffer }

    static func sample(
      _ texture: any MTLTexture, in command: any MTLCommandBuffer,
      report: @escaping @MainActor @Sendable (Int?) -> Void
    ) {
      let pitch = 256
      guard let buffer = texture.device.makeBuffer(length: pitch * 16, options: .storageModeShared),
        let blit = command.makeBlitCommandEncoder()
      else { return }
      let scale = min(Double(texture.width) / 1920, Double(texture.height) / 1080)
      let left = (Double(texture.width) - 1920 * scale) / 2
      let top = (Double(texture.height) - 1080 * scale) / 2
      for index in 0..<16 {
        let x = Int(left + Double(728 + index % 8 * 64) * scale)
        let y = Int(top + Double(index < 8 ? 500 : 574) * scale)
        blit.copy(
          from: texture, sourceSlice: 0, sourceLevel: 0,
          sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
          sourceSize: MTLSize(width: 1, height: 1, depth: 1),
          to: buffer, destinationOffset: index * pitch, destinationBytesPerRow: pitch,
          destinationBytesPerImage: pitch)
      }
      blit.endEncoding()
      let readback = Readback(buffer: buffer)
      command.addCompletedHandler { result in
        guard result.status == .completed else { return }
        let bytes = readback.buffer.contents().assumingMemoryBound(to: UInt8.self)
        var value = 0
        for bit in 0..<8 {
          let upper = bytes[bit * pitch + 1]
          let lower = bytes[(bit + 8) * pitch + 1]
          if upper > 205 && lower < 50 {
            value |= 1 << bit
          } else if upper >= 50 || lower <= 205 {
            return
          }
        }
        guard value < 240 else { return }
        let code = value
        Task { @MainActor in report(code) }
      }
    }

    mutating func read(_ frame: Frame) -> Int? {
      for patch in frame.patches {
        for index in cells.indices {
          let x = 728 + (index % 8) * 64 - Int(patch.x)
          let y = (index < 8 ? 500 : 574) - Int(patch.y)
          guard x >= 0, y >= 0, x < Int(patch.width), y < Int(patch.height) else { continue }
          let offset = 4 * (y * Int(patch.width) + x)
          let pixel = patch.pixels[offset..<offset + 3]
          cells[index] =
            pixel.allSatisfy { $0 < 40 } ? false : pixel.allSatisfy { $0 > 215 } ? true : nil
        }
      }
      var value = 0
      for bit in 0..<8 {
        guard let upper = cells[bit], let lower = cells[8 + bit], upper != lower else { return nil }
        if upper { value |= 1 << bit }
      }
      return value < 240 ? value : nil
    }
  }
#endif

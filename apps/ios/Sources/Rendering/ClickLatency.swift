#if REMOTE_MEASUREMENT
  import Metal
  import QuartzCore

  /// Compiled only in the measurement build. Samples a small grid in the Mac
  /// fixture's corner. Only marker color classes and timing leave the renderer.
  @MainActor
  final class ClickLatency {
    nonisolated static let enabled =
      ProcessInfo.processInfo.arguments.contains("--measure-taps")
      || ProcessInfo.processInfo.arguments.contains("--measure-first-presentation")
    var report: ((String) -> Void)?
    var firstMarker: ((CGPoint) -> Void)?
    private let pitch = 8
    private let columns = 128
    private let rows = 128
    private var colors = [UInt8](repeating: 0, count: 128 * 128)
    private var firstPresentation: TimeInterval?
    private var firstMarkerIssued = false
    private var markerPresentation: TimeInterval?
    private var marker: (index: Int, revision: UInt64)?
    private var hasDetail = false
    private var ticket:
      (anchors: [Int], color: UInt8, down: TimeInterval, up: TimeInterval, dispatch: TimeInterval)?
    private var responseRevision: UInt64?
    private var responseCommit: TimeInterval = 0
    private var samples = 0
    private let printMeasurements = ProcessInfo.processInfo.arguments.contains("--measure-taps")

    func reset() {
      colors = [UInt8](repeating: 0, count: columns * rows)
      firstPresentation = nil
      firstMarkerIssued = false
      markerPresentation = nil
      marker = nil
      hasDetail = false
      ticket = nil
      responseRevision = nil
      samples = 0
      report?("")
    }

    func touch(at point: CGPoint, down: TimeInterval, up: TimeInterval) {
      let x = Int(point.x) / pitch
      let y = Int(point.y) / pitch
      guard x >= 0, y >= 0, x < columns, y < rows, down > 0, up >= down else { return }
      let index = y * columns + x
      guard colors[index] == 1 || colors[index] == 2 else { return }
      // Choose solid pixels in the clicked half, clear of the remote cursor.
      // The white/black pointer can obscure the touched pixel after mouse-down.
      var anchors: [Int] = []
      let baseline = colors[index]
      for dy in [5, 10, -5, -10] where (0..<rows).contains(y + dy) {
        for dx in [-5, -9, 5] where (0..<columns).contains(x + dx) {
          let anchor = (y + dy) * columns + x + dx
          if colors[anchor] == baseline { anchors.append(anchor) }
        }
      }
      guard anchors.count >= 2 else { return }
      ticket = (anchors, baseline, down, up, CACurrentMediaTime())
      responseRevision = nil
      report?("awaiting-change \(x * pitch) \(y * pitch)")
    }

    func uploadCommitted(_ frame: Frame, revision: UInt64) {
      for patch in frame.patches {
        let x0 = Int(patch.x)
        let y0 = Int(patch.y)
        let width = Int(patch.width)
        let x1 = min(columns, (x0 + width + pitch - 1) / pitch)
        let y1 = min(rows, (y0 + Int(patch.height) + pitch - 1) / pitch)
        let startX = (x0 + pitch - 1) / pitch
        let startY = (y0 + pitch - 1) / pitch
        guard startX < x1, startY < y1 else { continue }
        for y in startY..<y1 {
          for x in startX..<x1 {
            let offset = 4 * ((y * pitch - y0) * width + x * pitch - x0)
            let b = Int(patch.pixels[offset])
            let g = Int(patch.pixels[offset + 1])
            let r = Int(patch.pixels[offset + 2])
            hasDetail = hasDetail || max(r, g, b) > 80
            let color: UInt8 =
              g - r > 55 && g - b > 45
              ? 2 : r - g > 60 && b - g > 40 ? 1 : g - r > 50 && b - r > 75 ? 3 : 0
            let index = y * columns + x
            colors[index] = color
          }
        }
      }
      classify(revision: revision, at: CACurrentMediaTime())
    }

    func observeGrid(_ grid: any MTLBuffer, revision: UInt64, received: TimeInterval) {
      let samples = UnsafeBufferPointer(
        start: grid.contents().assumingMemoryBound(to: UInt8.self), count: colors.count)
      colors = Array(samples)
      hasDetail = colors.contains { $0 != 0 }
      classify(revision: revision, at: received)
    }

    private func classify(revision: UInt64, at time: TimeInterval) {
      if let ticket, responseRevision == nil {
        let changed: UInt8 = ticket.color == 1 ? 2 : 1
        if ticket.anchors.count(where: { colors[$0] == changed }) >= 2 {
          responseRevision = revision
          responseCommit = time
          report?("awaiting-presentation")
        }
      }
      if !firstMarkerIssued, firstMarker != nil, marker == nil {
        for y in 1..<(rows - 2) {
          for x in 3..<(columns - 2) {
            let i = y * columns + x
            let left = colors[i - 1]
            if (left == 1 || left == 2) && colors[i - 2] == left && colors[i] == 3
              && colors[i + 1] == 3 && colors[i + columns] == 3 && colors[i + columns - 2] == left
            {
              marker = (i - 2, revision)
              return
            }
          }
        }
      }
    }

    func submission(revision: UInt64, phase: String) {
      if let responseRevision, ticket != nil, revision >= responseRevision {
        report?(phase)
      }
    }

    func presented(
      revision: UInt64, at time: TimeInterval, queued: TimeInterval, acquired: TimeInterval,
      encoded: TimeInterval
    ) {
      guard time > 0 else {
        submission(revision: revision, phase: "timestamp-unavailable")
        return
      }
      guard revision > 0 else { return }
      if firstPresentation == nil {
        firstPresentation = time
        report?("presented")
      }
      if !firstMarkerIssued, let firstMarker {
        if let marker, marker.revision <= revision {
          firstMarkerIssued = true
          markerPresentation = time
          firstMarker(
            CGPoint(x: (marker.index % columns) * pitch, y: (marker.index / columns) * pitch))
        } else {
          report?(hasDetail ? "presented-detail" : "presented-dark")
        }
      }
      guard let responseRevision, revision >= responseRevision, let ticket,
        let firstPresentation, time >= ticket.up
      else { return }
      samples += 1
      let result = String(
        format: "%d %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f", samples,
        (time - ticket.down) * 1000,
        (time - ticket.up) * 1000, (ticket.down - firstPresentation) * 1000,
        markerPresentation.map { (ticket.down - $0) * 1000 } ?? 0,
        (ticket.dispatch - ticket.up) * 1000, (time - responseCommit) * 1000,
        (queued - responseCommit) * 1000, (acquired - queued) * 1000, (time - encoded) * 1000)
      report?(result)
      if printMeasurements { print("REMOTE_TAP \(result)") }
      self.ticket = nil
      self.responseRevision = nil
    }
  }
#endif

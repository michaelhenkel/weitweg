import Foundation

/// The renderer's drawing obligations. A change requests a draw, and at most
/// one draw is in flight. On hardware, the latest submitted revision is drawn
/// again if Metal has not reported its presentation by the targeted refresh.
/// A new drawable layer or visibility change starts a new generation, which
/// discards presentation reports from earlier draws.
struct DrawSchedule {
  private struct Submission {
    let revision: UInt64
    let expected: TimeInterval
  }

  private var requested = false
  private var unconfirmed: Submission?
  private(set) var inFlight = false
  /// When the content being drawn was queued. A retry keeps the original time.
  private(set) var queuedAt: TimeInterval = 0
  private(set) var generation: UInt64 = 0

  /// The display link must keep running.
  var hasWork: Bool { requested || unconfirmed != nil }

  /// Draw when content changed or the targeted refresh passed without a report.
  func isDue(at time: TimeInterval) -> Bool {
    requested || unconfirmed.map { time >= $0.expected } == true
  }

  mutating func request(queuedAt time: TimeInterval) {
    queuedAt = time
    requested = true
  }

  /// `expected` is the targeted refresh, or `nil` when no presentation report will arrive.
  mutating func submit(revision: UInt64, expected: TimeInterval?) {
    inFlight = true
    requested = false
    if let expected { unconfirmed = Submission(revision: revision, expected: expected) }
  }

  /// A failed draw leaves the content owed.
  mutating func complete(success: Bool) {
    inFlight = false
    if !success { requested = true }
  }

  /// Returns whether the report confirmed the revision still owed.
  mutating func confirm(revision: UInt64) -> Bool {
    guard unconfirmed?.revision == revision else { return false }
    unconfirmed = nil
    return true
  }

  mutating func startGeneration() {
    generation &+= 1
    unconfirmed = nil
  }
}

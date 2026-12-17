import QuartzCore
import UIKit

/// Decides when the text being typed has left the visible part of the desktop.
/// The Mac does not report the text cursor, and a clock, a status line or a
/// suggestion can change at the same time. While typing changes something in
/// view, that is taken for the text and the view stays where it is.
struct TypingFollow {
  /// The Mac's answer to a key can arrive after an unrelated change.
  private static let patience: TimeInterval = 0.4
  private static let pause: TimeInterval = 1
  private struct Absence {
    let firstKey: Int
    let since: TimeInterval
    var latest: TimeInterval
  }
  private var keys = 0
  private var absence: Absence?

  mutating func pressed() { keys += 1 }

  /// Returns the line to show after several keys changed nothing in view.
  /// `visible` is a part of the desktop in the same fractions as the change.
  mutating func lineToShow(_ change: DesktopChange, visible: CGRect, at time: TimeInterval)
    -> CGRect?
  {
    if change.centers.contains(where: visible.contains) {
      absence = nil
      return nil
    }
    guard let line = change.line else { return nil }
    guard var absence, time - absence.latest < Self.pause else {
      absence = Absence(firstKey: keys, since: time, latest: time)
      return nil
    }
    absence.latest = time
    self.absence = absence
    guard keys > absence.firstKey, time - absence.since >= Self.patience else { return nil }
    self.absence = nil
    return line
  }

  /// The translation that brings a line into view. `visible` has no margins.
  static func translation(toShow line: CGRect, in visible: CGRect) -> CGPoint {
    let area = visible.insetBy(dx: edge(visible.width), dy: edge(visible.height))
    var move = CGPoint.zero
    if line.maxX < area.minX || line.minX > area.maxX {
      // Leave more than half of the width for the text that follows.
      move.x = visible.minX + visible.width * 0.4 - line.maxX
    }
    if line.midY < area.minY || line.midY > area.maxY {
      let margin = min(DesktopLift.margin, visible.height / 4)
      move.y =
        line.midY > area.maxY
        ? visible.maxY - margin - line.maxY : visible.minY + margin - line.minY
    }
    return move
  }

  /// Text this close to the edge counts as leaving the view.
  static func edge(_ length: CGFloat) -> CGFloat { min(24, length / 8) }
}

/// Pans in small steps. The Metal viewport does not follow UIKit animations.
@MainActor
final class SmoothPan {
  private static let duration: TimeInterval = 0.25
  private let pan: (CGPoint) -> Void
  private var link: CADisplayLink?
  private var start: TimeInterval?
  private var distance = CGPoint.zero
  private var moved: CGFloat = 0

  init(pan: @escaping (CGPoint) -> Void) { self.pan = pan }

  func move(by distance: CGPoint) {
    stop()
    guard distance != .zero else { return }
    guard UIView.areAnimationsEnabled, !UIAccessibility.isReduceMotionEnabled else {
      pan(distance)
      return
    }
    self.distance = distance
    moved = 0
    start = nil
    let link = CADisplayLink(target: self, selector: #selector(step(_:)))
    link.add(to: .main, forMode: .common)
    self.link = link
  }

  func stop() {
    link?.invalidate()
    link = nil
  }

  @objc private func step(_ link: CADisplayLink) {
    let start = start ?? link.timestamp
    self.start = start
    let time = min(1, (link.targetTimestamp - start) / Self.duration)
    let progress = 1 - pow(1 - time, 3)
    pan(CGPoint(x: distance.x * (progress - moved), y: distance.y * (progress - moved)))
    moved = progress
    if time == 1 { stop() }
  }
}

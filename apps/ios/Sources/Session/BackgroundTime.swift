import UIKit

/// Asks iOS to let the app run for a short time after it is hidden. Only
/// playing audio can keep a connection open for longer.
@MainActor
final class BackgroundTime {
  /// A forgotten session must not use the battery and mobile data for hours.
  static let limit = Duration.seconds(15 * 60)

  private var task = UIBackgroundTaskIdentifier.invalid

  func begin() {
    guard task == .invalid else { return }
    task = UIApplication.shared.beginBackgroundTask(withName: "Keep desktop connected") {
      [weak self] in self?.end()
    }
  }

  func end() {
    guard task != .invalid else { return }
    UIApplication.shared.endBackgroundTask(task)
    task = .invalid
  }

  isolated deinit { end() }
}

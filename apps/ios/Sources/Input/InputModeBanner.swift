import UIKit

/// Names the new touch mode for a moment. The switch is otherwise invisible.
@MainActor
final class InputModeBanner: UIView {
  private let label = UILabel()
  private var hiding: Task<Void, Never>?

  init() {
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    alpha = 0
    backgroundColor = .secondarySystemBackground
    layer.cornerCurve = .continuous
    layer.cornerRadius = 14
    label.font = .preferredFont(forTextStyle: .headline)
    label.adjustsFontForContentSizeCategory = true
    label.textAlignment = .center
    label.numberOfLines = 0
    label.translatesAutoresizingMaskIntoConstraints = false
    addSubview(label)
    NSLayoutConstraint.activate([
      label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
      label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
      label.topAnchor.constraint(equalTo: topAnchor, constant: 12),
      label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
    ])
  }

  required init?(coder: NSCoder) { nil }

  func show(_ mode: DesktopTouchMode, in area: CGRect) {
    label.text =
      mode == .trackpad ? String(localized: "Trackpad") : String(localized: "Direct touch")
    let fitting = systemLayoutSizeFitting(
      CGSize(width: max(0, area.width - 40), height: 0),
      withHorizontalFittingPriority: .fittingSizeLevel, verticalFittingPriority: .fittingSizeLevel)
    bounds.size = CGSize(width: min(fitting.width, area.width - 40), height: fitting.height)
    center = CGPoint(x: area.midX, y: area.midY)
    UIAccessibility.post(notification: .announcement, argument: label.text)
    hiding?.cancel()
    UIView.animate(withDuration: 0.12) { self.alpha = 1 }
    hiding = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
      UIView.animate(withDuration: 0.25) { self?.alpha = 0 }
    }
  }
}

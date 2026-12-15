import SwiftUI
import UIKit

enum DesktopArrow: String, CaseIterable {
  case left, up, down, right

  var keysym: UInt32 {
    switch self {
    case .left: 0xff51
    case .up: 0xff52
    case .down: 0xff54
    case .right: 0xff53
    }
  }

  var label: LocalizedStringResource {
    switch self {
    case .left: "Left arrow"
    case .up: "Up arrow"
    case .down: "Down arrow"
    case .right: "Right arrow"
    }
  }
}

struct ArrowKeyRow: View {
  var includesReturn = false
  let press: (UInt32) -> Void

  var body: some View {
    HStack(spacing: 2) {
      ForEach(DesktopArrow.allCases, id: \.self) { arrow in
        key("arrow.\(arrow.rawValue)", label: arrow.label, symbol: arrow.keysym)
          .buttonRepeatBehavior(.enabled)
      }
      if includesReturn { key("return", label: "Return", symbol: 0xff0d) }
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.primary)
    .environment(\.layoutDirection, .leftToRight)
  }

  private func key(_ image: String, label: LocalizedStringResource, symbol: UInt32) -> some View {
    Button {
      press(symbol)
    } label: {
      Image(systemName: image)
        .frame(minWidth: 44, maxWidth: 64, minHeight: 44)
        .contentShape(Rectangle())
    }.accessibilityLabel(Text(label))
  }
}

@MainActor
final class KeyboardArrows: UIInputView {
  static let height: CGFloat = 48

  init(press: @escaping (UInt32) -> Void) {
    super.init(frame: .zero, inputViewStyle: .keyboard)
    let row = UIHostingConfiguration { ArrowKeyRow(press: press) }
      .margins(.all, 0).makeContentView()
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)
    NSLayoutConstraint.activate([
      row.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
      row.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
      row.topAnchor.constraint(equalTo: topAnchor),
      row.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  required init?(coder: NSCoder) { nil }
}

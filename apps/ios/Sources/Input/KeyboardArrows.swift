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
  var minimumWidth: CGFloat = 44
  let press: (UInt32) -> Void

  var body: some View {
    HStack(spacing: minimumWidth < 44 ? 0 : 2) {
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
        .frame(minWidth: minimumWidth, maxWidth: 64, minHeight: 44)
        .contentShape(Rectangle())
    }.accessibilityLabel(Text(label))
  }
}

/// Escape, Tab and modifiers that the iOS keyboard lacks. A tapped modifier
/// stays highlighted until the next key or click uses it. A line marks a lock.
struct SpecialKeyRow: View {
  let session: SessionModel
  var minimumWidth: CGFloat = 44
  let press: (UInt32) -> Void

  var body: some View {
    HStack(spacing: minimumWidth < 44 ? 0 : 2) {
      key("Escape") {
        press(0xff1b)
      } caption: {
        Text(verbatim: "esc")
      }
      key("Tab") {
        press(0xff09)
      } caption: {
        Text(verbatim: "tab")
      }
      ForEach(DesktopModifier.allCases, id: \.self) { modifier in
        let held = session.modifiers.modifiers.contains(modifier)
        let locked = session.modifiers.locked.contains(modifier)
        key(modifier.label) {
          session.modifiers.tap(modifier, at: CACurrentMediaTime())
        } caption: {
          Image(systemName: modifier.rawValue)
            .overlay(alignment: .bottom) {
              if locked { Capsule().frame(width: 18, height: 2).offset(y: 6) }
            }
        }
        .foregroundStyle(held ? Color(uiColor: .systemBackground) : .primary)
        .background(held ? Color.primary : .clear, in: .rect(cornerRadius: 8).inset(by: 4))
        .accessibilityAddTraits(held ? .isSelected : [])
        .accessibilityValue(locked ? Text("Locked") : Text(verbatim: ""))
        .accessibilityAction(named: Text("Lock")) { session.modifiers.lock(modifier) }
      }
    }
    .buttonStyle(.borderless)
    .foregroundStyle(.primary)
    .environment(\.layoutDirection, .leftToRight)
  }

  private func key(
    _ label: LocalizedStringResource, action: @escaping () -> Void,
    @ViewBuilder caption: () -> some View
  ) -> some View {
    Button(action: action) {
      caption()
        .lineLimit(1).minimumScaleFactor(0.5)
        .frame(minWidth: minimumWidth, maxWidth: 64, minHeight: 44, maxHeight: 44)
        .contentShape(Rectangle())
    }.accessibilityLabel(Text(label))
  }
}

/// All keys in one line. A narrow phone closes the gaps between them, and a
/// narrower window scrolls.
struct KeyboardKeyRow: View {
  static let compactWidth: CGFloat = 41
  let session: SessionModel
  let press: (UInt32) -> Void

  var body: some View {
    ViewThatFits(in: .horizontal) {
      keys()
      keys(minimumWidth: Self.compactWidth)
      ScrollView(.horizontal) { keys() }.scrollIndicators(.hidden)
    }
  }

  private func keys(minimumWidth: CGFloat = 44) -> some View {
    HStack(spacing: minimumWidth < 44 ? 0 : 2) {
      SpecialKeyRow(session: session, minimumWidth: minimumWidth, press: press)
      ArrowKeyRow(minimumWidth: minimumWidth, press: press)
    }.environment(\.layoutDirection, .leftToRight)
  }
}

/// The row lies on the desktop, outside the iOS keyboard. Its own background
/// keeps the keys readable whatever the remote computer shows.
struct KeyboardKeyBar: View {
  let session: SessionModel
  let press: (UInt32) -> Void

  var body: some View {
    KeyboardKeyRow(session: session, press: press)
      .background(Color(uiColor: .secondarySystemBackground), in: .rect(cornerRadius: 12))
  }
}

@MainActor
final class KeyboardArrows: UIInputView {
  static let height: CGFloat = 48

  init(session: SessionModel, press: @escaping (UInt32) -> Void) {
    super.init(frame: .zero, inputViewStyle: .keyboard)
    let row = UIHostingConfiguration { KeyboardKeyBar(session: session, press: press) }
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

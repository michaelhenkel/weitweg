import SwiftUI

/// Chooses between a display made for this device and the Mac's own displays.
struct DisplaySourcePicker: View {
  struct Choice: Identifiable, Equatable {
    let source: DisplaySource
    let title: String
    let detail: String?
    var id: DisplaySource { source }
  }

  let session: SessionModel

  var body: some View {
    ForEach(Self.choices(for: session.macDisplays, source: session.source)) { choice in
      let selected = choice.source == session.source
      Button {
        session.show(choice.source)
      } label: {
        HStack {
          VStack(alignment: .leading, spacing: 2) {
            Text(choice.title).foregroundStyle(Color.primary)
            if let detail = choice.detail {
              Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
          }
          Spacer()
          if selected {
            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
              .accessibilityHidden(true)
          }
        }
        .padding(.vertical, 6).contentShape(Rectangle())
      }
      .accessibilityAddTraits(selected ? .isSelected : [])
    }
  }

  /// The main display comes first, the others follow from left to right. A
  /// chosen display stays in the list while the Mac does not have it.
  static func choices(for displays: [MacDisplay], source: DisplaySource) -> [Choice] {
    func size(_ display: MacDisplay) -> String {
      "\(display.logicalSize.width) × \(display.logicalSize.height)"
    }
    var choices = [
      Choice(source: .virtual, title: String(localized: "Fit this device"), detail: nil),
      Choice(
        source: .main, title: String(localized: "Main display"),
        detail: displays.first(where: \.isMain).map(size)),
    ]
    let others = displays.filter { !$0.isMain }
      .sorted { ($0.area.x, $0.area.y) < ($1.area.x, $1.area.y) }
    for (index, display) in others.enumerated() {
      choices.append(
        Choice(
          source: .display(area: display.area), title: String(localized: "Display \(index + 2)"),
          detail: size(display)))
    }
    if !others.isEmpty {
      choices.append(
        Choice(source: .all, title: String(localized: "All displays"), detail: nil))
    }
    if !choices.contains(where: { $0.source == source }) {
      choices.append(
        Choice(
          source: source, title: String(localized: "Chosen display"),
          detail: String(localized: "Not connected")))
    }
    return choices
  }
}

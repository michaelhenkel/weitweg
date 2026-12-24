import SwiftUI

struct SessionDrawer: View {
  @Bindable var session: SessionModel
  @Binding var columns: NavigationSplitViewVisibility
  @State private var page: Page = .session
  @Environment(\.dynamicTypeSize) private var typeSize
  @AccessibilityFocusState private var titleFocused: Bool

  private enum Page {
    case session, display, shortcuts, gestures

    var name: String {
      switch self {
      case .session: String(localized: "Session")
      case .display: String(localized: "Display")
      case .shortcuts: String(localized: "Shortcuts")
      case .gestures: String(localized: "Gestures")
      }
    }
  }

  static func frame(in region: CGRect, division: CGRect?, typeSize: DynamicTypeSize) -> CGRect {
    if let input = CanvasLayout.regions(in: region, division: division).trackpad { return input }
    let width =
      typeSize.isAccessibilitySize
      ? region.width : min(region.width, min(400, max(320, region.width * 0.38)))
    return CGRect(x: region.maxX - width, y: region.minY, width: width, height: region.height)
  }

  private var title: String {
    guard page == .session, let profile = session.profile else { return page.name }
    return profile.name.isEmpty ? profile.host : profile.name
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .top, spacing: 8) {
        if page == .session {
          Image(systemName: "desktopcomputer")
            .frame(minHeight: 44).foregroundStyle(.secondary).accessibilityHidden(true)
        } else {
          Button {
            page = .session
          } label: {
            Image(systemName: "chevron.backward").frame(width: 44, height: 44).contentShape(
              Rectangle())
          }.accessibilityLabel("Back")
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(title).font(.headline).lineLimit(2)
            .accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
          if page == .session && session.showFPS {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
              let fps = session.renderer?.frameRate.count(at: CACurrentMediaTime()) ?? 0
              Text("\(fps) FPS").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityIdentifier("desktop-fps")
            }
          }
        }
        .frame(minHeight: 44, alignment: .leading)
        Spacer(minLength: 0)
        Button {
          session.controlsVisible = false
        } label: {
          Image(systemName: "xmark")
            .font(.subheadline.weight(.semibold))
            .frame(width: 32, height: 32)
            .background(.quaternary, in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }.accessibilityLabel("Close menu")
      }
      .buttonStyle(.plain)
      .padding(.leading, page == .session ? 20 : 4).padding(.trailing, 8)
      .padding(.vertical, 6)
      Divider()
      GeometryReader { geometry in
        if page == .session, geometry.size.width >= 560, !typeSize.isAccessibilitySize {
          HStack(spacing: 0) {
            controlList { inputControls }
            controlList { displayAndTools }
          }
        } else {
          controlList {
            switch page {
            case .session:
              inputControls
              displayAndTools
            case .display: displayControls
            case .shortcuts: shortcuts
            case .gestures: gestures
            }
          }.id(page)
        }
      }.clipped()
      if page == .session {
        Divider()
        ViewThatFits(in: .horizontal) {
          HStack {
            computersButton
            Spacer(minLength: 12)
            disconnectButton
          }
          VStack(spacing: 0) {
            computersButton
            disconnectButton
          }
        }
        .fixedSize(horizontal: false, vertical: true)
        .font(.subheadline.weight(.medium)).buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 2)
      }
    }
    .background(Color(uiColor: .systemGroupedBackground))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("session-drawer")
    .accessibilityAddTraits(.isModal)
    .onAppear { titleFocused = true }
    .onChange(of: page) { titleFocused = true }
    .onDisappear { session.display.cancelZoomTracking() }
    .overlay(alignment: .leading) {
      Color.clear.frame(width: 16)
        .contentShape(Rectangle())
        .accessibilityHidden(true)
        .gesture(
          DragGesture(minimumDistance: 28).onEnded { drag in
            if drag.translation.width > max(48, abs(drag.translation.height)) {
              session.controlsVisible = false
            }
          })
    }
  }

  private var computersButton: some View {
    Button {
      columns = columns == .detailOnly ? .all : .detailOnly
      session.controlsVisible = false
    } label: {
      Text("Computers").fixedSize().frame(minHeight: 44).contentShape(Rectangle())
    }.accessibilityLabel(columns == .detailOnly ? "Show computers" : "Hide computers")
  }

  private var disconnectButton: some View {
    Button(role: .destructive) {
      session.finishSession()
    } label: {
      Text("Disconnect").fixedSize().frame(minHeight: 44).contentShape(Rectangle())
    }
  }

  private func controlList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(sections: content()) { section in
          VStack(alignment: .leading, spacing: 6) {
            if !section.header.isEmpty {
              section.header.font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 12).accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 0) {
              ForEach(section.content) { row in
                if row.id != section.content.first?.id {
                  Divider().padding(.leading, 14)
                }
                row.frame(maxWidth: .infinity, alignment: .leading).frame(minHeight: 44)
                  .padding(.horizontal, 14)
              }
            }
            .background(
              Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
            if !section.footer.isEmpty {
              section.footer.font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 12)
            }
          }
        }
      }.padding(12)
    }
    .toggleStyle(DrawerSwitchStyle())
    .buttonStyle(DrawerRowButtonStyle())
  }

  @ViewBuilder private var inputControls: some View {
    Section {
      if let mode = session.laptopInput {
        let layout =
          typeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        layout { inputChoices(mode) }
          .fixedSize(horizontal: false, vertical: true)
          .padding(.vertical, 4)
      } else {
        Button(session.showKeyboard ? "Hide keyboard" : "Keyboard", systemImage: "keyboard") {
          session.toggleKeyboard()
          session.controlsVisible = false
        }.foregroundStyle(.primary)
      }
      if session.laptopInput != nil {
        SpecialKeyRow(session: session, press: session.sendKeystroke)
        ArrowKeyRow(includesReturn: true, press: session.sendKeystroke)
      }
      // With the desktop on a connected display, the phone is always a trackpad.
      if session.externalDisplay.surface == nil {
        Button(
          session.desktopTouchMode == .trackpad ? "Use direct touch" : "Use screen as trackpad",
          systemImage: session.desktopTouchMode == .trackpad
            ? "hand.point.up.left" : "rectangle.and.hand.point.up.left"
        ) {
          session.desktopTouchMode = session.desktopTouchMode == .trackpad ? .direct : .trackpad
          session.controlsVisible = false
        }
      }
      if session.usesMacMedia {
        Toggle(isOn: Binding(get: { !session.audioMuted }, set: { session.setAudioMuted(!$0) })) {
          Label("Mac audio", systemImage: "speaker.wave.2")
        }.accessibilityIdentifier("mac-sound")
      }
    }
    Section {
      VStack(alignment: .leading, spacing: 0) {
        HStack {
          Text("Zoom").fontWeight(.medium)
          Text(
            Double(session.display.effectiveZoom).formatted(.percent.precision(.fractionLength(0)))
          )
          .foregroundStyle(.secondary).monospacedDigit()
          Spacer()
          Button {
            session.display.fit()
          } label: {
            Text("Fit").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
          }
          .font(.subheadline.weight(.medium)).buttonStyle(.borderless)
          .accessibilityLabel("Fit desktop")
          .accessibilityValue(
            session.display.canResize && session.display.resizeToWindow
              ? session.display.resolutionText : "")
        }
        DesktopZoomSlider(session: session).frame(height: 44)
      }.padding(.vertical, 2)
    }
  }

  @ViewBuilder private var displayAndTools: some View {
    Section {
      destination(.display, symbol: "display")
      destination(.shortcuts, symbol: "command")
      destination(.gestures, symbol: "hand.draw")
    }
    if session.profile?.security == .apple {
      Section {
        send("Send files", symbol: "doc.badge.arrow.up", from: .files)
        send("Send photos", symbol: "photo.on.rectangle", from: .photos)
      }
      .disabled(session.uploads.phase != .idle && session.uploads.phase != .finished)
    }
    if let notice = session.notice { Text(notice).font(.footnote).foregroundStyle(.secondary) }
  }

  private func send(_ title: LocalizedStringKey, symbol: String, from picker: FileUploads.Picker)
    -> some View
  {
    Button(title, systemImage: symbol) {
      session.controlsVisible = false
      session.uploads.picker = picker
    }.foregroundStyle(.primary)
  }

  @ViewBuilder private func inputChoices(_ mode: LaptopInputMode) -> some View {
    ForEach([LaptopInputMode.keyboard, .trackpad], id: \.self) { choice in
      let selected = mode == choice
      Button {
        session.selectLaptopInput(choice)
      } label: {
        Text(choice == .keyboard ? "Keyboard" : "Trackpad")
          .font(.subheadline.weight(.medium))
          .frame(maxWidth: .infinity, minHeight: 44)
          .background(
            selected ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: 9)
          )
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain).foregroundStyle(selected ? Color.accentColor : .primary)
      .accessibilityAddTraits(selected ? .isSelected : [])
    }
  }

  private func destination(_ destination: Page, symbol: String) -> some View {
    Button {
      page = destination
    } label: {
      HStack {
        Label(destination.name, systemImage: symbol)
        Spacer()
        Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
          .foregroundStyle(.tertiary).accessibilityHidden(true)
      }.contentShape(Rectangle())
    }.foregroundStyle(.primary)
  }

  @ViewBuilder private var displayControls: some View {
    if session.profile?.security == .apple {
      Section {
        DisplaySourcePicker(session: session)
      } header: {
        Text("Mac display")
      } footer: {
        if session.macDisplays.count > 1 || !session.source.hasVideo {
          Text("The Mac sends its other displays in Standard mode, without sound.")
        }
      }
    }
    if session.source == .virtual {
      Section {
        Toggle(
          "Match screen size",
          isOn: Binding(
            get: { session.display.resizeToWindow }, set: session.display.setMatchResolution)
        )
        .disabled(!session.display.canResize)
        if session.usesMacMedia {
          Toggle(
            "HDR", isOn: Binding(get: { session.display.hdr }, set: session.display.setHDR)
          )
          .disabled(!session.display.canShowHDR)
        }
      } footer: {
        if session.usesMacMedia {
          Text("HDR shows brighter highlights. It needs a fast connection, at least 20 Mb/s.")
        }
      }
    }
    if session.usesMacMedia, PictureInPicture.isSupported {
      Section {
        Toggle("Picture in Picture", isOn: $session.usesPictureInPicture)
      } footer: {
        Text("Shows the Mac in a small window when you leave Weitweg.")
      }
    }
    Section {
      Toggle("Show FPS", isOn: $session.showFPS).disabled(!FrameRate.isSupported)
    }
    Section {
      LabeledContent("Desktop size") {
        Text(verbatim: session.display.resolutionText).foregroundStyle(.secondary)
          .accessibilityIdentifier(
            "desktop-resolution")
      }
      if let pixels = session.videoPixels {
        LabeledContent("Video pixels") {
          Text(
            verbatim:
              "\(Int(pixels.width)) × \(Int(pixels.height))\(session.videoIsHDR ? " HDR" : "")"
          )
          .accessibilityIdentifier("desktop-video-pixels")
        }
      }
      if session.showFPS {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
          let milliseconds = session.renderer?.frameRate.medianRenderMilliseconds(
            at: CACurrentMediaTime())
          let value = milliseconds.map { String(localized: "\(Int($0.rounded())) ms") } ?? "—"
          LabeledContent("Frame to screen", value: value)
            .accessibilityElement(children: .ignore).accessibilityLabel("Frame to screen")
            .accessibilityValue(value).accessibilityIdentifier("desktop-render-time")
            .accessibilityHint(
              "Median time from a decoded frame to the display in the past second.")
        }
      }
    }.monospacedDigit()
    Section {
      Button("Refresh desktop", systemImage: "arrow.clockwise") { session.send(.refresh) }
    }
  }

  @ViewBuilder private var shortcuts: some View {
    let mac = session.profile?.security == .apple
    Section {
      if mac { Toggle("Share clipboard", isOn: $session.sharesClipboard) }
      Button("Copy remote text", systemImage: "doc.on.doc") {
        session.copyRemoteText()
      }.disabled(session.clipboard.remote.isEmpty)
      PasteButton(payloadType: String.self) { values in
        guard let text = values.first else { return }
        session.paste(text)
        if mac { session.press([DesktopModifier.command.keysym, 0x76]) }
      }.buttonStyle(.borderless)
    } header: {
      Text("Clipboard")
    } footer: {
      if mac {
        Text("Text you copy on the Mac is copied here too. ⌘V pastes your latest copy from either.")
      }
    }
    Section("Keys and shortcuts") {
      ForEach(Self.keys(forMac: session.profile?.security == .apple), id: \.0) { label, keys in
        Button(label) {
          session.press(keys)
        }
      }
    }
  }

  static func keys(forMac mac: Bool) -> [(String, [UInt32])] {
    let command = DesktopModifier.command.keysym
    let control = DesktopModifier.control.keysym
    let alt = DesktopModifier.option.keysym
    let escape: UInt32 = 0xff1b
    let tab: UInt32 = 0xff09
    let modifier = mac ? command : control
    var keys: [(LocalizedStringResource, [UInt32])] = [
      ("Escape", [escape]), ("Tab", [tab]), ("Return", [0xff0d]),
      ("Copy", [modifier, 0x63]), ("Paste", [modifier, 0x76]), ("Undo", [modifier, 0x7a]),
      ("Switch app", [mac ? command : alt, tab]),
    ]
    if mac {
      keys += [
        ("Mission Control", [control, DesktopArrow.up.keysym]),
        ("Spotlight", [command, 0x20]), ("Force Quit", [command, alt, escape]),
      ]
    }
    keys.append(("Control-Alt-Delete", [control, alt, 0xffff]))
    return keys.map { (String(localized: $0.0), $0.1) }
  }

  @ViewBuilder private var gestures: some View {
    Section("Right edge") {
      gesture("Open controls", "Swipe in from the upper half")
      gesture("Show or hide keyboard", "Swipe in from the lower half")
    }
    Section("Left edge") {
      gesture("Switch trackpad and direct touch", "Swipe in from the upper half")
      gesture("Switch keyboard and trackpad", "Half folded, swipe in from the lower half")
    }
    if session.profile?.security == .apple {
      Section("Three fingers") {
        gesture("Mission Control", "Swipe up")
        gesture("Windows of this app", "Swipe down")
        gesture("Switch Space", "Swipe left or right")
        gesture("Move a zoomed desktop", "Drag")
      }
    }
    Section("Direct touch") {
      gesture("Click", "Tap")
      gesture("Scroll", "Swipe with two fingers")
      gesture("Move a window", "Hold its title bar, then drag")
      gesture("Right-click", "Hold still, then lift")
      gesture("Zoom", "Pinch")
      gesture("See more of the desktop", "Drag with one finger")
    }
    Section("Trackpad") {
      gesture("Move the pointer", "Slide one finger")
      gesture("Scroll", "Slide two fingers")
      gesture("Right-click", "Hold still, then lift")
      gesture("Drag", "Hold, then slide")
      gesture("See more of the desktop", "Move the pointer to an edge, or drag with three fingers")
    }
  }

  private func gesture(_ action: LocalizedStringKey, _ how: LocalizedStringResource) -> some View {
    LabeledContent(action, value: String(localized: how))
  }
}

/// Both the row label and the native switch accept touch; VoiceOver sees one switch.
private struct DrawerSwitchStyle: ToggleStyle {
  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: 0) {
      Button {
        configuration.isOn.toggle()
      } label: {
        configuration.label.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
          .contentShape(Rectangle())
      }.buttonStyle(.plain)
      Toggle(isOn: configuration.$isOn) { configuration.label }
        .toggleStyle(.switch).labelsHidden()
    }
    .accessibilityRepresentation {
      Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
    }
  }
}

private struct DrawerRowButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var enabled
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
      .contentShape(Rectangle()).opacity(enabled ? (configuration.isPressed ? 0.55 : 1) : 0.4)
  }
}

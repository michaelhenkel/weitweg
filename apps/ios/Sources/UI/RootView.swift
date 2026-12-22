import AVFAudio
import SwiftUI

struct RootView: View {
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var scene: DesktopScene
  @State private var browser = BonjourBrowser()
  @State private var session: SessionModel
  @State private var savedProfiles: [ComputerProfile]?
  private var profiles: [ComputerProfile] { savedProfiles ?? [] }
  @State private var selection: UUID?
  @State private var columns = NavigationSplitViewVisibility.automatic
  @State private var editing: ComputerProfile?
  @State private var error: SessionFailure?
  private let store: ProfileStore

  init(connections: SessionConnections) {
    let store = ProfileStore.shared
    self.store = store
    _session = SwiftUI.State(initialValue: SessionModel(store: store, connections: connections))
  }

  var body: some View {
    // A size-class change must not implicitly reopen the computer list.
    // The drawer can still request it directly.
    let visibility = Binding(
      get: { columns },
      set: { value in
        if !session.viewing || columns != .detailOnly || value == .detailOnly { columns = value }
      })
    NavigationSplitView(columnVisibility: visibility) {
      List(selection: $selection) {
        if !profiles.isEmpty {
          Section("Saved") {
            ForEach(profiles) { profile in
              computerLabel(profile).tag(profile.id)
                .accessibilityIdentifier("saved-computer")
                .contextMenu {
                  Button("Edit", systemImage: "pencil") { editing = profile }
                  Button("Remove", systemImage: "trash", role: .destructive) { remove(profile) }
                }
            }
          }
        }
        Section {
          ForEach(nearby) { profile in
            Button {
              editing = profile
            } label: {
              computerLabel(profile)
            }
          }
          if nearby.isEmpty {
            Label("Looking for computers…", systemImage: "network")
              .foregroundStyle(.secondary)
          }
          if let failure = browser.error {
            Text(SessionFailure.setup(failure).message).foregroundStyle(.secondary)
          }
        } header: {
          Text("Nearby")
        } footer: {
          if let address = Bundle.main.object(forInfoDictionaryKey: "WeitwegPrivacyPolicyURL")
            as? String,
            let url = URL(string: address)
          {
            Link("Privacy policy", destination: url)
          }
        }
      }
      .navigationTitle("Computers")
      .toolbar {
        ToolbarItem(placement: .primaryAction) {
          Button("Add computer", systemImage: "plus") {
            editing = ComputerProfile(name: "", host: "")
          }
        }
      }
    } detail: {
      SessionView(
        session: session, columns: $columns,
        edit: { if let profile = session.profile { editing = profile } })
    }
    .navigationSplitViewStyle(.balanced)
    .onChange(of: scene.identifier, initial: true) { _, id in
      guard let id else { return }
      scene.viewer = session
      session.bindWindow(id)
      restoreDesktop()
    }
    .onChange(of: selection) { _, id in
      guard session.profile?.id != id else { return }
      if let profile = profiles.first(where: { $0.id == id }) { session.connect(profile) }
    }
    .sheet(item: $editing) { profile in
      ComputerEditor(profile: profile, store: store) { updated in
        session.connect(updated)
        selection = updated.id
      }
    }
    .alert(
      "Could not complete the request",
      isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    ) {
      Button("OK", role: .cancel) { error = nil }
    } message: {
      Text(error?.message ?? "")
    }
    .task {
      do {
        for await current in try await store.updates() {
          savedProfiles = current
          if let id = session.profile?.id, !current.contains(where: { $0.id == id }) {
            session.forgetComputer()
            selection = nil
          }
          restoreDesktop()
        }
      } catch { self.error = SessionFailure(error) }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)
    ) { note in
      guard session.profile?.usesMacMedia == true,
        let context = note.userInfo?[AVAudioSession.deactivationContextKey]
          as? AVAudioSession.DeactivationContext,
        context.source == .system
      else { return }
      session.audioInterruption(began: true, resume: false)
    }
    .onReceive(
      NotificationCenter.default.publisher(for: AVAudioSession.resumptionRecommendationNotification)
    ) { note in
      guard session.profile?.usesMacMedia == true,
        let context = note.userInfo?[AVAudioSession.resumptionContextKey]
          as? AVAudioSession.ResumptionContext
      else { return }
      session.audioInterruption(began: false, resume: context.recommendation == .shouldResume)
    }
    .onReceive(
      // Wait until a copy made by this app has been recorded as its own.
      NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)
        .receive(on: RunLoop.main)
    ) { _ in session.phoneClipboardChanged() }
    .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) {
      note in
      guard session.status == .connected, session.profile?.usesMacMedia == true,
        let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
        reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
      else { return }
      session.setAudioMuted(true)
    }
    .onReceive(
      NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
    ) { _ in
      // iOS also warns apps that keep running in the background.
      if scenePhase == .background, !session.playsInBackground {
        session.relinquishHiddenSession()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(
        for: UIApplication.protectedDataWillBecomeUnavailableNotification)
    ) { _ in
      if !session.playsInBackground { session.relinquishHiddenSession() }
    }
    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) {
      _ in
      session.relinquishHiddenSession()
    }
    .onChange(of: scenePhase, initial: true) { _, phase in
      session.setViewerVisible(phase == .active)
      if phase == .background {
        browser.stop()
      }
      if phase == .active {
        restoreDesktop()
        browser.start()
      }
    }
  }

  private func restoreDesktop() {
    guard scenePhase == .active, scene.identifier != nil, let savedProfiles,
      session.profile == nil
    else { return }
    session.restore(from: savedProfiles)
    selection = session.profile?.id
    // The Duo can restore a detail-only split view even after Disconnect.
    // Resolve the bookmark first so an active desktop never opens the list.
    if session.profile == nil { columns = .all }
  }

  private var nearby: [ComputerProfile] {
    var seen = Set<String>()
    return browser.computers.filter { profile in
      !profiles.contains { $0.host == profile.host && $0.port == profile.port }
        && seen.insert("\(profile.host):\(profile.port)").inserted
    }
  }

  private func computerLabel(_ profile: ComputerProfile) -> some View {
    Label {
      VStack(alignment: .leading, spacing: 3) {
        Text(profile.name.isEmpty ? profile.host : profile.name).foregroundStyle(.primary)
        Text(profile.host).font(.caption).foregroundStyle(.secondary)
      }
    } icon: {
      Image(systemName: "desktopcomputer").foregroundStyle(.tint)
    }
    .padding(.vertical, 4)
  }

  private func remove(_ profile: ComputerProfile) {
    Task {
      do {
        try await store.remove(profile)
        if session.profile?.id == profile.id {
          session.forgetComputer()
          selection = nil
        }
      } catch { self.error = SessionFailure(error) }
    }
  }
}

private struct SessionView: View {
  @Bindable var session: SessionModel
  @Binding var columns: NavigationSplitViewVisibility
  let edit: () -> Void
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.layoutDirection) private var layoutDirection
  @Environment(\.dynamicTypeSize) private var typeSize

  @ViewBuilder private var standardModeButton: some View {
    if var profile = session.profile, profile.usesMacMedia {
      Button("Use Standard mode") {
        profile.highPerformance = false
        session.connect(profile)
      }
    }
  }

  var body: some View {
    let interactive = session.status == .connected && session.desktopReady
    let viewing = session.viewing
    return ZStack {
      DesktopCanvas(session: session, configuration: CanvasConfiguration(session: session))
        .ignoresSafeArea(.all, edges: viewing ? .all : [])
        .allowsHitTesting(interactive)
        .accessibilityHidden(!interactive)
      switch session.status {
      case .connected where !session.desktopReady:
        ProgressView("Opening desktop…")
      case .connected: EmptyView()
      case .disconnecting:
        ProgressView("Disconnecting…")
      case .connecting, .reconnecting:
        ProgressView(session.status == .reconnecting ? "Reconnecting…" : "Connecting…")
      case .waitingForMedia:
        VStack(spacing: 12) {
          ProgressView("Waiting for High Performance…")
            .accessibilityIdentifier("waiting-for-media")
          Text(
            "High Performance is busy. The previous session may still be closing. Weitweg will retry automatically."
          )
          .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
          standardModeButton
        }
        .padding()
      case .failed(let failure):
        ContentUnavailableView {
          Label("Connection stopped", systemImage: "network.slash")
        } description: {
          Text(failure.message).accessibilityIdentifier("session-error")
        } actions: {
          Button("Reconnect") { if let profile = session.profile { session.connect(profile) } }
            .buttonStyle(.borderedProminent)
          standardModeButton
          Button("Edit computer", action: edit)
        }
      case .disconnected:
        if let profile = session.profile {
          ContentUnavailableView {
            Label("Disconnected", systemImage: "desktopcomputer")
          } actions: {
            Button("Reconnect") { session.connect(profile) }.buttonStyle(.borderedProminent)
          }
        } else {
          ContentUnavailableView(
            "Choose a computer", systemImage: "desktopcomputer",
            description: Text("Connect to a saved or nearby computer."))
        }
      }
    }
    .navigationTitle(interactive ? "" : session.profile?.name ?? "Weitweg")
    .toolbarVisibility(viewing ? .hidden : .visible, for: .navigationBar)
    .statusBarHidden(viewing)
    .persistentSystemOverlays(viewing ? .hidden : .automatic)
    .defersSystemGestures(on: viewing ? .horizontal : [])
    .onChange(of: viewing, initial: true) { _, entered in
      // Keep the reconnect action in the current pane when the session ends.
      // Restoring the sidebar here animates a list over the newly visible button.
      if entered { columns = .detailOnly }
    }
    .navigationBarTitleDisplayMode(.inline)
    .overlay {
      if interactive && session.controlsVisible {
        GeometryReader { geometry in
          let bounds = CGRect(origin: .zero, size: geometry.size)
          let division = geometry.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed)
            .first?.frame
          Color.clear.contentShape(Rectangle()).onTapGesture { session.controlsVisible = false }
            .accessibilityHidden(true)
          let drawer = SessionDrawer.frame(in: bounds, division: division, typeSize: typeSize)
          SessionDrawer(session: session, columns: $columns)
            .frame(width: drawer.width, height: drawer.height)
            .position(x: drawer.midX, y: drawer.midY)
        }
        .accessibilityAction(.escape) { session.controlsVisible = false }
        .transition(.move(edge: layoutDirection == .rightToLeft ? .leading : .trailing))
      } else if viewing && !interactive {
        VStack {
          Spacer()
          Button("Cancel") { session.finishSession() }.buttonStyle(.bordered).padding()
        }
      }
    }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: session.controlsVisible)
    .overlay(alignment: .top) {
      if interactive, session.files.transfer != nil || !session.files.draggedPaths.isEmpty {
        FileDropView(files: session.files, cancel: session.cancelDownloads).padding(8)
      }
    }
    .sheet(
      item: Binding(
        get: { session.files.arrival }, set: { if $0 == nil { session.files.removeArrival() } })
    ) { arrival in
      FileShareSheet(files: arrival.files, finished: session.files.removeArrival)
        .presentationDetents([.medium, .large])
    }
    .alert(
      "Copy from the Mac",
      isPresented: Binding(
        get: { session.files.problem != nil && session.files.arrival == nil },
        set: { if !$0 { session.files.problem = nil } }
      )
    ) {
      Button("OK", role: .cancel) { session.files.problem = nil }
    } message: {
      Text(session.files.problem ?? "")
    }
    .alert(
      "Trust this computer?",
      isPresented: Binding(
        get: { session.trustFingerprint != nil }, set: { if !$0 { session.trustFingerprint = nil } }
      ), presenting: session.trustFingerprint
    ) { fingerprint in
      Button("Trust and connect") { session.trustComputer(fingerprint: fingerprint) }
      Button("Cancel", role: .cancel) { session.trustFingerprint = nil }
    } message: { fingerprint in
      Text(
        "The first connection needs your approval. Confirm that this is your Mac on a trusted network. Its identity will be checked on later connections.\n\nSHA-256\n\(fingerprint)"
      )
    }

  }
}

import SwiftUI

@main
struct WeitwegApp: App {
  @UIApplicationDelegateAdaptor private var application: ApplicationDelegate
  private let connections = SessionConnections()

  init() {
    FileDownloads.removeLeftovers()
    #if REMOTE_MEASUREMENT
      if ProcessInfo.processInfo.environment["REMOTE_MEDIA_DIAGNOSTICS"] != nil {
        enableDiagnostics()
      }
    #endif
  }
  var body: some Scene {
    WindowGroup { RootView(connections: connections) }
  }
}

final class ApplicationDelegate: NSObject, UIApplicationDelegate {
  func application(
    _ application: UIApplication, configurationForConnecting session: UISceneSession,
    options: UIScene.ConnectionOptions
  ) -> UISceneConfiguration {
    let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
    if session.role == .windowApplication { configuration.delegateClass = DesktopScene.self }
    return configuration
  }

  func application(
    _ application: UIApplication, didDiscardSceneSessions sessions: Set<UISceneSession>
  ) {
    for session in sessions {
      SessionBookmarks().remove(window: session.persistentIdentifier)
    }
  }
}

final class DesktopScene: NSObject, UIWindowSceneDelegate, ObservableObject {
  @Published private(set) var identifier: String?
  weak var viewer: SessionModel?

  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
  ) {
    identifier = session.persistentIdentifier
  }

  func sceneDidDisconnect(_ scene: UIScene) {
    viewer?.setViewerVisible(false)
    viewer?.relinquishHiddenSession()
  }
}

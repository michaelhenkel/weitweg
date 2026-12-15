import SwiftUI

@main
struct WeitwegApp: App {
  init() {
    #if REMOTE_MEASUREMENT
      if ProcessInfo.processInfo.environment["REMOTE_MEDIA_DIAGNOSTICS"] != nil {
        enableDiagnostics()
      }
    #endif
  }
  var body: some Scene {
    WindowGroup { RootView() }
  }
}

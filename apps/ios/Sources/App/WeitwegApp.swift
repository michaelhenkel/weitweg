import SwiftUI

enum BuildConfiguration {
  static var supportsUPnP: Bool {
    #if BONJOUR_ONLY
      false
    #else
      true
    #endif
  }
}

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

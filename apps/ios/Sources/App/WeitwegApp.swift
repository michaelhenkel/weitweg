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
  var body: some Scene {
    WindowGroup { RootView() }
  }
}

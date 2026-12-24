import Observation
import UIKit

/// The desktop of one session on a display that is connected by cable or AirPlay.
/// Touches never reach that display, so the phone becomes the trackpad.
@MainActor @Observable
final class ExternalDisplay {
  /// Shows the desktop while iOS presents this session on a connected display.
  private(set) var surface: DesktopSurface?
  /// The display has a new size.
  @ObservationIgnored var layoutChanged: (() -> Void)?
  @ObservationIgnored private var window: UIWindow?
  @ObservationIgnored private weak var registration: UISceneAccessoryRegistration?

  /// The session has a desktop to show. Otherwise iOS mirrors the phone.
  @ObservationIgnored var isWanted = false {
    didSet { registration?.isEnabled = isWanted }
  }

  /// Offers this session's desktop to iOS. The offer ends with the controller.
  func register(with controller: UIViewController) {
    let configuration = UISceneConfiguration(
      name: nil, sessionRole: .windowExternalDisplayNonInteractive)
    configuration.delegateClass = ExternalDisplayScene.self
    let registration = controller.registerSceneAccessory(
      .externalNonInteractive(sceneConfiguration: configuration, userInfo: self))
    registration.isEnabled = isWanted
    self.registration = registration
  }

  func open(on scene: UIWindowScene) {
    close()
    let controller = ExternalDesktopController()
    controller.layoutChanged = { [weak self] in self?.layoutChanged?() }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.isHidden = false
    window.layoutIfNeeded()
    self.window = window
    surface = controller.surface
  }

  func close() {
    window?.isHidden = true
    window?.windowScene = nil
    window = nil
    surface = nil
  }
}

final class ExternalDisplayScene: NSObject, UIWindowSceneDelegate {
  private weak var display: ExternalDisplay?

  func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
  ) {
    guard let scene = scene as? UIWindowScene else { return }
    display = options.sceneAccessoryUserInfo as? ExternalDisplay
    display?.open(on: scene)
  }

  func sceneDidDisconnect(_ scene: UIScene) { display?.close() }
}

private final class ExternalDesktopController: UIViewController {
  let surface = DesktopSurface()
  var layoutChanged: (() -> Void)?

  override func loadView() { view = surface }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    layoutChanged?()
  }
}

import UIKit
import XCTest

extension XCTestCase {
  /// A connected background scene has geometry but cannot present Metal drawables.
  @MainActor
  func foregroundTestScene() async throws -> UIWindowScene {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    if let scene = scenes.first(where: { $0.activationState == .foregroundActive }) { return scene }
    let scene = try XCTUnwrap(
      scenes.first(where: { $0.activationState == .foregroundInactive }) ?? scenes.first)
    let activated = expectation(forNotification: UIScene.didActivateNotification, object: scene)
    UIApplication.shared.activateSceneSession(
      for: UISceneSessionActivationRequest(session: scene.session)
    ) { error in
      XCTFail("Could not activate the test window: \(error.localizedDescription)")
    }
    await fulfillment(of: [activated], timeout: 10)
    return try XCTUnwrap(
      scenes.first(where: { $0.activationState == .foregroundActive }), "No visible test window")
  }
}

import Foundation

extension Failure {
  static func message(for error: Error) -> String {
    guard let failure = error as? Failure else { return error.localizedDescription }
    let message: LocalizedStringResource =
      switch failure {
      case .TrustRequired: "Verify this computer’s identity before connecting."
      case .HostKeyChanged:
        "This computer’s identity has changed. Verify it before removing and adding the saved computer again."
      case .Security: "This computer does not offer a supported encrypted connection."
      case .Certificate:
        "The computer’s certificate could not be verified. Check its name and certificate."
      case .Authentication: "The computer rejected your username or password."
      case .Configuration: "Check the computer’s connection settings."
      case .ConsoleSelectionRequired: "Choose High Performance to connect to this Mac’s console."
      case .Unsupported: "The computer requested an unsupported remote desktop feature."
      case .MediaUnavailable:
        "Mac audio and video could not start. Reconnect or use Standard mode."
      case .MediaInUse:
        "Another session is using High Performance on this Mac. Disconnect that session or use Standard mode."
      case .Timeout: "The computer did not respond in time."
      case .Network, .Closed: "The connection was lost. Check your network and reconnect."
      case .Backpressure: "The computer is catching up. Repeat the last input."
      case .Limit: "The remote desktop exceeds the supported size."
      case .InvalidMessage: "The computer sent an invalid message."
      case .Discovery: "Computer discovery failed."
      case .Worker, .Busy: "The connection could not continue. Reconnect to try again."
      }
    return String(localized: message)
  }
}

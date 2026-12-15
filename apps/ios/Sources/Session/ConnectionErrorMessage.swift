import Foundation

enum RenderError: Error { case unavailable, allocation, invalidFrame, commandFailed }

extension RenderError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .unavailable: String(localized: "Metal rendering is unavailable.")
    case .allocation: String(localized: "There is not enough memory to display this desktop.")
    case .invalidFrame: String(localized: "The remote desktop frame is invalid.")
    case .commandFailed: String(localized: "The desktop could not be rendered.")
    }
  }
}

extension StoreError: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .keychain: String(localized: "The saved computer’s Keychain items could not be accessed.")
    case .identityChanged: String(localized: "The computer’s saved identity has changed.")
    case .invalidData: String(localized: "The saved computer could not be read.")
    }
  }
}

/// Problems found before a session starts: form validation, certificate
/// import and computer discovery.
enum SetupFailure: Error, Equatable {
  case invalidPort
  case vncPassword
  case credentials
  case certificateImport
  case discoveryTimedOut
  case discoveryFailed
  case localNetworkDenied
  case bonjourStopped
}

extension SetupFailure: LocalizedError {
  var errorDescription: String? {
    switch self {
    case .invalidPort: String(localized: "Enter a port from 1 to 65535.")
    case .vncPassword: String(localized: "Use a VNC password of up to eight ASCII characters.")
    case .credentials: String(localized: "Check the username and password for this connection.")
    case .certificateImport:
      String(localized: "The certificate could not be imported. Choose a PEM certificate file.")
    case .discoveryTimedOut: String(localized: "The search timed out.")
    case .discoveryFailed: String(localized: "The network search could not finish.")
    case .localNetworkDenied:
      String(localized: "Allow local network access in Settings to find nearby computers.")
    case .bonjourStopped: String(localized: "The search for nearby computers stopped.")
    }
  }
}

/// Every failure the app shows. Views keep the category until they need text.
enum SessionFailure: Equatable {
  case connection(Failure)
  case rendering(RenderError)
  case storage(StoreError)
  case setup(SetupFailure)
  case unexpected

  init(_ error: any Error) {
    switch error {
    case let failure as Failure: self = .connection(failure)
    case let failure as RenderError: self = .rendering(failure)
    case let failure as StoreError: self = .storage(failure)
    case let failure as SetupFailure: self = .setup(failure)
    default: self = .unexpected
    }
  }

  /// The generated bridge describes a `Failure` by its Swift name, so views
  /// never show `localizedDescription` directly.
  var message: String {
    switch self {
    case .connection(let failure): failure.message
    case .rendering(let failure): failure.localizedDescription
    case .storage(let failure): failure.localizedDescription
    case .setup(let failure): failure.localizedDescription
    case .unexpected: String(localized: "The session could not continue. Reconnect to try again.")
    }
  }
}

extension Failure {
  var message: String {
    let message: LocalizedStringResource =
      switch self {
      case .TrustRequired: "Verify this computer’s identity before connecting."
      case .HostKeyChanged:
        "This computer’s identity has changed. Verify it before removing and adding the saved computer again."
      case .Security: "This computer does not offer a supported encrypted connection."
      case .Certificate:
        "The computer’s certificate could not be verified. Check its name and certificate."
      case .Authentication: "The computer rejected your username or password."
      case .InvalidCommand: "This computer cannot apply that input or display setting."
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

  /// Only rejection of a locally submitted command can be handled inline.
  func notice(for command: Command) -> String? {
    switch self {
    case .InvalidCommand:
      if case .clipboard = command {
        return String(
          localized: "This connection’s clipboard cannot send some of these characters.")
      }
      return message
    case .Limit:
      switch command {
      case .resize, .resizeRetina: return message
      default: return String(localized: "The input is too large to send.")
      }
    case .Backpressure: return message
    default: return nil
    }
  }
}

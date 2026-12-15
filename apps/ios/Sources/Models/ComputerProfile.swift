import Foundation

enum SavedSecurity: String, Codable, CaseIterable {
  case apple, veNCrypt, tls
  var label: LocalizedStringResource {
    switch self {
    case .apple: "Mac Screen Sharing"
    case .veNCrypt: "VNC with VeNCrypt"
    case .tls: "VNC with TLS"
    }
  }
  var connectionSecurity: Security {
    switch self {
    case .apple: .apple
    case .veNCrypt: .veNCrypt
    case .tls: .tls
    }
  }
}

struct ComputerProfile: Codable, Identifiable, Hashable {
  var id = UUID()
  var name: String
  var host: String
  var port: UInt16 = 5900
  var username = ""
  var security: SavedSecurity = .apple
  var caPEM = Data()
  var highPerformance: Bool?
  var usesMacMedia: Bool { security == .apple && highPerformance != false }
  var reducedColor: Bool?
  var pixelFormat: PixelFormat { reducedColor == true ? .rgb565 : .rgb888 }
}

extension ComputerProfile {
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(UUID.self, forKey: .id)
    host = try values.decode(String.self, forKey: .host)
    name = try values.decodeIfPresent(String.self, forKey: .name) ?? host
    port = try values.decodeIfPresent(UInt16.self, forKey: .port) ?? 5900
    username = try values.decodeIfPresent(String.self, forKey: .username) ?? ""
    security = try values.decodeIfPresent(SavedSecurity.self, forKey: .security) ?? .apple
    caPEM = try values.decodeIfPresent(Data.self, forKey: .caPEM) ?? Data()
    highPerformance = try values.decodeIfPresent(Bool.self, forKey: .highPerformance)
    reducedColor = try values.decodeIfPresent(Bool.self, forKey: .reducedColor)
  }
}

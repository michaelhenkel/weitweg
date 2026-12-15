import Foundation
import Observation
import dnssd

@MainActor @Observable
final class BonjourBrowser: NSObject, @MainActor NetServiceBrowserDelegate,
  @MainActor NetServiceDelegate
{
  private(set) var computers: [ComputerProfile] = []
  private(set) var error: String?
  private let browser = NetServiceBrowser()
  private var services: [NetService] = []
  private var profiles: [String: ComputerProfile] = [:]
  private var isBrowsing = false

  func start() {
    guard !isBrowsing else { return }
    isBrowsing = true
    error = nil
    browser.delegate = self
    browser.searchForServices(ofType: "_rfb._tcp.", inDomain: "local.")
  }
  func stop() {
    isBrowsing = false
    browser.stop()
    for service in services { service.stop() }
    services.removeAll()
    profiles.removeAll()
    computers = []
  }
  func netServiceBrowser(
    _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
  ) {
    guard services.count < 128 else { return }
    services.append(service)
    service.delegate = self
    service.resolve(withTimeout: 5)
  }
  func netServiceBrowser(
    _ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool
  ) {
    profiles.removeValue(forKey: identity(service))
    services.removeAll { $0 == service }
    publish()
  }
  func netServiceDidResolveAddress(_ service: NetService) {
    guard let hostname = service.hostName, let port = UInt16(exactly: service.port), port != 0
    else { return }
    let key = identity(service)
    let host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
    var profile = profiles[key] ?? ComputerProfile(name: service.name, host: host, port: port)
    profile.host = host
    profile.port = port
    profiles[key] = profile
    publish()
  }
  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    isBrowsing = false
    error =
      errorDict[NetService.errorCode]?.intValue == Int(kDNSServiceErr_PolicyDenied)
      ? "Allow local network access in Settings to find nearby computers."
      : "The search for nearby computers stopped."
  }
  private func publish() {
    computers = profiles.values.sorted {
      $0.name.localizedStandardCompare($1.name) == .orderedAscending
    }
  }
  private func identity(_ service: NetService) -> String {
    "\(service.name).\(service.type)\(service.domain)"
  }
}

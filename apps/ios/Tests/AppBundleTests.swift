import XCTest

final class AppBundleTests: XCTestCase {
  func testInstalledNameIconAndLicenseResources() throws {
    let app = Bundle.main
    XCTAssertEqual(app.bundleIdentifier, "io.github.michaelhenkel.weitweg")
    XCTAssertEqual(app.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "Weitweg")

    let icons = try XCTUnwrap(app.infoDictionary?["CFBundleIcons"] as? [String: Any])
    let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
    XCTAssertEqual(primary["CFBundleIconName"] as? String, "AppIcon")

    XCTAssertNotNil(app.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    let rust = try XCTUnwrap(app.url(forResource: "RustLicenses", withExtension: "html"))
    let licenses = try String(contentsOf: rust, encoding: .utf8)
    for crate in ["rustls", "rustls-webpki", "aws-lc-sys", "uniffi_core"] {
      XCTAssertTrue(licenses.contains("https://crates.io/crates/\(crate)/"), crate)
    }
    XCTAssertNotNil(app.url(forResource: "LICENSE", withExtension: nil))
    XCTAssertNotNil(app.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"))
  }
}

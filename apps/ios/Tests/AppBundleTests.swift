import XCTest

final class AppBundleTests: XCTestCase {
  func testInstalledNameIconAndLicenseResources() throws {
    let app = Bundle.main
    XCTAssertEqual(app.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String, "Weitweg")

    let icons = try XCTUnwrap(app.infoDictionary?["CFBundleIcons"] as? [String: Any])
    let primary = try XCTUnwrap(icons["CFBundlePrimaryIcon"] as? [String: Any])
    XCTAssertEqual(primary["CFBundleIconName"] as? String, "AppIcon")

    XCTAssertNotNil(app.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    XCTAssertNotNil(app.url(forResource: "RustLicenses", withExtension: "html"))
    XCTAssertNotNil(app.url(forResource: "LICENSE", withExtension: nil))
    XCTAssertNotNil(app.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"))
  }
}

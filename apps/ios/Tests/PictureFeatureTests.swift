import CoreMedia
import UIKit
import XCTest

@testable import Weitweg

final class PictureFeatureTests: XCTestCase {
  private static func mac(
    x: UInt16, _ width: UInt16, _ height: UInt16, main: Bool = false
  ) -> MacDisplay {
    MacDisplay(
      area: DesktopArea(x: x, y: 0, width: 2 * width, height: 2 * height),
      logicalSize: DesktopSize(width: width, height: height), isMain: main)
  }

  @MainActor
  private func preferences() throws -> SessionPreferences {
    let suite = UUID().uuidString
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
    return SessionPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
  }

  // MARK: Displays

  @MainActor
  func testTheListNamesDisplaysFromLeftToRightAndKeepsAMissingChoice() {
    let displays = [
      Self.mac(x: 6864, 1920, 1080), Self.mac(x: 3840, 1512, 982, main: true),
      Self.mac(x: 0, 1920, 1200),
    ]
    let left = DisplaySource.display(area: displays[2].area)
    let choices = DisplaySourcePicker.choices(for: displays, source: left)
    XCTAssertEqual(
      choices.map(\.source), [.virtual, .main, left, .display(area: displays[0].area), .all])
    XCTAssertEqual(
      choices.map(\.detail), [nil, "1512 × 982", "1920 × 1200", "1920 × 1080", nil])
    let single = DisplaySourcePicker.choices(for: [displays[1]], source: left)
    XCTAssertEqual(single.map(\.source), [.virtual, .main, left])
    XCTAssertEqual(single.last?.detail, "Not connected")
  }

  @MainActor
  func testEachComputerRemembersItsDisplay() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let (office, home) = (UUID(), UUID())
    let display = DisplaySource.display(area: Self.mac(x: 1920, 1512, 982).area)
    for source in [DisplaySource.main, .all, display, .virtual] {
      SessionPreferences(defaults: defaults).setDisplaySource(source, for: office)
      let stored = SessionPreferences(defaults: defaults)
      XCTAssertEqual(stored.displaySource(for: office), source)
      XCTAssertEqual(stored.displaySource(for: home), .virtual)
    }
    XCTAssertTrue(DisplaySource.main.hasVideo)
    XCTAssertFalse(display.hasVideo)
  }

  // MARK: HDR

  @MainActor
  func testHDRAsksForANewDisplayAndStopsOnASlowConnection() throws {
    let preferences = try preferences()
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    host.usesMacMedia = true
    display.host = host
    let size = CGSize(width: 1000, height: 700)
    let pane = try XCTUnwrap(
      DesktopPane(size: size, nativeScale: 1, singleHEVCPicture: true, showsHDR: true))
    func answer() {
      display.receivedGeometry(width: 1000, height: 700, canResize: true, requested: nil)
      display.sourcePictureChanged(size)
    }
    func request(hdr: Bool) -> Command {
      .resize(
        mode: VirtualDisplayMode(
          logicalSize: DesktopSize(width: 1000, height: 700), retina: false, hdr: hdr))
    }
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    display.updateDisplay(pane)
    answer()
    XCTAssertEqual(host.commands, [request(hdr: false)])
    XCTAssertTrue(display.canShowHDR)
    display.setHDR(true)
    XCTAssertEqual(host.commands.last, request(hdr: true))
    answer()
    XCTAssertNil(display.pendingMode)
    // The first display of a session never waits for HDR.
    XCTAssertEqual(display.initialMode?.hdr, false)

    var notices = 0
    host.onNotice = { _ in notices += 1 }
    display.stopHDR()
    display.stopHDR()
    XCTAssertEqual(host.commands.last, request(hdr: false))
    XCTAssertEqual(notices, 1)
    XCTAssertFalse(display.hdr)
    // The setting stays for the next session.
    XCTAssertTrue(preferences.hdr)
  }

  @MainActor
  func testHDRNeedsAScreenThatShowsIt() throws {
    let preferences = try preferences()
    preferences.hdr = true
    let display = SessionDisplay(preferences: preferences)
    let host = DisplayHost()
    host.usesMacMedia = true
    display.host = host
    display.receivedGeometry(width: 1920, height: 1080, canResize: true, requested: nil)
    let pane = try XCTUnwrap(
      DesktopPane(size: CGSize(width: 1000, height: 700), nativeScale: 1, singleHEVCPicture: true))
    display.updateDisplay(pane)
    XCTAssertFalse(display.canShowHDR)
    XCTAssertEqual(host.commands, [.resize(width: 1000, height: 700)])
  }

  // MARK: Picture in Picture

  @MainActor
  func testTheWindowLeavesOutTheEncoderPadding() throws {
    var created: CVPixelBuffer?
    CVPixelBufferCreate(
      nil, 1920, 1088, kCVPixelFormatType_32BGRA,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
    let image = DecodedDesktop(buffer: try XCTUnwrap(created))
    let desktop = CGSize(width: 1920, height: 1080)
    // The same picture is shown again after a pause.
    for _ in 1...2 {
      let sample = try XCTUnwrap(PictureInPicture.sample(image, showing: desktop))
      let format = try XCTUnwrap(sample.formatDescription)
      XCTAssertEqual(
        CMVideoFormatDescriptionGetPresentationDimensions(
          format, usePixelAspectRatio: false, useCleanAperture: true), desktop)
    }
  }

  // MARK: External display

  @MainActor
  func testAConnectedDisplayTakesTheDesktopAndThePhoneBecomesItsTrackpad() async throws {
    let scene = try await foregroundTestScene()
    let name = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let session = SessionModel(store: ProfileStore(suiteName: name), defaults: defaults)
    let external = session.externalDisplay
    let window = UIWindow(windowScene: scene)
    let controller = CanvasController(
      session: session, configuration: CanvasConfiguration(session: session))
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true }
    window.layoutIfNeeded()
    func apply(connected: Bool) {
      controller.canvas.update(
        configuration: CanvasConfiguration(
          rendering: true, connected: connected, desktopDescription: "", menuOpen: false,
          touchMode: .trackpad, showKeyboard: false, fitGeneration: 0, resizeToWindow: true,
          canResize: true, displayZoom: 1, onExternalDisplay: external.surface != nil))
      controller.canvas.layoutIfNeeded()
    }
    let surfaces = controller.canvas.subviews.compactMap { $0 as? InputSurface }
    let screen = try XCTUnwrap(
      surfaces.first { $0.accessibilityIdentifier == "remote-input-surface" })
    let pad = try XCTUnwrap(surfaces.first { $0.accessibilityIdentifier == "remote-trackpad" })
    let renderer = try XCTUnwrap(session.renderer)
    apply(connected: true)
    XCTAssertFalse(screen.isHidden)
    XCTAssertTrue(pad.isHidden)

    external.open(on: scene)
    let surface = try XCTUnwrap(external.surface)
    surface.frame.size = CGSize(width: 1280, height: 720)
    apply(connected: true)
    XCTAssertTrue(screen.isHidden)
    XCTAssertFalse(pad.isHidden)
    XCTAssertEqual(pad.frame, controller.canvas.bounds)
    XCTAssertEqual(pad.pointerGain, min(2, 1280 / pad.bounds.width))
    XCTAssertEqual(session.display.pane?.size, CGSize(width: 1280, height: 720))
    XCTAssertEqual(renderer.viewport.viewSize, CGSize(width: 1280, height: 720))
    XCTAssertNotNil(surface.metalLayer.device)

    external.close()
    XCTAssertNil(external.surface)
    apply(connected: true)
    XCTAssertFalse(screen.isHidden)
    XCTAssertTrue(pad.isHidden)
    XCTAssertEqual(session.display.pane?.size, controller.canvas.bounds.size)
  }

  /// Needs a second display, for example in the simulator:
  /// xcrun simctl io booted screenConfig --display=external-0 power on
  @MainActor
  func testTheDesktopIsPresentedOnAConnectedDisplay() async throws {
    let external = ExternalDisplay()
    let scene = try await foregroundTestScene()
    let controller = UIViewController()
    let window = UIWindow(windowScene: scene)
    window.rootViewController = controller
    window.isHidden = false
    defer { window.isHidden = true }
    external.register(with: controller)
    external.isWanted = true
    // iOS connects the display's scene shortly after the offer.
    for _ in 1...20 where external.surface == nil {
      try await Task.sleep(for: .milliseconds(100))
    }
    guard let surface = external.surface else { throw XCTSkip("No display is connected.") }
    let size = surface.bounds.size
    XCTAssertGreaterThan(size.width, 0)
    XCTAssertEqual(surface.window?.windowScene?.session.role, .windowExternalDisplayNonInteractive)
    let renderer = try DesktopRenderer(view: surface)
    let presented = expectation(description: "Desktop presented")
    renderer.layoutPresented = { layout, _ in
      if layout.viewSize == size { presented.fulfill() }
      renderer.layoutPresented = nil
    }
    renderer.viewport.resize(view: size, remote: size, displayScale: .resizing)
    renderer.setActive(true)
    let (width, height) = (Int(size.width), Int(size.height))
    var pixels = Data(repeating: 255, count: width * height * 4)
    // Blue, green and red bands from top to bottom on the left half.
    for y in 0..<height {
      let band = y * 3 / height
      for x in 0..<width / 2 {
        for channel in 0..<3 { pixels[(y * width + x) * 4 + channel] = channel == band ? 255 : 0 }
      }
    }
    let patch = Patch(x: 0, y: 0, width: UInt16(width), height: UInt16(height), pixels: pixels)
    try await renderer.upload(
      Frame(width: UInt16(width), height: UInt16(height), patches: [patch], canResize: true))
    await fulfillment(of: [presented], timeout: 5)
    if let hold = ProcessInfo.processInfo.environment["HOLD_SECONDS"].flatMap(Double.init) {
      try await Task.sleep(for: .seconds(hold))
    }
  }
}

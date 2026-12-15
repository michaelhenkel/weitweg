import UIKit
import XCTest

@testable import Weitweg

final class SessionControlTests: XCTestCase {
  func testResizeConfirmationRequiresTheCurrentRequestAndAnnouncement() {
    var resize = DesktopResizeNegotiator()
    let first = DesktopMode(logical: CGSize(width: 800, height: 600))
    let second = DesktopMode(logical: CGSize(width: 400, height: 300), retina: true)
    resize.request(first, currentSize: .zero)
    resize.accept(first)
    resize.request(second, currentSize: first.pixels)
    resize.accept(second)
    XCTAssertEqual(resize.confirmed, first)
    resize.reject(first)
    XCTAssertEqual(resize.pending, second)
    resize.announce()
    resize.accept(second)
    XCTAssertEqual(resize.confirmed, second)
    XCTAssertNil(resize.pending)
  }

  @MainActor
  func testPhysicalKeysAndServerShortcuts() {
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF1, characters: ""), 0xffbe)
    XCTAssertEqual(KeyMap.keysym(code: .keyboardF12, characters: ""), 0xffc9)
    XCTAssertEqual(KeyMap.keysym(code: .keypadEnter, characters: ""), 0xff8d)
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "ab"))
    XCTAssertNil(KeyMap.keysym(code: .keyboardA, characters: "\u{1}"))
    let mac = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: true))
    let generic = Dictionary(uniqueKeysWithValues: SessionDrawer.keys(forMac: false))
    XCTAssertEqual(mac["Copy"], [0xffe7, 0x63])
    XCTAssertEqual(generic["Copy"], [0xffe3, 0x63])
    XCTAssertNil(generic["Spotlight"])
  }
}

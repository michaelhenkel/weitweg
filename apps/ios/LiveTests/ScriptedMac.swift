import CoreText
import UIKit

@testable import Weitweg

/// Stands in for Screen Sharing in recordings of the canvas. It answers each
/// resize as late as a Mac does and draws a desktop for the requested layout.
/// No connection is involved.
@MainActor
final class ScriptedMac: DesktopDisplayHost {
  var displayActivity = DisplayActivity.connected
  let viewerVisible = true
  let usesMacMedia = false
  var renderer: DesktopRenderer? { session.renderer }
  private let session: SessionModel
  private var reply: Task<Void, Never>?
  private(set) var requests: [CGSize] = []
  /// Time from a resize request to the announcement, then to the picture.
  var announcementDelay = Duration.milliseconds(1400)
  var pictureDelay = Duration.milliseconds(100)

  init(session: SessionModel) {
    self.session = session
    session.display.host = self
  }

  func open(_ size: CGSize) async throws {
    session.display.receivedGeometry(
      width: UInt16(size.width), height: UInt16(size.height), canResize: true, requested: nil)
    try await show(size)
  }

  func write(_ command: Command) -> Bool {
    guard case .resize(let mode) = command, !mode.retina else { return true }
    let (width, height) = (mode.logicalSize.width, mode.logicalSize.height)
    let size = CGSize(width: Int(width), height: Int(height))
    requests.append(size)
    reply?.cancel()
    reply = Task {
      do {
        try await Task.sleep(for: announcementDelay)
        session.display.receivedGeometry(
          width: width, height: height, canResize: true, requested: nil)
        try await Task.sleep(for: pictureDelay)
        try await show(size)
      } catch {}
    }
    return true
  }

  func reportDisplayNotice(_ message: String) {}
  func requestVideoKeyframe() {}

  private func show(_ size: CGSize) async throws {
    guard let renderer else { return }
    let patch = Patch(
      x: 0, y: 0, width: UInt16(size.width), height: UInt16(size.height),
      pixels: ScriptedDesktop.pixels(size))
    let frame = Frame(
      width: UInt16(size.width), height: UInt16(size.height), patches: [patch], canResize: true)
    try await renderer.upload(frame) { session.display.acceptsPicture(size) }
    session.display.confirmResize(at: size, picture: renderer.viewport.remoteSize)
  }
}

/// A desktop laid out by the rules macOS follows on a change of resolution.
enum ScriptedDesktop {
  static let menuBar: CGFloat = 30

  static func pixels(_ size: CGSize) -> Data {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    format.preferredRange = .standard
    let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
      draw(size, in: context.cgContext)
    }
    let width = Int(size.width)
    let height = Int(size.height)
    var data = Data(count: width * height * 4)
    data.withUnsafeMutableBytes { bytes in
      let bitmap = CGContext(
        data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
          | CGBitmapInfo.byteOrder32Little.rawValue)
      if let source = image.cgImage {
        bitmap?.draw(source, in: CGRect(origin: .zero, size: size))
      }
    }
    return data
  }

  private static func draw(_ size: CGSize, in context: CGContext) {
    UIColor(red: 0.10, green: 0.22, blue: 0.34, alpha: 1).setFill()
    context.fill(CGRect(origin: .zero, size: size))
    func text(_ string: String, _ x: CGFloat, _ y: CGFloat, _ color: UIColor, bold: Bool = false) {
      string.draw(
        at: CGPoint(x: x, y: y),
        withAttributes: [
          .font: bold ? UIFont.boldSystemFont(ofSize: 14) : UIFont.systemFont(ofSize: 14),
          .foregroundColor: color,
        ])
    }
    // Menus start at the left edge. The status items end at the right edge.
    UIColor(white: 0.08, alpha: 1).setFill()
    context.fill(CGRect(x: 0, y: 0, width: size.width, height: menuBar))
    var x: CGFloat = 16
    for (index, menu) in ["Editor", "File", "Edit", "View"].enumerated() {
      text(menu, x, 6, .white, bold: index == 0)
      x += menu.size(withAttributes: [.font: UIFont.boldSystemFont(ofSize: 14)]).width + 18
    }
    text("Wi-Fi", size.width - 196, 6, .white)
    text("Wed 16 Dec 08:39", size.width - 142, 6, .white)
    // The window keeps its place and shrinks to fit a smaller display.
    let dock = min(1, size.width / 900) * 56
    let window = CGRect(
      x: 24, y: menuBar + 14, width: min(820, size.width - 48),
      height: min(760, size.height - menuBar - dock - 40))
    UIColor(white: 0.97, alpha: 1).setFill()
    UIBezierPath(roundedRect: window, cornerRadius: 14).fill()
    for (index, color) in [UIColor.systemRed, .systemYellow, .systemGreen].enumerated() {
      color.setFill()
      UIBezierPath(
        ovalIn: CGRect(
          x: window.minX + 16 + CGFloat(index) * 20, y: window.minY + 14, width: 12, height: 12)
      ).fill()
    }
    text("Notes", window.minX + 90, window.minY + 11, .darkGray, bold: true)
    context.saveGState()
    context.clip(to: window.insetBy(dx: 16, dy: 12))
    for line in 0..<30 {
      text(
        "Line \(line + 1) keeps its distance from the top left corner of the display, however wide.",
        window.minX + 24, window.minY + 48 + CGFloat(line) * 24, .black)
    }
    context.restoreGState()
    let width = 13 * dock * 1.05
    let base = CGRect(
      x: (size.width - width) / 2, y: size.height - dock - 6, width: width, height: dock)
    UIColor(white: 0.75, alpha: 1).setFill()
    UIBezierPath(roundedRect: base, cornerRadius: dock / 4).fill()
    for item in 0..<12 {
      UIColor(hue: CGFloat(item) / 12, saturation: 0.7, brightness: 0.85, alpha: 1).setFill()
      UIBezierPath(
        roundedRect: CGRect(
          x: base.minX + dock * (0.4 + CGFloat(item) * 1.05), y: base.minY + dock * 0.12,
          width: dock * 0.76, height: dock * 0.76), cornerRadius: dock / 6
      ).fill()
    }
  }
}

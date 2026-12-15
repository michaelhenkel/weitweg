import AppKit

final class ClickTarget: NSView {
  static func panelFrame(on screen: NSScreen) -> NSRect {
    let area = screen.visibleFrame
    return NSRect(x: area.minX + 96, y: area.maxY - 400, width: 365, height: 210)
  }
  private var clicked = false
  override var isFlipped: Bool { true }
  func reflectScroll(_ offset: CGFloat) {
    let moved = offset > 24
    guard moved != clicked else { return }
    clicked = moved
    needsDisplay = true
    FileHandle.standardOutput.write(Data("Mac scrolled to offset \(Int(offset))\n".utf8))
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    let before = NSColor(srgbRed: 0.93, green: 0.14, blue: 0.70, alpha: 1)
    let after = NSColor(srgbRed: 0.14, green: 0.84, blue: 0.26, alpha: 1)
    (clicked ? after : before).setFill()
    bounds.fill()
    NSColor(srgbRed: 0.08, green: 0.79, blue: 0.93, alpha: 1).setFill()
    NSRect(x: bounds.midX, y: 0, width: bounds.width / 2, height: bounds.height).fill()
    let text = clicked ? "Received" : "Tap"
    text.draw(
      at: CGPoint(x: 30, y: 80),
      withAttributes: [
        .font: NSFont.boldSystemFont(ofSize: 40), .foregroundColor: NSColor.black,
      ])
  }

  override func mouseDown(with event: NSEvent) {
    guard enclosingScrollView == nil else { return }
    clicked.toggle()
    needsDisplay = true
    displayIfNeeded()
    FileHandle.standardOutput.write(Data("Mac received mouse down\n".utf8))
  }
}

/// A marker moves only on native Mac mouse events. A click changes its left half.
final class PointerTarget: NSView {
  private var unitLocation = CGPoint(x: 0.5, y: 0.5)
  private var clicked = false
  private var tracking: NSTrackingArea?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseMoved(with event: NSEvent) {
    let point = convert(event.locationInWindow, from: nil)
    guard bounds.width > 0, bounds.height > 0 else { return }
    unitLocation = CGPoint(x: point.x / bounds.width, y: point.y / bounds.height)
    needsDisplay = true
  }
  override func mouseDown(with event: NSEvent) {
    clicked.toggle()
    mouseMoved(with: event)
    FileHandle.standardOutput.write(Data("Mac trackpad click, marker changed to \(clicked)\n".utf8))
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.darkGray.setFill()
    bounds.fill()
    let position = CGPoint(
      x: (0.15 + 0.7 * min(1, max(0, unitLocation.x))) * bounds.width,
      y: (0.15 + 0.7 * min(1, max(0, unitLocation.y))) * bounds.height)
    let size = bounds.height * 0.20
    let rect = NSRect(x: position.x - size / 2, y: position.y - size / 2, width: size, height: size)
    (clicked ? NSColor.green : NSColor.magenta).setFill()
    rect.fill()
    NSColor.cyan.setFill()
    NSRect(x: rect.midX, y: rect.minY, width: rect.width / 2, height: rect.height).fill()
  }
}

/// Four different source quadrants expose both axis inversions after a resize.
final class OrientationTarget: NSView {
  var cornersOnly = false
  override var isFlipped: Bool { true }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.darkGray.setFill()
    bounds.fill()
    let fraction: CGFloat = cornersOnly ? 0.2 : 0.5
    let tile = CGSize(width: bounds.width * fraction, height: bounds.height * fraction)
    let right = bounds.maxX - tile.width
    let bottom = bounds.maxY - tile.height
    for (origin, color): (CGPoint, NSColor) in [
      (.zero, .red), (CGPoint(x: right, y: 0), .green),
      (CGPoint(x: 0, y: bottom), .blue), (CGPoint(x: right, y: bottom), .yellow),
    ] {
      color.setFill()
      CGRect(origin: origin, size: tile).fill()
    }
    if cornersOnly {
      let diameter = min(bounds.width, bounds.height) * 0.18
      NSColor.magenta.setFill()
      NSBezierPath(
        ovalIn: CGRect(
          x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2,
          width: diameter, height: diameter)
      ).fill()
    }
  }
}

final class ScrollTarget: NSScrollView {
  override func reflectScrolledClipView(_ clip: NSClipView) {
    super.reflectScrolledClipView(clip)
    (documentView as? ClickTarget)?.reflectScroll(clip.bounds.minY)
  }
}

/// Only navigation keys affect this test document.
final class ArrowEditor: NSTextView {
  override func keyDown(with event: NSEvent) {
    guard [123, 124, 125, 126].contains(event.keyCode) else { return }
    super.keyDown(with: event)
    superview?.needsDisplay = true
    FileHandle.standardOutput.write(Data("Arrow target caret \(selectedRange().location)\n".utf8))
  }
}

/// Shows the insertion point independently of the editor's own scrolling.
final class ArrowTarget: NSView {
  private static let line = "abcdefghijklmno"
  private static let rows = 5
  let editor = ArrowEditor(frame: NSRect(x: 12, y: 12, width: 210, height: 116))
  override var isFlipped: Bool { true }

  override init(frame: NSRect) {
    super.init(frame: frame)
    editor.isRichText = false
    editor.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
    editor.string = Array(repeating: Self.line, count: Self.rows).joined(separator: "\n")
    addSubview(editor)
  }
  required init?(coder: NSCoder) { nil }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    window?.makeKeyAndOrderFront(nil)
    window?.makeFirstResponder(editor)
    resetCaret()
  }

  func resetCaret() {
    editor.setSelectedRange(NSRange(location: 2 * (Self.line.count + 1) + 7, length: 0))
    needsDisplay = true
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.darkGray.setFill()
    bounds.fill()
    let (row, column) = editor.selectedRange().location.quotientAndRemainder(
      dividingBy: Self.line.count + 1)
    let x = 0.12 + 0.76 * CGFloat(column) / CGFloat(Self.line.count)
    let y = 0.12 + 0.76 * CGFloat(row) / CGFloat(Self.rows - 1)
    let side = min(bounds.width, bounds.height) * 0.12
    let marker = NSRect(
      x: bounds.width * x - side / 2, y: bounds.height * y - side / 2, width: side, height: side)
    NSColor.magenta.setFill()
    marker.fill()
    NSColor.cyan.setFill()
    NSRect(x: marker.midX, y: marker.minY, width: side / 2, height: side).fill()
  }
}

final class KeyboardTestWindow: NSWindow {
  override var canBecomeKey: Bool { true }
}

let application = NSApplication.shared
application.setActivationPolicy(.regular)
guard let screen = NSScreen.main else { exit(1) }
// An opaque backdrop keeps mirrored device windows and unrelated desktop
// changes out of the timing workload. Both windows close with this process.
let arrowTest = CommandLine.arguments.contains("--arrows")
let edgesTest = CommandLine.arguments.contains("--edges")
let orientationTest = CommandLine.arguments.contains("--orientation")
let windowType: NSWindow.Type = arrowTest ? KeyboardTestWindow.self : NSWindow.self
let backdrop = windowType.init(
  contentRect: screen.frame, styleMask: .borderless,
  backing: .buffered, defer: false)
backdrop.backgroundColor = .darkGray
// Cover the Mac menu bar so all four captured edges have known pixels.
backdrop.level = .popUpMenu
backdrop.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
backdrop.orderFront(nil)
let pointerTest = CommandLine.arguments.contains("--trackpad")
if arrowTest {
  let target = ArrowTarget(frame: backdrop.contentLayoutRect)
  backdrop.contentView = target
  backdrop.makeKeyAndOrderFront(nil)
  backdrop.makeFirstResponder(target.editor)
  target.resetCaret()
} else if pointerTest {
  backdrop.acceptsMouseMovedEvents = true
  backdrop.contentView = PointerTarget(frame: screen.frame)
} else if edgesTest || orientationTest {
  let target = OrientationTarget(frame: screen.frame)
  target.cornersOnly = edgesTest
  if orientationTest {
    // Keep the click target inside the center of even the smallest virtual desktop.
    let size = target.bounds.size
    let marker = ClickTarget(
      frame: NSRect(
        x: size.width * 0.4, y: size.height * 0.4,
        width: size.width * 0.2, height: size.height * 0.2))
    marker.autoresizingMask = [.minXMargin, .maxXMargin, .width, .minYMargin, .maxYMargin, .height]
    target.addSubview(marker)
  }
  backdrop.contentView = target
} else if CommandLine.arguments.contains("--animate") {
  let canvas = NSView(frame: screen.frame)
  canvas.wantsLayer = true
  canvas.layer?.backgroundColor = NSColor.darkGray.cgColor
  let tile = CAGradientLayer()
  tile.frame = CGRect(x: 32, y: 64, width: 256, height: 160)
  tile.colors = [NSColor.systemOrange.cgColor, NSColor.systemBlue.cgColor]
  canvas.layer?.addSublayer(tile)
  let travel = CABasicAnimation(keyPath: "transform.translation.x")
  travel.fromValue = 0
  travel.toValue = max(1, screen.frame.width - tile.frame.width - 64)
  travel.duration = 1.5
  travel.autoreverses = true
  travel.repeatCount = .infinity
  tile.add(travel, forKey: "travel")
  backdrop.contentView = canvas
}
let rectangle = ClickTarget.panelFrame(on: screen)
let panel = NSWindow(
  contentRect: rectangle, styleMask: [.titled, .closable], backing: .buffered,
  defer: false)
panel.level = backdrop.level
panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
panel.title = "Remote click test"
if CommandLine.arguments.contains("--gestures") {
  let scroll = ScrollTarget(frame: NSRect(origin: .zero, size: rectangle.size))
  scroll.hasVerticalScroller = true
  scroll.documentView = ClickTarget(
    frame: NSRect(x: 0, y: 0, width: rectangle.width - 16, height: rectangle.height * 4))
  panel.contentView = scroll
} else {
  panel.contentView = ClickTarget(frame: NSRect(origin: .zero, size: rectangle.size))
}
let showsPanel = !pointerTest && !arrowTest && !edgesTest && !orientationTest
if showsPanel { panel.makeKeyAndOrderFront(nil) }
let displayObserver = NotificationCenter.default.addObserver(
  forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
) { _ in
  MainActor.assumeIsolated {
    guard let screen = NSScreen.main else { return }
    backdrop.setFrame(screen.frame, display: true)
    panel.setFrame(
      panel.frameRect(forContentRect: ClickTarget.panelFrame(on: screen)), display: true)
    if showsPanel { panel.orderFront(nil) }
  }
}
let quitMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
  if event.keyCode == 53
    || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "q")
  {
    application.terminate(nil)
    return nil
  }
  return event
}
application.activate()
application.run()

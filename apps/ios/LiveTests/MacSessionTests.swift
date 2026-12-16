import CoreVideo
import SwiftUI
import UIKit
import XCTest

@testable import Weitweg

/// Run the WeitwegLive scheme on a phone with one trusted test Mac saved.
/// Keep a visible window on the Mac during this test. Only aggregate pixel
/// variation is checked. No credentials, pixels or clipboard text are logged.
final class MacSessionTests: XCTestCase {
  private struct Viewer: View {
    let session: SessionModel
    var body: some View {
      DesktopCanvas(session: session, configuration: CanvasConfiguration(session: session))
        .ignoresSafeArea()
    }
  }

  @MainActor
  func testBonjourResolvesMacScreenSharing() async throws {
    guard let hostname = ProcessInfo.processInfo.environment["REMOTE_TEST_BONJOUR_HOST"],
      !hostname.isEmpty
    else { throw XCTSkip("Set REMOTE_TEST_BONJOUR_HOST to the Mac’s .local hostname.") }

    let browser = BonjourBrowser()
    browser.start()
    defer { browser.stop() }
    let resolved = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        MainActor.assumeIsolated {
          browser.error != nil
            || browser.computers.contains {
              $0.host.caseInsensitiveCompare(hostname) == .orderedSame && $0.port == 5900
            }
        }
      }, object: nil)
    await fulfillment(of: [resolved], timeout: 15)
    XCTAssertNil(browser.error)
  }

  @MainActor
  func testVisibleDesktopOnThreeConsecutiveConnections() async throws {
    let configuration = try await savedMac()
    for attempt in 1...3 {
      let connection = try await Task.detached { try Connection(configuration: configuration) }
        .value
      defer { connection.disconnect() }
      let displayed = try await withThrowingTaskGroup(of: Bool.self) { tasks in
        tasks.addTask {
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .frame(let frame):
              for patch in frame.patches where Self.hasVisibleDetail(patch) { return true }
            case .failed(let error): throw error
            default: continue
            }
          }
          return false
        }
        tasks.addTask {
          try await Task.sleep(for: .seconds(12))
          return false
        }
        defer {
          tasks.cancelAll()
          connection.disconnect()
        }
        return try await tasks.next() ?? false
      }
      guard displayed else {
        XCTFail("Connection \(attempt) returned no desktop detail")
        return
      }
    }
  }

  /// The fixture publishes a one-use challenge and checks the Mac pasteboard for the reply.
  @MainActor
  func testMacClipboardRoundTrip() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard let value = environment["REMOTE_TEST_CLIPBOARD"], let nonce = UUID(uuidString: value)
    else { throw XCTSkip("Start the clipboard fixture on the selected Mac.") }
    let configuration = try await savedMac()
    let connection = try await Task.detached { try Connection(configuration: configuration) }.value
    defer { connection.disconnect() }
    let deadline = Task {
      try await Task.sleep(for: .seconds(30))
      connection.disconnect()
    }
    defer { deadline.cancel() }
    var ready = false
    var sent = false
    while true {
      switch try await connection.nextEvent() {
      case .frame(let frame) where !ready && !frame.patches.isEmpty:
        ready = true
        print("DUO_CLIPBOARD_READY")
      case .clipboard(let text) where ready:
        if !sent, text == "Mac-ä-\(nonce.uuidString)" {
          try connection.send(command: .clipboard(text: "Duo-é-\(nonce.uuidString)"))
          sent = true
        } else if sent, text == "Received-\(nonce.uuidString)" {
          return
        }
      case .failed(let failure): throw failure
      case .state(.disconnected):
        XCTFail(
          sent ? "Mac did not acknowledge ClientCutText" : "No Mac clipboard challenge arrived")
        return
      default: continue
      }
    }
  }

  /// Exercise the viewer's resize path while the Mac is streaming sound.
  @MainActor
  func testNativeDesktopSurvivesResizeAndReconnect() async throws {
    let store = ProfileStore()
    let config = try await savedMac()
    let saved = try await store.load()
    var profile = try XCTUnwrap(saved.first { $0.host == config.host && $0.security == .apple })
    profile.highPerformance = true
    let model = SessionModel(store: store)
    let defaults = UserDefaults.standard
    let savedZoom = defaults.object(forKey: "remote.displayZoom")
    let scene = try await foregroundTestScene()
    let window = UIWindow(windowScene: scene)
    let previousWindow = scene.keyWindow
    let controller = UIViewController()
    window.rootViewController = controller
    let viewer = UIHostingController(rootView: Viewer(session: model))
    controller.addChild(viewer)
    let container = try XCTUnwrap(viewer.view)
    controller.view.addSubview(container)
    viewer.didMove(toParent: controller)
    window.makeKeyAndVisible()
    container.frame = controller.view.bounds
    window.layoutIfNeeded()
    defer {
      model.disconnect()
      window.isHidden = true
      previousWindow?.makeKeyAndVisible()
      defaults.set(savedZoom, forKey: "remote.displayZoom")
    }
    func waitForDesktop(_ expected: CGSize) async throws {
      let shown = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated {
            if case .failed = model.status { return true }
            return model.desktopReady && model.display.logicalSize == expected
              && model.display.desktopAccessibilityValue == model.display.resolutionText
              && model.renderer?.hasContent == true
              && model.renderer?.viewport.remoteSize == model.display.remoteSize
          }
        }, object: nil)
      let result = await XCTWaiter.fulfillment(of: [shown], timeout: 18)
      if result != .completed {
        print(
          "DUO_RESIZE_TIMEOUT ready=\(model.desktopReady) visible=\(model.viewerVisible) scene=\(scene.activationState.rawValue) expected=\(expected) announced=\(model.display.remoteSize) selected=\(String(describing: model.renderer?.viewport.remoteSize)) shown=\(String(describing: model.renderer?.presentedViewport?.remoteSize))"
        )
        throw Failure.Timeout
      }
      XCTAssertEqual(model.status, .connected)
      XCTAssertTrue(model.desktopReady)
      XCTAssertEqual(model.display.logicalSize, expected)
    }
    model.display.commitZoom(1)
    for connection in 0..<2 {
      model.connect(profile)
      container.frame = controller.view.bounds
      container.setNeedsLayout()
      container.layoutIfNeeded()
      let pane = try XCTUnwrap(model.display.pane)
      let expected = pane.pixels(at: model.display.displayZoom)
      try await waitForDesktop(expected)
      if connection == 0 {
        var previous = expected
        for zoom: CGFloat in [2, 3, 4, 5] {
          model.display.beginZoomTracking()
          model.display.previewZoom(zoom)
          XCTAssertEqual(model.display.logicalSize, previous)
          model.display.commitZoom(zoom)
          let target = pane.pixels(at: zoom)
          XCTAssertLessThan(target.width, previous.width)
          XCTAssertLessThan(target.height, previous.height)
          try await waitForDesktop(target)
          print("DUO_COMMITTED_ZOOM \(zoom) confirmed=\(model.display.resolutionText)")
          previous = target
        }
      }
      let viewport = try XCTUnwrap(model.renderer?.viewport)
      XCTAssertEqual(model.display.effectiveZoom, 5)
      XCTAssertEqual(viewport.desktopRect.width, pane.size.width, accuracy: 4)
      XCTAssertEqual(viewport.desktopRect.height, pane.size.height, accuracy: 4)
      if connection == 1 {
        container.frame.size.width = controller.view.bounds.width / 2
        container.setNeedsLayout()
        container.layoutIfNeeded()
        let narrow = try XCTUnwrap(model.display.pane)
        XCTAssertLessThan(narrow.size.width, pane.size.width)
        try await waitForDesktop(narrow.pixels(at: 5))
        let rect = try XCTUnwrap(model.renderer?.viewport.desktopRect)
        XCTAssertEqual(rect.width, narrow.size.width, accuracy: 4)
        XCTAssertEqual(rect.height, narrow.size.height, accuracy: 4)
        print("DUO_NARROW_ZOOM_500 confirmed=\(model.display.resolutionText)")
      }
      model.finishSession()
      let closed = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated { model.status == .disconnected }
        }, object: nil)
      await fulfillment(of: [closed], timeout: 12)
    }
  }

  @MainActor
  func testFirstDrawableAtSavedZoomAcrossPaneOrientations() async throws {
    try await checkPaneTransitions(zoom: 4, changePaneShape: true)
  }

  @MainActor
  func testKeyboardResizeAtCurrentZoom() async throws {
    try await checkPaneTransitions(
      zoom: SessionPreferences(defaults: .standard).zoom, changePaneShape: false)
  }

  @MainActor
  private func checkPaneTransitions(zoom: CGFloat, changePaneShape: Bool) async throws {
    let store = ProfileStore()
    let config = try await savedMac()
    let profiles = try await store.load()
    var profile = try XCTUnwrap(profiles.first { $0.host == config.host && $0.security == .apple })
    profile.highPerformance = true
    let defaults = UserDefaults.standard
    let arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    defaults.setVolatileDomain(
      arguments.merging(["remote.displayZoom": zoom]) { _, next in next },
      forName: UserDefaults.argumentDomain)
    let session = SessionModel(store: store)
    defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    XCTAssertEqual(session.display.displayZoom, zoom)
    let scene = try await foregroundTestScene()
    let previousWindow = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    let viewer = UIHostingController(rootView: Viewer(session: session))
    window.rootViewController = controller
    controller.addChild(viewer)
    let container = try XCTUnwrap(viewer.view)
    controller.view.addSubview(container)
    viewer.didMove(toParent: controller)
    window.makeKeyAndVisible()
    container.frame = controller.view.bounds
    window.layoutIfNeeded()
    defer {
      session.disconnect()
      window.isHidden = true
      previousWindow?.makeKeyAndVisible()
    }
    let renderer = try XCTUnwrap(session.renderer)
    let onPresentation = renderer.layoutPresented
    var presentations: [(layout: Viewport, time: TimeInterval)] = []
    renderer.layoutPresented = { viewport, time in
      onPresentation?(viewport, time)
      presentations.append((viewport, time))
    }
    func wait(_ predicate: @escaping @MainActor () -> Bool) async throws {
      let condition = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in MainActor.assumeIsolated { predicate() } }, object: nil)
      let result = await XCTWaiter.fulfillment(of: [condition], timeout: 30)
      if result != .completed {
        print(
          "DUO_REFLOW_TIMEOUT ready=\(session.desktopReady) visible=\(session.viewerVisible) scene=\(scene.activationState.rawValue) pane=\(String(describing: session.display.pane?.size)) announced=\(session.display.remoteSize) logical=\(session.display.logicalSize) texture=\(renderer.viewport.remoteSize) presented=\(String(describing: renderer.presentedViewport?.remoteSize)) samples=\(presentations.count)"
        )
      }
      XCTAssertEqual(result, .completed)
      if result != .completed { throw Failure.Timeout }
    }
    func settled(allowHostSubstitution: Bool = false) -> Bool {
      guard let pane = session.display.pane, let shown = renderer.presentedViewport else {
        return false
      }
      let requested = session.display.logicalSize == pane.pixels(at: zoom)
      let substituted =
        allowHostSubstitution
        && session.notice == String(localized: "This computer kept its current display size.")
      return session.desktopReady && (requested || substituted) && shown.presentationScale == 1
        && shown.reveal == nil
        && shown.viewSize == pane.size && shown.remoteSize == session.display.remoteSize
        && session.display.desktopAccessibilityValue == session.display.resolutionText
    }
    let connectStart = CACurrentMediaTime()
    session.connect(profile)
    try await wait { settled() }
    let firstPicture = try XCTUnwrap(presentations.first)
    print(
      "DUO_CONNECT firstMs=\((firstPicture.time - connectStart) * 1000) firstPixels=\(firstPicture.layout.remoteSize) target=\(session.display.remoteSize)"
    )
    XCTAssertEqual(firstPicture.layout.remoteSize, session.display.remoteSize)

    let generation = session.connectionGeneration
    let firstPane = try XCTUnwrap(session.display.pane).size
    func checkTransition(
      _ label: String, allowHostSubstitution: Bool = false, expected: @escaping (CGSize) -> Bool,
      change: () -> Void
    ) async throws {
      let start = CACurrentMediaTime()
      let index = presentations.count
      change()
      XCTAssertTrue(session.desktopReady)
      XCTAssertNotNil(renderer.presentedViewport)
      try await wait { presentations.dropFirst(index).contains { expected($0.layout.viewSize) } }
      try await wait {
        settled(allowHostSubstitution: allowHostSubstitution)
          && expected(session.display.pane?.size ?? .zero)
      }
      let matches = presentations.dropFirst(index).filter { expected($0.layout.viewSize) }
      let first = try XCTUnwrap(matches.first)
      let incoming = try XCTUnwrap(
        matches.first { $0.layout.remoteSize == session.display.remoteSize })
      let final = try XCTUnwrap(matches.last)
      let openings = matches.compactMap { $0.layout.reveal }
      let retained = matches.prefix { $0.layout.remoteSize != final.layout.remoteSize }
      let intervals = zip(matches, matches.dropFirst()).map { earlier, later in
        later.time - earlier.time
      }
      let longest = intervals.max() ?? 0
      print(
        "DUO_PRESENTATIONS \(label) retained=\(retained.count) opening=\(openings.count) longestGapMs=\(longest * 1000)"
      )
      if !UIAccessibility.isReduceMotionEnabled, first.layout.remoteSize != final.layout.remoteSize,
        first.layout.displayScale == .retaining, final.layout.drawsFullSource
      {
        XCTAssertGreaterThan(openings.count, 1, label)
        XCTAssertNotEqual(openings.first, openings.last, label)
        if incoming.time - first.time > 0.5 {
          XCTAssertGreaterThan(retained.count, 2, label)
          let last = try XCTUnwrap(retained.last)
          XCTAssertLessThan(
            last.layout.desktopRect.minX + last.layout.desktopRect.minY,
            first.layout.desktopRect.minX + first.layout.desktopRect.minY, label)
        }
      }
      XCTAssertNil(final.layout.reveal)
      for sample in matches {
        let viewport = sample.layout
        let rect = viewport.desktopRect
        let picture = viewport.remoteSize
        XCTAssertEqual(rect.width / picture.width, rect.height / picture.height, accuracy: 0.0001)
        if viewport.displayScale == .retaining {
          if let opening = viewport.reveal {
            XCTAssertEqual(viewport.remoteSize, final.layout.remoteSize)
            XCTAssertEqual(
              rect.minX, min(opening.minX, max(0, viewport.viewSize.width - rect.width)),
              accuracy: 0.001)
            XCTAssertEqual(
              rect.minY, min(opening.minY, max(0, viewport.viewSize.height - rect.height)),
              accuracy: 0.001)
            XCTAssertTrue(opening.insetBy(dx: -0.001, dy: -0.001).contains(viewport.visibleDesktop))
          }
          XCTAssertLessThanOrEqual(rect.maxX, viewport.viewSize.width + 0.001)
          XCTAssertLessThanOrEqual(rect.maxY, viewport.viewSize.height + 0.001)
          XCTAssertGreaterThanOrEqual(rect.minX, -0.001)
          XCTAssertGreaterThanOrEqual(rect.minY, -0.001)
          let coverage = max(
            rect.width / viewport.viewSize.width, rect.height / viewport.viewSize.height)
          XCTAssertEqual(coverage, viewport.presentationScale, accuracy: 0.0001)
        } else {
          XCTAssertEqual(rect.minX, 0, accuracy: 1)
          XCTAssertEqual(rect.minY, 0, accuracy: 1)
          XCTAssertGreaterThanOrEqual(rect.width + 0.001, viewport.viewSize.width)
          XCTAssertGreaterThanOrEqual(rect.height + 0.001, viewport.viewSize.height)
        }
      }
      if session.display.logicalSize == session.display.pane?.pixels(at: zoom) {
        XCTAssertEqual(final.layout.desktopRect.width, final.layout.viewSize.width, accuracy: 4)
        XCTAssertEqual(final.layout.desktopRect.height, final.layout.viewSize.height, accuracy: 4)
      } else {
        XCTAssertTrue(allowHostSubstitution)
        XCTAssertNil(session.display.pendingMode)
      }
      XCTAssertEqual(session.connectionGeneration, generation)
      print(
        "DUO_REFLOW \(label) firstMs=\((first.time-start)*1000) targetPictureMs=\((incoming.time-start)*1000) settledMs=\((final.time-start)*1000) retained=\(retained.count) openings=\(openings.count) firstPixels=\(first.layout.remoteSize) targetPixels=\(final.layout.remoteSize) pane=\(final.layout.viewSize)"
      )
    }
    if session.laptopInput == nil {
      try await checkTransition(
        "keyboard-open", allowHostSubstitution: !changePaneShape,
        expected: { $0.height < firstPane.height - 44 },
        change: session.toggleKeyboard)
      if changePaneShape {
        let typingPane = try XCTUnwrap(session.display.pane).size
        let fullFrame = container.frame
        let narrowWidth = (fullFrame.width * 0.65).rounded()
        try await checkTransition(
          "pane-while-typing",
          expected: { $0.width == narrowWidth && $0.height <= typingPane.height + 1 },
          change: {
            container.frame.size.width = narrowWidth
            container.layoutIfNeeded()
          })
        try await checkTransition(
          "restore-while-typing", expected: { $0 == typingPane },
          change: {
            container.frame = fullFrame
            container.layoutIfNeeded()
          })
      }
      var keyboardHiddenAt: TimeInterval?
      let observer = NotificationCenter.default.addObserver(
        forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main
      ) { _ in
        MainActor.assumeIsolated { keyboardHiddenAt = CACurrentMediaTime() }
      }
      defer { NotificationCenter.default.removeObserver(observer) }
      let hideStart = CACurrentMediaTime()
      try await checkTransition(
        "keyboard-close", expected: { $0 == firstPane },
        change: {
          session.toggleKeyboard()
          // The resize is already in flight when the dismissal action returns.
          XCTAssertEqual(session.display.pendingMode?.pixels, firstPicture.layout.remoteSize)
        })
      try await wait { keyboardHiddenAt != nil }
      let hidden = try XCTUnwrap(keyboardHiddenAt)
      print("DUO_KEYBOARD_DISMISS hiddenMs=\((hidden - hideStart) * 1000)")
    } else if !changePaneShape {
      throw XCTSkip("The docked keyboard test requires an undivided desktop.")
    }
    if changePaneShape {
      let long = min(firstPane.width, firstPane.height).rounded(.down)
      let short = (long * 0.75).rounded(.down)
      // Reverse on the first moving presentation, before the Mac answers the
      // first request. No picture at the abandoned size may reach the display.
      let baseline = try XCTUnwrap(renderer.presentedViewport)
      let start = presentations.count
      let original = container.frame
      let opposite = CGSize(width: firstPane.height, height: firstPane.width)
      let interrupted = expectation(description: "Reversed an active resize")
      let collect = renderer.layoutPresented
      func resizeContainer(_ frame: CGRect) {
        UIView.animate(withDuration: 0.35, delay: 0, options: [.beginFromCurrentState]) {
          container.frame = frame
          container.setNeedsLayout()
          container.layoutIfNeeded()
        }
      }
      renderer.layoutPresented = { layout, time in
        collect?(layout, time)
        guard layout.viewSize != baseline.viewSize else { return }
        renderer.layoutPresented = collect
        XCTAssertNotNil(session.display.pendingMode)
        resizeContainer(original)
        interrupted.fulfill()
      }
      resizeContainer(CGRect(origin: original.origin, size: opposite))
      await fulfillment(of: [interrupted], timeout: 6)
      renderer.layoutPresented = collect
      try await wait {
        settled() && session.display.pendingMode == nil && renderer.viewport.viewSize == firstPane
      }
      XCTAssertEqual(session.connectionGeneration, generation)
      let reversal = presentations.dropFirst(start)
      XCTAssertTrue(reversal.allSatisfy { $0.layout.remoteSize == baseline.remoteSize })
      XCTAssertEqual(reversal.last?.layout.viewSize, firstPane)
      print("DUO_REVERSAL layouts=\(reversal.count) desktop=\(baseline.remoteSize)")
      for size in [CGSize(width: short, height: long), CGSize(width: long, height: short)] {
        try await checkTransition(
          "pane", expected: { $0 == size },
          change: {
            container.frame = CGRect(origin: .zero, size: size)
            container.setNeedsLayout()
            container.layoutIfNeeded()
          })
      }
    }
    session.finishSession()
    try await wait { session.status == .disconnected }
  }

  @MainActor
  func testLaptopInputOnConnectedMac() async throws {
    let store = ProfileStore()
    let config = try await savedMac()
    let profiles = try await store.load()
    let profile = try XCTUnwrap(profiles.first { $0.host == config.host && $0.security == .apple })
    let session = SessionModel(store: store)
    let scene = try await foregroundTestScene()
    let previousWindow = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: Viewer(session: session))
    window.makeKeyAndVisible()
    defer {
      session.disconnect()
      window.isHidden = true
      previousWindow?.makeKeyAndVisible()
    }
    func wait(until predicate: @escaping @MainActor () -> Bool) async throws {
      let condition = XCTNSPredicateExpectation(
        predicate: NSPredicate { _, _ in
          MainActor.assumeIsolated { predicate() }
        }, object: nil)
      let result = await XCTWaiter.fulfillment(of: [condition], timeout: 15)
      guard result == .completed else { throw Failure.Timeout }
    }
    func descendant<T: UIView>(_ type: T.Type, in root: UIView, identifier: String? = nil) -> T? {
      if let view = root as? T, identifier == nil || view.accessibilityIdentifier == identifier {
        return view
      }
      for child in root.subviews {
        if let view = descendant(type, in: child, identifier: identifier) { return view }
      }
      return nil
    }
    session.connect(profile)
    try await wait { session.desktopReady }
    let canvas = try XCTUnwrap(descendant(CanvasContainer.self, in: window))
    let upper = try XCTUnwrap(
      descendant(InputSurface.self, in: canvas, identifier: "remote-input-surface"))
    let lower = try XCTUnwrap(
      descendant(InputSurface.self, in: canvas, identifier: "remote-trackpad"))
    let keyboard = try XCTUnwrap(descendant(DesktopKeyboard.self, in: canvas))
    let generation = session.connectionGeneration
    let upperRect = upper.frame
    XCTAssertEqual(upperRect.minY, 0, accuracy: 1)
    XCTAssertLessThan(upperRect.maxY, canvas.bounds.midY)
    for _ in 0..<2 {
      try await wait {
        keyboard.isFirstResponder
          && canvas.keyboardLayoutGuide.layoutFrame.height > canvas.safeAreaInsets.bottom + 44
      }
      XCTAssertNil(keyboard.inputAccessoryView)
      XCTAssertEqual(upper.frame, upperRect)
      XCTAssertTrue(lower.isHidden)
      XCTAssertLessThanOrEqual(upper.frame.maxY, canvas.keyboardLayoutGuide.layoutFrame.minY + 1)
      session.selectLaptopInput(.trackpad)
      try await wait { !lower.isHidden && !keyboard.isFirstResponder }
      XCTAssertEqual(upper.frame, upperRect)
      XCTAssertTrue(
        canvas.hitTest(CGPoint(x: lower.frame.midX, y: lower.frame.midY), with: nil) === lower)
      XCTAssertGreaterThanOrEqual(lower.frame.minY, upperRect.maxY)
      session.selectLaptopInput(.keyboard)
    }
    try await wait { keyboard.isFirstResponder }
    // Cover several of the former media timeout intervals with no user input.
    let interrupted = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in
        MainActor.assumeIsolated {
          session.status != .connected || session.connectionGeneration != generation
        }
      }, object: nil)
    let stability = await XCTWaiter.fulfillment(of: [interrupted], timeout: 70)
    XCTAssertEqual(stability, .timedOut)
    XCTAssertEqual(session.connectionGeneration, generation)
    XCTAssertEqual(session.status, .connected)
    XCTAssertTrue(session.desktopReady)
    print(
      "DUO_IDLE seconds=70 connections=\(session.connectionGeneration) upper=\(upper.frame) keyboardTop=\(canvas.keyboardLayoutGuide.layoutFrame.minY)"
    )
    session.finishSession()
    try await wait { session.status == .disconnected }
  }

  /// The initial request must yield a native video picture without retries.
  @MainActor
  func testHighPerformanceFirstAttempt() async throws {
    var config = try await savedMac()
    config.highPerformance = true
    try await firstPicture(config, releasing: nil)
  }

  /// Keep a real stream on the Mac until it declines the second request.
  /// The waiting viewer must decode after release without another login.
  @MainActor
  func testHighPerformanceReturnsOnSameControlConnection() async throws {
    var config = try await savedMac()
    config.highPerformance = true
    let owner = try await Task.detached { [config] in try Connection(configuration: config) }.value
    defer { owner.disconnect() }
    try await withThrowingTaskGroup(of: Void.self) { tasks in
      let (started, ready) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      tasks.addTask {
        defer { ready.finish() }
        while !Task.isCancelled {
          switch try await owner.nextEvent() {
          case .mediaPackets(.video, _): ready.yield(())
          case .state(.waitingForMedia): throw Failure.MediaInUse
          case .state(.disconnected): return
          case .state(.reconnecting): throw Failure.Closed
          case .failed(let failure): throw failure
          default: continue
          }
        }
      }
      tasks.addTask {
        try await Task.sleep(for: .seconds(35))
        ready.finish()
        throw Failure.Timeout
      }
      defer {
        tasks.cancelAll()
        owner.disconnect()
      }
      for await _ in started {
        try await firstPicture(config, releasing: owner)
        return
      }
      try await tasks.next()
      throw Failure.Closed
    }
  }

  @MainActor
  private func firstPicture(_ config: ConnectionConfig, releasing owner: Connection?) async throws {
    let started = ContinuousClock.now
    let decoder = try MacMediaPlayback(muted: true)
    let connection = try await Task.detached { [config] in try Connection(configuration: config) }
      .value
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          var waiting = false
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .mediaStarted(let width, let height, let tiles, _, let feedback):
              if owner != nil && !waiting { throw Failure.InvalidMessage }
              await decoder.start(width: width, height: height, tiles: tiles, playback: feedback)
            case .mediaPackets(.video, let batch):
              try await decoder.receive(batch.datagrams(), kind: .video)
            case .state(.waitingForMedia):
              guard let owner, !waiting else { throw Failure.MediaInUse }
              waiting = true
              await owner.releaseAndDisconnect()
            case .state(.reconnecting), .state(.disconnected): throw Failure.Closed
            case .failed(let failure): throw failure
            default: continue
            }
          }
          throw CancellationError()
        }
        group.addTask {
          for await image in decoder.images where CVPixelBufferGetWidth(image.buffer) > 0 {
            print("DUO_NATIVE_RETURN firstDecoded=\(started.duration(to: .now))")
            return
          }
          throw Failure.Closed
        }
        group.addTask {
          try await Task.sleep(for: .seconds(25))
          throw Failure.Timeout
        }
        defer {
          group.cancelAll()
          connection.disconnect()
        }
        try await group.next()
      }
    } catch {
      await decoder.stop()
      throw error
    }
    await decoder.stop()
  }

  /// Discard the initial bootstrap and let the real Mac answer the media recovery offer.
  @MainActor
  func testLostVideoBootstrapRecoversOnOriginalConnection() async throws {
    var config = try await savedMac()
    config.highPerformance = true
    let connection = try await Task.detached { [config] in try Connection(configuration: config) }
      .value
    let decoder = try MacMediaPlayback(muted: true)
    defer { connection.disconnect() }
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          var connected = false
          var previousStart: ContinuousClock.Instant?
          var recovering = false
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .state(.connected):
              guard !connected else {
                XCTFail("Media recovery opened a second control connection")
                throw Failure.Closed
              }
              connected = true
            case .mediaStarted(let width, let height, let tiles, _, let feedback):
              let now = ContinuousClock.now
              if let previousStart, now - previousStart >= .seconds(9) { recovering = true }
              previousStart = now
              if recovering {
                await decoder.start(width: width, height: height, tiles: tiles, playback: feedback)
              }
            case .mediaPackets(let kind, let batch):
              if recovering && kind == .video {
                try await decoder.receive(batch.datagrams(), kind: kind)
              }
            case .failed(let error): throw error
            case .state(.reconnecting), .state(.disconnected): throw Failure.Closed
            default: break
            }
          }
          throw CancellationError()
        }
        group.addTask {
          for await image in decoder.images where CVPixelBufferGetWidth(image.buffer) > 0 { return }
          throw Failure.Closed
        }
        group.addTask {
          try await Task.sleep(for: .seconds(35))
          throw Failure.Timeout
        }
        defer {
          group.cancelAll()
          connection.disconnect()
        }
        try await group.next()
      }
    } catch {
      await decoder.stop()
      throw error
    }
    await decoder.stop()
  }

  @MainActor
  func testRetinaMacDesktopDeliversBackingPixels() async throws {
    try await verifyRetinaStream(logical: DesktopSize(width: 952, height: 670))
  }

  @MainActor
  func testRetinaStreamAtLaptopReadingSize() async throws {
    try await verifyRetinaStream(logical: DesktopSize(width: 1004, height: 684))
  }

  @MainActor
  private func verifyRetinaStream(logical: DesktopSize) async throws {
    var config = try await savedMac()
    config.highPerformance = true
    config.initialDesktop = DesktopSize(width: 1920, height: 1080)
    let connection = try await Task.detached { [config] in try Connection(configuration: config) }
      .value
    let playback = try MacMediaPlayback(muted: true)
    defer { connection.disconnect() }
    do {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .desktopGeometry(let w, let h, _, _):
              print("DUO_RETINA_LAYOUT \(w)x\(h)")
            case .mediaStarted(let w, let h, let tiles, _, let feedback):
              await playback.start(width: w, height: h, tiles: tiles, playback: feedback)
            case .mediaPackets(let kind, let batch):
              await playback.receive(try batch.datagrams(), kind: kind)
            case .mediaClock(let kind, let source, let rtp, let ntp):
              playback.clock.update(kind: kind, source: source, rtp: rtp, ntp: ntp)
            case .failed(let error): throw error
            case .state(.disconnected): throw Failure.Closed
            default: continue
            }
          }
          throw CancellationError()
        }
        group.addTask {
          var requested = false
          var previous = CGSize.zero
          for await image in playback.images {
            let aperture = CVImageBufferGetCleanRect(image.buffer).size
            if aperture != previous {
              print("DUO_RETINA_APERTURE \(aperture)")
              previous = aperture
            }
            // The encoder pads the right and bottom of a picture to block boundaries.
            let width = Int(logical.width) * 2
            let height = Int(logical.height) * 2
            if requested && (width..<width + 32).contains(Int(aperture.width))
              && (height..<height + 32).contains(Int(aperture.height))
            {
              return
            }
            if !requested && aperture.width >= 1920 {
              requested = true
              try connection.send(command: .resizeRetina(logicalSize: logical))
            }
          }
          throw CancellationError()
        }
        group.addTask {
          try await Task.sleep(for: .seconds(25))
          throw Failure.Timeout
        }
        defer {
          group.cancelAll()
          connection.disconnect()
        }
        try await group.next()
      }
    } catch {
      await playback.stop()
      throw error
    }
    await playback.stop()
  }

  @MainActor
  func testNativeMacAudioAndVideo() async throws {
    var config = try await savedMac()
    config.highPerformance = true
    let verifyStereo = ProcessInfo.processInfo.environment["REMOTE_VERIFY_STEREO"] == "1"
    let connection = try await Task.detached { [config] in try Connection(configuration: config) }
      .value
    defer { connection.disconnect() }
    let (scheduled, output) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let (tonesFound, toneOutput) = AsyncStream<Void>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let playback = try MacMediaPlayback(muted: false, audioScheduled: { output.yield(()) })
    do {
      try await withThrowingTaskGroup(of: Int.self) { group in
        group.addTask {
          let tones = verifyStereo ? try StereoToneDetector() : nil
          var stereoConfirmed = !verifyStereo
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .mediaStarted(let width, let height, let tiles, _, let feedback):
              await playback.start(width: width, height: height, tiles: tiles, playback: feedback)
            case .mediaClock(let kind, let source, let rtp, let ntp):
              playback.clock.update(kind: kind, source: source, rtp: rtp, ntp: ntp)
            case .mediaPackets(let kind, let batch):
              let packets = try batch.datagrams()
              if case .audio = kind, !stereoConfirmed, let tones {
                for packet in packets where try tones.matches(packet) {
                  stereoConfirmed = true
                  print("DUO_STEREO_TONES_CONFIRMED")
                  toneOutput.yield(())
                  break
                }
              }
              await playback.receive(packets, kind: kind)
            case .failed(let error): throw error
            case .state(.disconnected): throw Failure.Closed
            default: continue
            }
          }
          throw CancellationError()
        }
        group.addTask {
          for await image in playback.images where CVPixelBufferGetWidth(image.buffer) > 0 {
            print(
              "DUO_HEVC_DECODED \(CVPixelBufferGetWidth(image.buffer))x\(CVPixelBufferGetHeight(image.buffer))"
            )
            return 1
          }
          throw CancellationError()
        }
        group.addTask {
          for await _ in scheduled { return 2 }
          throw CancellationError()
        }
        if verifyStereo {
          group.addTask {
            for await _ in tonesFound { return 4 }
            throw CancellationError()
          }
        }
        group.addTask {
          try await Task.sleep(for: .seconds(25))
          throw Failure.Timeout
        }
        defer {
          connection.disconnect()
          output.finish()
          toneOutput.finish()
          group.cancelAll()
        }
        var received = 0
        let required = verifyStereo ? 7 : 3
        while received != required, let bit = try await group.next() {
          received |= bit
        }
        XCTAssertEqual(received, required)
      }
    } catch {
      await playback.stop()
      throw error
    }
    await playback.stop()
  }

  @MainActor
  private func savedMac() async throws -> ConnectionConfig {
    let store = ProfileStore()
    let host = ProcessInfo.processInfo.environment["REMOTE_TEST_HOST"]
    let profiles = try await store.load().filter {
      $0.security == .apple && (host == nil || $0.host == host)
    }
    guard profiles.count == 1, let profile = profiles.first,
      let identity = try await store.trustedKey(for: profile)
    else {
      throw XCTSkip("Select a trusted test Mac with REMOTE_TEST_HOST, or save exactly one Mac.")
    }
    return ConnectionConfig(
      host: profile.host, port: profile.port, security: .apple, pixelFormat: profile.pixelFormat,
      trustedServerKey: identity, username: profile.username,
      password: try await store.password(for: profile),
      caPem: Data(), connectTimeoutMs: 10000, messageTimeoutMs: 15000)
  }

  @MainActor
  func testMacConfirmsTwoVirtualDisplaySizes() async throws {
    let config = try await savedMac()
    let connection = try await Task.detached { try Connection(configuration: config) }.value
    defer { connection.disconnect() }
    try await withThrowingTaskGroup(of: Void.self) { tasks in
      tasks.addTask {
        func desktop(width: UInt16? = nil, height: UInt16? = nil) async throws -> Frame {
          var previousSize: CGSize?
          while !Task.isCancelled {
            switch try await connection.nextEvent() {
            case .frame(let frame):
              let size = CGSize(width: Int(frame.width), height: Int(frame.height))
              if previousSize != size {
                print("DUO_SERVER_GEOMETRY \(frame.width)x\(frame.height)")
                previousSize = size
              }
              if frame.patches.isEmpty { continue }
              if width == nil || (frame.width == width && frame.height == height) { return frame }
            case .failed(let error): throw error
            default: continue
            }
          }
          throw CancellationError()
        }
        let original = try await desktop()
        XCTAssertTrue(original.canResize)
        for (w, h) in [
          (UInt16(1536), UInt16(1200)), (UInt16(1700), UInt16(1040)),
          (original.width, original.height),
        ] {
          try connection.send(command: .resize(width: w, height: h))
          let confirmed = try await desktop(width: w, height: h)
          print("DUO_CONFIRMED_DISPLAY \(confirmed.width)x\(confirmed.height)")
        }
        try connection.send(command: .finish)
        while !Task.isCancelled {
          switch try await connection.nextEvent() {
          case .state(.disconnected): return
          case .failed(let error): throw error
          default: continue
          }
        }

      }
      tasks.addTask {
        try await Task.sleep(for: .seconds(30))
        throw Failure.Timeout
      }
      defer {
        tasks.cancelAll()
        connection.disconnect()
      }
      try await tasks.next()
    }
  }

  private static func hasVisibleDetail(_ patch: Patch) -> Bool {
    let width = Int(patch.width)
    let height = Int(patch.height)
    guard width >= 64, height >= 32, patch.pixels.count == width * height * 4 else { return false }
    var detailedRows = 0
    for row in stride(from: 0, to: height, by: max(1, height / 32)) {
      var low = 255
      var high = 0
      for column in stride(from: 0, to: width, by: max(1, width / 64)) {
        let intensity = Int(patch.pixels[(row * width + column) * 4 + 1])
        low = min(low, intensity)
        high = max(high, intensity)
      }
      if high - low >= 32 { detailedRows += 1 }
      if detailedRows >= 6 { return true }
    }
    return false
  }
}

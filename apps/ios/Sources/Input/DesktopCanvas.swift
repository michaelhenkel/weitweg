import MetalKit
import SwiftUI

struct CanvasConfiguration: Equatable {
  let rendering: Bool
  let connected: Bool
  let desktopDescription: String
  let menuOpen: Bool
  let preferredTouchMode: DesktopTouchMode?
  let showKeyboard: Bool
  let fitGeneration: Int
  let resizeToWindow: Bool
  let canResize: Bool
  let displayZoom: CGFloat

  @MainActor init(session: SessionModel) {
    rendering = session.viewerVisible && session.status == .connected
    connected = rendering && session.desktopReady
    desktopDescription = session.display.desktopAccessibilityValue
    menuOpen = session.controlsVisible
    preferredTouchMode = session.preferredTouchMode
    showKeyboard = session.showKeyboard
    fitGeneration = session.display.fitGeneration
    resizeToWindow = session.display.resizeToWindow
    canResize = session.display.canResize
    displayZoom = session.display.displayZoom
  }
}

struct DesktopCanvas: UIViewRepresentable {
  let session: SessionModel
  let configuration: CanvasConfiguration
  func makeUIView(context: Context) -> CanvasContainer {
    CanvasContainer(session: session, configuration: configuration)
  }
  func updateUIView(_ view: CanvasContainer, context: Context) {
    view.update(configuration: configuration)
  }
}

@MainActor
final class CanvasContainer: UIView {
  private let desktop = DesktopSurface()
  private let input = InputSurface()
  private let trackpad = InputSurface()
  private let keyboard = DesktopKeyboard()
  private lazy var arrows = KeyboardArrows { [weak session] symbol in
    session?.sendKeystroke(symbol)
  }
  private var laptopMode: LaptopInputMode?
  private let session: SessionModel
  private var configuration: CanvasConfiguration
  private var renderer: DesktopRenderer?
  private var fitGeneration = 0
  private var focusUpdate: Task<Void, Never>?

  init(session: SessionModel, configuration: CanvasConfiguration) {
    self.session = session
    self.configuration = configuration
    super.init(frame: .zero)
    clipsToBounds = true
    desktop.isHidden = !configuration.rendering
    input.isHidden = !configuration.connected
    backgroundColor = .clear
    addSubview(desktop)
    addSubview(input)
    addSubview(trackpad)
    addSubview(keyboard)
    keyboard.session = session
    // A change to the docked keyboard can resize the visible desktop without
    // changing this container's bounds. Follow the keyboard's layout pass.
    keyboard.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      keyboard.leadingAnchor.constraint(equalTo: keyboardLayoutGuide.leadingAnchor),
      keyboard.trailingAnchor.constraint(equalTo: keyboardLayoutGuide.trailingAnchor),
      keyboard.topAnchor.constraint(equalTo: keyboardLayoutGuide.topAnchor),
      keyboard.bottomAnchor.constraint(equalTo: keyboardLayoutGuide.bottomAnchor),
    ])
    trackpad.accessibilityIdentifier = "remote-trackpad"
    trackpad.backgroundColor = .secondarySystemBackground
    trackpad.mode = .separateTrackpad
    input.accessibilityIdentifier = "remote-input-surface"
    input.accessibilityValue = configuration.desktopDescription
    input.session = session
    trackpad.session = session
    do {
      let renderer = try session.attachCanvas(self, view: desktop)
      self.renderer = renderer
      fitGeneration = configuration.fitGeneration
      #if REMOTE_MEASUREMENT
        if ClickLatency.enabled {
          renderer.latency.report = { [weak input] result in input?.accessibilityValue = result }
        }
        if ProcessInfo.processInfo.arguments.contains("--measure-first-presentation") {
          renderer.latency.firstMarker = { [weak input] point in input?.measureFirstClick(at: point)
          }
        }
      #endif
      input.renderer = renderer
      trackpad.renderer = renderer
    } catch {
      let label = UILabel()
      label.text = SessionFailure(error).message
      label.textColor = .white
      label.numberOfLines = 0
      label.translatesAutoresizingMaskIntoConstraints = false
      addSubview(label)
      NSLayoutConstraint.activate([
        label.centerXAnchor.constraint(equalTo: centerXAnchor),
        label.centerYAnchor.constraint(equalTo: centerYAnchor),
        label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
      ])
    }
  }

  required init?(coder: NSCoder) { nil }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    renderer?.setActive(window != nil && configuration.rendering)
    scheduleFocusUpdate()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let division = reservedRegions(kind: .division).first?.frame
    let regions = CanvasLayout.regions(in: bounds, division: division)
    let lower = regions.trackpad.flatMap { $0.minY >= regions.desktop.maxY ? $0 : nil }
    if lower != nil, configuration.connected {
      if laptopMode == nil { setLaptopMode(session.laptopInput ?? .keyboard) }
    } else {
      if lower == nil, session.viewerVisible, !bounds.isEmpty, window != nil, renderer != nil {
        session.laptopInput = nil
      }
      if laptopMode != nil { setLaptopMode(nil) }
    }
    var upper = regions.desktop
    let keyboardRect = keyboardLayoutGuide.layoutFrame
    var arrowFrame: CGRect?
    if lower == nil, keyboard.isFirstResponder, keyboardRect.height > safeAreaInsets.bottom,
      keyboardRect.minY > upper.minY, keyboardRect.intersects(upper)
    {
      upper.size.height = keyboardRect.minY - upper.minY
      // Reserve both the keyboard and its navigation row in this layout pass.
      // A separate input accessory makes UIKit announce two desktop heights.
      if upper.height > KeyboardArrows.height {
        upper.size.height -= KeyboardArrows.height
        arrowFrame = CGRect(
          x: upper.minX, y: upper.maxY, width: upper.width, height: KeyboardArrows.height)
      }
    }
    if let arrowFrame {
      arrows.frame = arrowFrame
      if arrows.superview == nil { addSubview(arrows) }
    } else {
      arrows.removeFromSuperview()
    }
    desktop.frame = upper
    let touchMode = DesktopTouchMode.undivided(
      in: bounds, division: division, preferred: configuration.preferredTouchMode)
    input.mode = touchMode == .trackpad ? .desktopTrackpad : .direct
    input.frame = upper
    trackpad.isHidden =
      !configuration.connected || regions.trackpad == nil || laptopMode == .keyboard
    if trackpad.isHidden { trackpad.endPointerMotion() }
    if let region = regions.trackpad { trackpad.frame = region }
    update()
  }

  func setLaptopMode(_ mode: LaptopInputMode?) {
    guard laptopMode != mode else { return }
    laptopMode = mode
    if let mode { session.laptopInput = mode }
    setNeedsLayout()
    scheduleFocusUpdate()
  }

  func toggleKeyboard() {
    if let laptopMode {
      setLaptopMode(laptopMode == .keyboard ? .trackpad : .keyboard)
    } else {
      session.showKeyboard.toggle()
    }
  }

  func update(configuration: CanvasConfiguration) {
    let focusChanged =
      configuration.connected != self.configuration.connected
      || configuration.showKeyboard != self.configuration.showKeyboard
      || configuration.menuOpen != self.configuration.menuOpen
    if self.configuration.desktopDescription != configuration.desktopDescription {
      #if REMOTE_MEASUREMENT
        if !ClickLatency.enabled { input.accessibilityValue = configuration.desktopDescription }
      #else
        input.accessibilityValue = configuration.desktopDescription
      #endif
    }
    if configuration.preferredTouchMode != self.configuration.preferredTouchMode {
      setNeedsLayout()
    }
    self.configuration = configuration
    desktop.isHidden = !configuration.rendering
    input.isHidden = !configuration.connected
    if focusChanged { setNeedsLayout() }
    update()
    renderer?.setActive(window != nil && configuration.rendering)
    if focusChanged { scheduleFocusUpdate() }
  }

  private func update() {
    guard let renderer,
      let pane = DesktopPane(
        size: desktop.bounds.size, nativeScale: traitCollection.displayScale,
        singleHEVCPicture: session.profile?.usesMacMedia == true)
    else { return }
    if fitGeneration != configuration.fitGeneration {
      renderer.viewport.fit()
      fitGeneration = configuration.fitGeneration
    }
    session.display.updateDisplay(pane)
  }

  // UIKit focus changes can re-enter SwiftUI. Run them after the current
  // representable update and coalesce superseded connection or keyboard states.
  private func scheduleFocusUpdate() {
    focusUpdate?.cancel()
    guard window != nil, renderer != nil else { return }
    focusUpdate = Task { @MainActor [weak self] in
      guard let self, !Task.isCancelled, self.window != nil else { return }
      self.updateFocus()
    }
  }

  private func updateFocus() {
    if !configuration.connected || configuration.menuOpen {
      releaseFocus()
    } else if laptopMode.map({ $0 == .keyboard }) ?? configuration.showKeyboard {
      if !keyboard.isFirstResponder { keyboard.becomeFirstResponder() }
    } else if !input.isFirstResponder {
      input.becomeFirstResponder()
    }
  }

  func detachCanvas() {
    focusUpdate?.cancel()
    isUserInteractionEnabled = false
    input.endPointerMotion()
    input.renderer = nil
    trackpad.endPointerMotion()
    trackpad.renderer = nil
    renderer = nil
  }

  func releaseFocus() {
    if keyboard.isFirstResponder { _ = keyboard.resignFirstResponder() }
    if input.isFirstResponder { _ = input.resignFirstResponder() }
  }

}

enum LaptopInputMode: Int {
  case keyboard, trackpad
}

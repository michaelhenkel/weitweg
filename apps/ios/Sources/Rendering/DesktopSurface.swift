import MetalKit

@MainActor
final class DesktopSurface: UIView, @MainActor CAMetalDisplayLinkDelegate {
  private final class DrawableView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    /// Metal has presented a picture on this layer.
    var presented = false
  }

  /// Both layouts of a reflow share this coordinate space, pinned to the top
  /// left corner of the pane. UIKit animates the pane around it. Only a change
  /// in the size of a Mac point moves the stage itself.
  private let stage = UIView(frame: .zero)
  private var drawableView = DrawableView()
  /// Earlier layouts in front of the current one, oldest last.
  private var outgoing: [DrawableView] = []
  private static let maximumOutgoing = 2
  private static let fadeDuration: TimeInterval = 0.25
  /// Longer than UIKit takes to rotate a window or move the keyboard.
  private static let settleDuration: TimeInterval = 0.4
  /// Mac points across the current drawable during a reflow.
  private var span: CGFloat?
  /// UIKit points per Mac point with the stage at rest.
  private var stageScale: CGFloat?
  /// The desktop's color at its right edge, from the last reflow.
  private var backdrop = UIColor.black

  var metalLayer: CAMetalLayer { drawableView.metalLayer }
  var isReflowing: Bool { !outgoing.isEmpty }

  override init(frame: CGRect) {
    super.init(frame: frame)
    clipsToBounds = true
    backgroundColor = .black
    stage.layer.anchorPoint = .zero
    stage.layer.position = .zero
    addSubview(stage)
  }

  required init?(coder: NSCoder) { nil }

  func installDrawableLayer(device: any MTLDevice, retaining previous: DesktopSurface? = nil) {
    stopDisplayLink()
    if let previous, previous !== self {
      removeLayers()
      previous.stopDisplayLink()
      drawableView = previous.drawableView
      outgoing = previous.outgoing
      span = previous.span
      stageScale = previous.stageScale
      showsHighRange = previous.showsHighRange
      previous.drawableView = DrawableView()
      previous.outgoing = []
      for view in [drawableView] + outgoing { stage.addSubview(view) }
    } else {
      if drawableView.superview != nil {
        removeLayers()
        drawableView = DrawableView()
      }
      stage.addSubview(drawableView)
    }
    UIView.performWithoutAnimation { drawableView.frame = bounds }
    configure(drawableView, device: device)
    setNeedsLayout()
  }

  private func configure(_ view: DrawableView, device: any MTLDevice) {
    view.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
    view.clipsToBounds = true
    let layer = view.metalLayer
    layer.device = device
    applyRange(to: layer)
    layer.framebufferOnly = true
    layer.maximumDrawableCount = 2
    layer.presentsWithTransaction = false
  }

  /// The current picture has colors brighter than white.
  var showsHighRange = false {
    didSet { if showsHighRange != oldValue { applyRange(to: metalLayer) } }
  }

  private func applyRange(to layer: CAMetalLayer) {
    layer.pixelFormat = showsHighRange ? .rgba16Float : .bgra8Unorm
    layer.colorspace = showsHighRange ? CGColorSpace(name: CGColorSpace.extendedSRGB) : nil
    layer.wantsExtendedDynamicRangeContent = showsHighRange
  }

  private func removeLayers() {
    for view in [drawableView] + outgoing { view.removeFromSuperview() }
    outgoing = []
    backdrop = .black
    backgroundColor = .black
    span = nil
    stageScale = nil
  }

  /// Give the next layout its own drawable behind the one on screen. The last
  /// picture never leaves the display while the GPU prepares its successor.
  func beginReflow(spanning points: CGFloat, over previous: CGFloat) {
    defer { setNeedsLayout() }
    span = points
    guard drawableView.presented, outgoing.count < Self.maximumOutgoing,
      let device = metalLayer.device, previous > 0, drawableView.bounds.width > 0
    else { return }
    if outgoing.isEmpty { stageScale = drawableView.bounds.width / previous }
    stopDisplayLink()
    outgoing.insert(drawableView, at: 0)
    drawableView = DrawableView()
    configure(drawableView, device: device)
    stage.insertSubview(drawableView, at: 0)
    UIView.performWithoutAnimation { backgroundColor = backdrop }
  }

  /// A moving pane can show a corner that neither layout covers. Continue the
  /// desktop's own color there until the earlier layout is gone.
  func extendBackdrop(_ color: SIMD4<Float>) {
    backdrop = UIColor(
      red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1)
    if isReflowing { UIView.performWithoutAnimation { backgroundColor = backdrop } }
  }

  private func removeOutgoing(_ view: DrawableView) {
    view.removeFromSuperview()
    outgoing.removeAll { $0 === view }
    if outgoing.isEmpty { backgroundColor = .black }
  }

  /// The first presentation on the current layer uncovers it.
  func drawablePresented() {
    guard !drawableView.presented else { return }
    drawableView.presented = true
    // A layout already on its way out keeps fading through an interruption.
    for view in outgoing where view.layer.mask == nil { dissolve(view) }
  }

  /// Fade an earlier layout where the current one covers it. The rest stays
  /// opaque until the moving edge of the pane has passed over it.
  private func dissolve(_ view: DrawableView) {
    let size = view.bounds.size
    let next = drawableView.frame.size
    let covered = CALayer()
    covered.frame = CGRect(
      x: 0, y: 0, width: min(size.width, next.width), height: min(size.height, next.height))
    let right = CALayer()
    right.frame = CGRect(
      x: next.width, y: 0, width: max(0, size.width - next.width), height: size.height)
    let bottom = CALayer()
    bottom.frame = CGRect(
      x: 0, y: next.height, width: covered.frame.width, height: max(0, size.height - next.height))
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.duration = Self.fadeDuration + Self.settleDuration
    fade.values = [1, 0, 0]
    fade.keyTimes = [0, NSNumber(value: Self.fadeDuration / fade.duration), 1]
    fade.timingFunctions = [.init(name: .easeInEaseOut), .init(name: .linear)]
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    CATransaction.setCompletionBlock { [weak self, weak view] in
      if let view { self?.removeOutgoing(view) }
    }
    let mask = CALayer()
    mask.frame = view.bounds
    for part in [covered, right, bottom] {
      part.backgroundColor = UIColor.black.cgColor
      mask.addSublayer(part)
    }
    view.layer.mask = mask
    covered.opacity = 0
    covered.add(fade, forKey: nil)
    CATransaction.commit()
  }

  /// Leave no earlier layout behind when the session goes out of sight.
  func finishReflow() {
    guard drawableView.presented else { return }
    for view in outgoing { removeOutgoing(view) }
  }

  var displayUpdate: ((CAMetalDisplayLink.Update) -> Void)?
  private var updateLink: CAMetalDisplayLink?
  private weak var displayScene: UIWindowScene?

  private func stopDisplayLink() {
    updateLink?.invalidate()
    updateLink = nil
    displayScene = nil
  }

  func setDisplayActive(_ active: Bool) {
    guard active, let scene = window?.windowScene else {
      updateLink?.isPaused = true
      return
    }
    if scene !== displayScene {
      updateLink?.invalidate()
      let link = CAMetalDisplayLink(metalLayer: metalLayer)
      link.preferredFrameLatency = 1
      let maximum = Float(scene.screen.maximumFramesPerSecond)
      link.preferredFrameRateRange = .init(
        minimum: min(60, maximum), maximum: maximum, preferred: maximum)
      link.delegate = self
      link.add(to: .main, forMode: .common)
      updateLink = link
      displayScene = scene
    }
    updateLink?.isPaused = false
  }

  func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
    guard link === updateLink else { return }
    displayUpdate?(update)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { stopDisplayLink() }
  }

  var retaining = false {
    didSet {
      if retaining != oldValue {
        drawableView.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
      }
    }
  }

  var fullSourceSize: CGSize? {
    didSet { if fullSourceSize != oldValue { setNeedsLayout() } }
  }

  var pixelSize: CGSize {
    let scale = traitCollection.displayScale
    let panel = CGSize(
      width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    guard let source = fullSourceSize else { return panel }
    // Preserve the source aspect with at most the panel's pixel budget.
    let sameOrientation = (source.width >= source.height) == (panel.width >= panel.height)
    let limit = sameOrientation ? panel : CGSize(width: panel.height, height: panel.width)
    let density = min(limit.width / source.width, limit.height / source.height)
    return CGSize(
      width: max(1, (source.width * density).rounded()),
      height: max(1, (source.height * density).rounded()))
  }

  private var drawableFrame: CGRect {
    guard let fullSourceSize else { return bounds }
    var layout = Viewport()
    layout.resize(view: bounds.size, remote: fullSourceSize, displayScale: .resizing)
    return layout.desktopRect.offsetBy(dx: bounds.minX, dy: bounds.minY)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.isEmpty { return }
    let frame = drawableFrame
    if isReflowing {
      // This layer has no earlier position to move from.
      UIView.performWithoutAnimation { drawableView.frame = frame }
      scaleStage(to: frame)
    } else {
      drawableView.frame = frame
    }
    let size = pixelSize
    if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
      metalLayer.contentsScale = traitCollection.displayScale
      metalLayer.drawableSize = size
    }
  }

  /// Keep a Mac point the same size in every layer. The change of scale joins
  /// the UIKit animation that resizes the pane.
  private func scaleStage(to frame: CGRect) {
    guard let span, let stageScale else { return }
    let scale = frame.width / span
    guard scale != stageScale else { return }
    let shown = stage.layer.presentation()?.affineTransform().a ?? stage.transform.a
    let start = shown * stageScale / scale
    UIView.performWithoutAnimation {
      stage.layer.removeAllAnimations()
      for view in outgoing {
        let last = view.frame
        view.frame = CGRect(
          x: last.minX * scale / stageScale, y: last.minY * scale / stageScale,
          width: last.width * scale / stageScale, height: last.height * scale / stageScale)
      }
      stage.transform = CGAffineTransform(scaleX: start, y: start)
    }
    self.stageScale = scale
    stage.transform = .identity
  }
}

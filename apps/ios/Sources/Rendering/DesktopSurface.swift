import MetalKit

@MainActor
final class DesktopSurface: UIView, @MainActor CAMetalDisplayLinkDelegate {
  private final class DrawableView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
  }

  private var drawableView = DrawableView()
  private(set) var movingBacking: CGSize?
  var metalLayer: CAMetalLayer { drawableView.metalLayer }

  func installDrawableLayer(device: any MTLDevice, retaining previous: DesktopSurface? = nil) {
    movingBacking = nil
    updateLink?.invalidate()
    updateLink = nil
    displayScene = nil
    if drawableView.superview != nil {
      drawableView.removeFromSuperview()
      drawableView = DrawableView()
    }
    if let previous, previous !== self {
      previous.updateLink?.invalidate()
      previous.updateLink = nil
      previous.displayScene = nil
      drawableView = previous.drawableView
      previous.drawableView = DrawableView()
    }
    drawableView.frame = bounds
    clipsToBounds = true
    insertSubview(drawableView, at: 0)
    drawableView.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
    drawableView.clipsToBounds = true
    metalLayer.device = device
    metalLayer.pixelFormat = .bgra8Unorm
    metalLayer.framebufferOnly = true
    metalLayer.maximumDrawableCount = 2
    metalLayer.presentsWithTransaction = false
    setNeedsLayout()
  }

  var displayUpdate: ((CAMetalDisplayLink.Update) -> Void)?
  private var updateLink: CAMetalDisplayLink?
  private weak var displayScene: UIWindowScene?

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
    if window == nil {
      updateLink?.invalidate()
      updateLink = nil
      displayScene = nil
    }
  }

  var retaining = false {
    didSet {
      if retaining != oldValue && movingBacking == nil {
        drawableView.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
      }
    }
  }

  /// The layer clips a centered drawable. UIKit may move the clip between
  /// display-link ticks, but it cannot enlarge the last frame behind Metal.
  var movingExtent: CGSize? {
    guard let movingBacking else { return nil }
    let scale = metalLayer.contentsScale
    return CGSize(width: movingBacking.width / scale, height: movingBacking.height / scale)
  }

  func presentationSize() -> CGSize {
    let layer = drawableView.layer
    let animating = layer.animationKeys()?.isEmpty == false
    if !animating, movingBacking != nil {
      movingBacking = nil
      setNeedsLayout()
    }
    let live = animating ? layer.presentation()?.bounds.size ?? bounds.size : bounds.size
    let moving = live.width > 0 && live.height > 0 && live != drawableView.bounds.size
    if moving && movingBacking == nil && drawableView.contentMode != .scaleAspectFill {
      drawableView.contentMode = .scaleAspectFill
    }
    return moving ? live : bounds.size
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

  override func layoutSubviews() {
    super.layoutSubviews()
    if let fullSourceSize {
      var layout = Viewport()
      layout.resize(view: bounds.size, remote: fullSourceSize, displayScale: .resizing)
      drawableView.frame = layout.desktopRect.offsetBy(dx: bounds.minX, dy: bounds.minY)
    } else {
      drawableView.frame = bounds
    }
    // Allocate for the union once. A reversal can immediately reuse this pool.
    // Keep center gravity through the final pool change. The outgoing drawable
    // still contains the fitted desktop until the next presentation.
    if UIView.inheritedAnimationDuration > 0, retaining || fullSourceSize != nil,
      updateLink != nil, metalLayer.drawableSize.width > 0, metalLayer.drawableSize.height > 0
    {
      let current = metalLayer.drawableSize
      let scale = traitCollection.displayScale
      let extent = CGSize(
        width: max(current.width, ceil(bounds.width * scale)),
        height: max(current.height, ceil(bounds.height * scale)))
      movingBacking = extent
      drawableView.contentMode = .center
      metalLayer.contentsScale = scale
      if current != extent { metalLayer.drawableSize = extent }
      return
    }
    if movingBacking != nil, drawableView.layer.animationKeys()?.isEmpty == false { return }
    movingBacking = nil
    let size = pixelSize
    if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
      metalLayer.contentsScale = traitCollection.displayScale
      metalLayer.drawableSize = size
    }
  }
}

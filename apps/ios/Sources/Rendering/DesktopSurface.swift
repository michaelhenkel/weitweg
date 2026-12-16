import MetalKit

@MainActor
final class DesktopSurface: UIView, @MainActor CAMetalDisplayLinkDelegate {
  private final class DrawableView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
  }

  var rotation: DesktopRotation? {
    didSet {
      if oldValue?.id != rotation?.id { endMotion() }
    }
  }
  var targetPane: CGRect?
  // An interrupted, off-center picture needs per-frame placement. Let
  // Metal handle it instead of applying a second centered layer animation.
  var interruptedLayout: Viewport?
  var remoteSize: CGSize? {
    didSet { if remoteSize != oldValue, motionSource != nil { setNeedsLayout() } }
  }
  private var motionSource: CGSize?
  private var motionDestination: CGSize?
  private(set) var retainedBacking: CGSize?
  private static let motionKey = "desktop.motion"

  private func endMotion() {
    guard motionSource != nil else { return }
    motionSource = nil
    motionDestination = nil
    if retainedBacking != nil {
      UIView.performWithoutAnimation { drawableView.frame = bounds }
    }
    retainedBacking = nil
    drawableView.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
    drawableView.layer.removeAnimation(forKey: Self.motionKey)
    setNeedsLayout()
  }

  /// Size the Metal layer in the same transaction as UIKit's window rotation.
  /// The compositor can then follow every screen refresh even on a static Mac.
  private func animateMotion() -> Bool {
    guard interruptedLayout == nil, let source = remoteSize, source.width > 0, source.height > 0,
      !bounds.isEmpty, retaining || fullSourceSize != nil
    else { return false }
    if motionSource == source, motionDestination == bounds.size,
      drawableView.layer.animation(forKey: Self.motionKey) != nil
    {
      return true
    }
    guard UIView.inheritedAnimationDuration > 0, let start = layer.presentation()?.frame,
      !start.isEmpty, metalLayer.drawableSize.width > 0, metalLayer.drawableSize.height > 0
    else { return false }
    let animation: CAAnimation
    // A reversal can return to the original Mac mode before a new picture
    // arrives. Keep the previous edge fill until the desktop covers the pane.
    let previous = fullSourceSize == source ? metalLayer.drawableSize : nil
    if let rotation, let canvas = superview, canvas.bounds.size == rotation.destination,
      frame == targetPane
    {
      animation = rotationAnimation(rotation, canvas: canvas, start: start, source: source)
    } else if let timing = layer.animation(forKey: "bounds.size")?.copy() as? CABasicAnimation {
      // Copy the actual spring, including its velocity and damping. The model
      // layer already has the final bounds, so animate absolute values.
      let backing = previous ?? bounds.size
      timing.isAdditive = false
      timing.fromValue = NSValue(
        cgSize: DesktopTransition.aperture(in: start.size, target: backing, source: source))
      timing.toValue = NSValue(
        cgSize: DesktopTransition.aperture(in: bounds.size, target: backing, source: source))
      animation = timing
    } else {
      return false
    }
    motionSource = source
    motionDestination = bounds.size
    retainedBacking = previous
    drawableView.contentMode = .scaleAspectFit
    drawableView.frame = bounds
    if let previous {
      // The compositor can finish before the next display-link callback.
      // Its model must already describe the same fit as the last keyframe.
      drawableView.bounds.size = DesktopTransition.aperture(
        in: bounds.size, target: previous, source: source)
    }
    drawableView.layer.removeAnimation(forKey: "bounds.size")
    drawableView.layer.add(animation, forKey: Self.motionKey)
    resizeDrawable()
    return true
  }

  private func rotationAnimation(
    _ rotation: DesktopRotation, canvas: UIView, start: CGRect, source: CGSize
  ) -> CAKeyframeAnimation {
    let startCanvas = canvas.layer.presentation()?.bounds.size ?? rotation.start
    let animation = CAKeyframeAnimation(keyPath: "bounds.size")
    let matching =
      canvas.layer.animation(forKey: "bounds.size") ?? layer.animation(forKey: "bounds.size")
    animation.duration = matching?.duration ?? UIView.inheritedAnimationDuration
    animation.timingFunction = matching?.timingFunction ?? CATransaction.animationTimingFunction()
    let sizes = rotation.apertures(
      from: startCanvas, pane: start, to: frame, source: source,
      previous: metalLayer.drawableSize)
    animation.values = sizes.map { NSValue(cgSize: $0) }
    return animation
  }

  func motionLayout(for viewport: Viewport) -> Viewport? {
    guard let motionSource, motionSource == viewport.remoteSize,
      let pane = layer.presentation()?.bounds.size,
      let aperture = drawableView.layer.presentation()?.bounds.size,
      min(pane.width, pane.height, aperture.width, aperture.height) > 0
    else { return nil }
    if rotation == nil {
      return pane == viewport.viewSize ? viewport : viewport.fitted(in: pane)
    }
    let target = retainedBacking ?? viewport.viewSize
    let scale =
      min(aperture.width / target.width, aperture.height / target.height)
      * min(target.width / motionSource.width, target.height / motionSource.height)
    let fit = min(pane.width / motionSource.width, pane.height / motionSource.height)
    return viewport.fitted(in: pane, scale: min(1, scale / fit))
  }

  var projection: DesktopProjection? {
    guard let rotation, let canvas = superview?.layer.presentation(),
      let pane = layer.presentation()
    else { return nil }
    return rotation.projection(canvas: canvas.bounds, paneCenter: pane.position)
  }

  private var drawableView = DrawableView()
  var metalLayer: CAMetalLayer { drawableView.metalLayer }

  func installDrawableLayer(device: any MTLDevice, retaining previous: DesktopSurface? = nil) {
    endMotion()
    updateLink?.invalidate()
    updateLink = nil
    displayScene = nil
    if drawableView.superview != nil {
      drawableView.removeFromSuperview()
      drawableView = DrawableView()
    }
    if let previous, previous !== self {
      previous.endMotion()
      previous.updateLink?.invalidate()
      previous.updateLink = nil
      previous.displayScene = nil
      drawableView = previous.drawableView
      previous.drawableView = DrawableView()
    }
    drawableView.frame = bounds
    clipsToBounds = true
    backgroundColor = .black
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
      if retaining != oldValue && motionSource == nil {
        drawableView.contentMode = retaining ? .scaleAspectFit : .scaleAspectFill
      }
    }
  }

  var isMoving: Bool { motionSource != nil }

  func presentationSize() -> CGSize {
    if motionSource != nil, drawableView.layer.animation(forKey: Self.motionKey) == nil {
      endMotion()
    }
    guard let size = layer.presentation()?.bounds.size, size.width > 0, size.height > 0,
      isMoving || layer.animation(forKey: "bounds.size") != nil
    else { return bounds.size }
    return size
  }

  var fullSourceSize: CGSize? {
    didSet { if fullSourceSize != oldValue { setNeedsLayout() } }
  }

  var pixelSize: CGSize {
    if let retainedBacking { return retainedBacking }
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
    if rotation != nil && (targetPane == nil || frame != targetPane) { return }
    if animateMotion() { return }
    if motionSource != nil { endMotion() }
    drawableView.contentMode =
      retaining && interruptedLayout == nil ? .scaleAspectFit : .scaleAspectFill
    if let fullSourceSize {
      var layout = Viewport()
      layout.resize(view: bounds.size, remote: fullSourceSize, displayScale: .resizing)
      drawableView.frame = layout.desktopRect.offsetBy(dx: bounds.minX, dy: bounds.minY)
    } else {
      drawableView.frame = bounds
    }
    resizeDrawable()
  }

  private func resizeDrawable() {
    let size = pixelSize
    if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
      metalLayer.contentsScale = traitCollection.displayScale
      metalLayer.drawableSize = size
    }
  }
}

import MetalKit

/// Presentation only. Neither the clock nor the outgoing texture can admit a Mac mode.
struct DesktopTransition {
  struct Blend {
    let texture: any MTLTexture
    let rect: SIMD4<Float>
    let opacity: Float
  }

  struct Frame {
    let layout: Viewport
    let rect: SIMD4<Float>
    let backdrop: Float
    let outgoing: Blend?
    var needsTransitionPipeline: Bool { outgoing != nil || backdrop < 1 }
  }

  private struct Dissolve {
    let texture: any MTLTexture
    let layout: Viewport
    let start: TimeInterval
    let opacity: Float

    func weight(at time: TimeInterval) -> Float {
      opacity * (1 - DesktopTransition.ease((time - start) / 0.125))
    }
  }

  /// Both textures follow the same scale through the handoff. Start each new
  /// trajectory at the current scale, even when another turn interrupts it.
  private struct Motion {
    let start: TimeInterval
    let initial: CGFloat
    let waiting: Bool

    func scale(at time: TimeInterval) -> CGFloat {
      let elapsed = max(0, time - start)
      if !waiting {
        return initial + (1 - initial) * CGFloat(DesktopTransition.ease(elapsed / 0.22))
      }
      // Pull back while the pane turns. Travel toward full fit as the Mac
      // reflows. Finish at rest if the host declines or never sends a frame.
      let pullback: TimeInterval = 0.34
      let minimum: CGFloat = 0.86
      if elapsed < pullback {
        return initial + (minimum - initial) * CGFloat(DesktopTransition.ease(elapsed / pullback))
      }
      let progress = min(1, (elapsed - pullback) / 3.6)
      let remaining = 1 - progress
      return 1 - (1 - minimum) * remaining * remaining * (1 + 2 * progress)
    }
  }

  private var motion: Motion?
  private var dissolve: Dissolve?
  var isActive: Bool { motion != nil || dissolve != nil }

  mutating func move(from old: Viewport, to new: Viewport, at time: TimeInterval) {
    guard new.zoom == 1, new.displayScale == .retaining || new.drawsFullSource else {
      self = DesktopTransition()
      return
    }
    if new.drawsFullSource {
      settle(at: time)
    } else if old.viewSize != new.viewSize, motion?.waiting != true {
      motion = Motion(start: time, initial: motion?.scale(at: time) ?? 1, waiting: true)
    }
  }

  private mutating func settle(at time: TimeInterval) {
    guard let motion, motion.waiting else { return }
    self.motion = Motion(start: time, initial: motion.scale(at: time), waiting: false)
  }

  private static func ease(_ fraction: TimeInterval) -> Float {
    let t = Float(min(1, max(0, fraction)))
    return t * t * (3 - 2 * t)
  }

  mutating func replace(
    _ texture: any MTLTexture, layout: Viewport, with size: CGSize, at time: TimeInterval
  ) {
    var opacity: Float = 1
    if let dissolve, dissolve.layout.remoteSize == size {
      // A → B → A. Preserve B's contribution and replace A with its fresh picture.
      opacity = 1 - dissolve.weight(at: time)
    }
    dissolve = Dissolve(texture: texture, layout: layout, start: time, opacity: opacity)
    settle(at: time)
  }

  /// The oversized drawable stays centered behind the changing pane.
  private static func rect(for layout: Viewport, in backing: CGSize) -> SIMD4<Float> {
    if layout.drawsFullSource && layout.viewSize == backing { return SIMD4(0, 0, 1, 1) }
    let pane = layout.viewSize
    let desktop = layout.desktopRect
    let width = backing.width
    let height = backing.height
    return SIMD4(
      Float(0.5 + (desktop.minX - pane.width / 2) / width),
      Float(0.5 + (desktop.minY - pane.height / 2) / height),
      Float(desktop.width / width), Float(desktop.height / height))
  }

  mutating func frame(
    for viewport: Viewport, visible: CGSize, centeredIn backing: CGSize? = nil,
    at time: TimeInterval
  ) -> Frame {
    let cover = max(
      visible.width / viewport.viewSize.width, visible.height / viewport.viewSize.height)
    let extent =
      backing
      ?? CGSize(width: viewport.viewSize.width * cover, height: viewport.viewSize.height * cover)
    let scale = motion?.scale(at: time) ?? 1
    if let motion, time > motion.start, scale == 1 { self.motion = nil }
    let layout =
      visible == viewport.viewSize && scale == 1
      ? viewport : viewport.fitted(in: visible, scale: scale)
    var outgoing: Blend?
    if let dissolve {
      let weight = dissolve.weight(at: time)
      if weight > 0 {
        let prior = dissolve.layout.fitted(in: visible, scale: scale)
        outgoing = Blend(
          texture: dissolve.texture, rect: Self.rect(for: prior, in: extent),
          opacity: weight)
      } else {
        self.dissolve = nil
      }
    }
    return Frame(
      layout: layout, rect: Self.rect(for: layout, in: extent),
      backdrop: Float(scale), outgoing: outgoing)
  }
}

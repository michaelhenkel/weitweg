import CoreGraphics

enum VideoGeometry {
  /// Only the control channel identifies the desktop. The HEVC aperture must
  /// contain that desktop at native size or at a single, uniform downscale.
  /// The encoder rounds the coded edges up to a whole block.
  static func content(in aperture: CGRect, for desktop: CGSize) -> CGRect? {
    guard !aperture.isEmpty, desktop.width > 0, desktop.height > 0 else { return nil }
    func aligned(_ extent: CGFloat, to block: CGFloat) -> CGFloat {
      (extent / block).rounded(.up) * block
    }
    func contains(_ size: CGSize, block: CGFloat) -> Bool {
      aligned(size.width, to: block) == aperture.width
        && aligned(size.height, to: block) == aperture.height
    }
    func represents(_ size: CGSize) -> Bool {
      aperture.size == size || contains(size, block: 16) || contains(size, block: 32)
    }
    let size: CGSize
    if represents(desktop) {
      size = desktop
    } else {
      let scale = min(aperture.width / desktop.width, aperture.height / desktop.height)
      guard scale < 1 else { return nil }
      size = CGSize(
        width: (desktop.width * scale).rounded(), height: (desktop.height * scale).rounded())
      guard size.width > 0, size.height > 0,
        represents(size)
      else { return nil }
    }
    return CGRect(
      x: (aperture.midX - size.width / 2).rounded(),
      y: (aperture.midY - size.height / 2).rounded(), width: size.width, height: size.height)
  }
}

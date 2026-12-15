import CoreGraphics

enum VideoGeometry {
  /// The first UDP picture at the new size can precede the TCP layout event.
  /// Prefer the requested mode only when its coded aperture identifies it.
  static func pictureExtent(
    aperture: CGRect, announced: CGSize, pending: CGSize?, previous: CGSize? = nil
  ) -> CGSize? {
    func nativeMatch(_ mode: CGSize) -> Bool {
      let dx = aperture.width - mode.width
      let dy = aperture.height - mode.height
      return (0..<32).contains(dx) && (0..<32).contains(dy)
    }
    func fitsScaledPicture(_ mode: CGSize) -> Bool {
      let content = videoContentRect(aperture: aperture, desktopSize: mode)
      return aperture.width - content.width < 16 && aperture.height - content.height < 16
    }
    guard !aperture.isEmpty else { return announced }
    if nativeMatch(announced) { return announced }
    guard let pending, pending != announced else {
      // TCP can announce the new orientation while UDP still carries a picture
      // of the old one. Keep scaled pictures with the new aspect ratio.
      if let previous, previous != announced, !fitsScaledPicture(announced),
        nativeMatch(previous) || fitsScaledPicture(previous)
      {
        return nil
      }
      return announced
    }
    if nativeMatch(pending) { return pending }
    if let previous, previous != announced, previous != pending,
      !fitsScaledPicture(announced), !fitsScaledPicture(pending),
      nativeMatch(previous) || fitsScaledPicture(previous)
    {
      return nil
    }
    return !fitsScaledPicture(announced) && fitsScaledPicture(pending) ? pending : announced
  }

  /// Apple's low-bandwidth encoder centers the desktop in a block-aligned
  /// picture. Both the clean aperture and Core Image use a lower-left origin.
  static func videoContentRect(aperture: CGRect, desktopSize: CGSize) -> CGRect {
    guard !aperture.isEmpty, desktopSize.width > 0, desktopSize.height > 0 else { return .zero }
    let padded =
      (0..<32).contains(aperture.width - desktopSize.width)
      && (0..<32).contains(aperture.height - desktopSize.height)
    let scale =
      padded ? 1 : min(aperture.width / desktopSize.width, aperture.height / desktopSize.height)
    let width = (desktopSize.width * scale).rounded()
    let height = (desktopSize.height * scale).rounded()
    return CGRect(
      x: (aperture.midX - width / 2).rounded(), y: (aperture.midY - height / 2).rounded(),
      width: width, height: height)
  }
}

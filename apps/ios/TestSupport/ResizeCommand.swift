@testable import Weitweg

extension Command {
  static func resize(width: UInt16, height: UInt16, retina: Bool = false) -> Self {
    .resize(
      mode: VirtualDisplayMode(
        logicalSize: DesktopSize(width: width, height: height), retina: retina))
  }
}

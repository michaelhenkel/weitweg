import Metal

/// Finds the part of the desktop that changed between two pictures. After a
/// keystroke that is the text being edited, which Screen Sharing never reports.
struct ChangeFinder {
  /// Cells along each axis. Matches Desktop.metal.
  static let side = 64
  /// A taller change is a scrolled or redrawn window, not a line of text.
  private static let maximumRows = side / 5

  private let compare: any MTLComputePipelineState

  init(device: any MTLDevice, library: any MTLLibrary) throws {
    guard let function = library.makeFunction(name: "findChanges") else {
      throw RenderError.unavailable
    }
    compare = try device.makeComputePipelineState(function: function)
  }

  /// The buffer is valid once the command has completed.
  func encode(
    from previous: any MTLTexture, to next: any MTLTexture, into command: any MTLCommandBuffer
  ) -> (any MTLBuffer)? {
    guard previous.width == next.width, previous.height == next.height,
      let cells = next.device.makeBuffer(
        length: Self.side * Self.side, options: .storageModeShared),
      let encoder = command.makeComputeCommandEncoder()
    else { return nil }
    encoder.setComputePipelineState(compare)
    encoder.setTexture(previous, index: 0)
    encoder.setTexture(next, index: 1)
    encoder.setBuffer(cells, offset: 0, index: 0)
    encoder.dispatchThreads(
      MTLSize(width: Self.side, height: Self.side, depth: 1),
      threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
    encoder.endEncoding()
    return cells
  }

  /// The changed line as a fraction of the desktop, or nil if none stands out.
  static func line(in buffer: any MTLBuffer) -> CGRect? {
    let cells = buffer.contents().assumingMemoryBound(to: UInt8.self)
    let changed = (0..<side * side).filter { cells[$0] != 0 }
    guard let top = changed.first.map({ $0 / side }), let bottom = changed.last.map({ $0 / side }),
      bottom - top < maximumRows, let left = changed.map({ $0 % side }).min(),
      let right = changed.map({ $0 % side }).max()
    else { return nil }
    let unit = 1 / CGFloat(side)
    return CGRect(
      x: CGFloat(left) * unit, y: CGFloat(top) * unit,
      width: CGFloat(right - left + 1) * unit, height: CGFloat(bottom - top + 1) * unit)
  }
}

import Metal

/// Finds the part of the desktop that changed between two pictures. After a
/// keystroke that is the text being edited, which Screen Sharing never reports.
struct ChangeFinder {
  /// Cells along each axis. Matches Desktop.metal.
  static let side = 64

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

  /// What changed, or nil if the pictures match.
  static func change(in buffer: any MTLBuffer) -> DesktopChange? {
    let cells = buffer.contents().assumingMemoryBound(to: UInt8.self)
    let changed = (0..<side * side).filter { cells[$0] != 0 }
    return changed.isEmpty ? nil : DesktopChange(cells: changed)
  }
}

/// The changed cells of a desktop, in fractions of its width and height.
struct DesktopChange: Sendable {
  /// A taller change is a scrolled or redrawn window, not a line of text.
  private static let maximumRows = ChangeFinder.side / 5

  let centers: [CGPoint]
  /// The area around all cells, or nil if it is too tall for a line of text.
  let line: CGRect?

  /// Cells are numbered from the top left, row by row.
  init(cells: [Int]) {
    let unit = 1 / CGFloat(ChangeFinder.side)
    centers = cells.map {
      CGPoint(
        x: (CGFloat($0 % ChangeFinder.side) + 0.5) * unit,
        y: (CGFloat($0 / ChangeFinder.side) + 0.5) * unit)
    }
    let area = centers.reduce(CGRect.null) {
      $0.union(CGRect(origin: $1, size: .zero).insetBy(dx: -unit / 2, dy: -unit / 2))
    }
    line = !cells.isEmpty && area.height < (CGFloat(Self.maximumRows) + 0.5) * unit ? area : nil
  }
}

import MetalKit

/// One desktop layout giving way to the next, measured in Mac points. macOS
/// keeps windows at their size and distance from the top left corner, so the
/// last picture already shows most of the layout that is on its way.
struct DesktopReflow: Equatable {
  let source: CGSize
  let target: CGSize
  /// UIKit points per Mac point in the destination pane.
  let pointScale: CGFloat

  init?(from source: DesktopMode, to target: DesktopMode, in pane: CGSize) {
    let lengths = [
      source.logical.width, source.logical.height, target.logical.width, target.logical.height,
      pane.width, pane.height,
    ]
    guard source.logical != target.logical, lengths.allSatisfy({ $0 > 0 }) else { return nil }
    self.source = source.logical
    self.target = target.logical
    pointScale = max(pane.width / target.logical.width, pane.height / target.logical.height)
  }

  /// The Mac can supply the same layout at either backing density.
  func isDelivered(by pixels: CGSize) -> Bool {
    pixels == target || pixels == CGSize(width: target.width * 2, height: target.height * 2)
  }
}

/// Matches the structure in Desktop.metal.
struct DesktopSeams {
  var menu: Float = 0
  var status: Float
  var dock: Float = 0
  var backdrop = SIMD4<Float>(0, 0, 0, 1)
}

/// The last picture of the outgoing layout, arranged by the GPU for the next one.
struct ReflowPicture {
  let texture: any MTLTexture
  let reflow: DesktopReflow
  let seams: any MTLBuffer

  init?(texture: any MTLTexture, reflow: DesktopReflow) {
    // Start without movable parts. The search replaces this before the first draw.
    var seams = DesktopSeams(status: Float(reflow.source.width))
    guard
      let buffer = texture.device.makeBuffer(
        bytes: &seams, length: MemoryLayout.size(ofValue: seams), options: .storageModeShared)
    else { return nil }
    self.texture = texture
    self.reflow = reflow
    self.seams = buffer
  }

  /// Valid once the search has completed.
  var foundSeams: DesktopSeams { seams.contents().load(as: DesktopSeams.self) }

  fileprivate var geometry: SIMD4<Float> {
    SIMD4(
      Float(reflow.source.width), Float(reflow.source.height),
      Float(reflow.target.width), Float(reflow.target.height))
  }

  func encode(into encoder: any MTLRenderCommandEncoder) {
    var geometry = geometry
    encoder.setFragmentTexture(texture, index: 1)
    encoder.setFragmentBytes(&geometry, length: MemoryLayout.size(ofValue: geometry), index: 0)
    encoder.setFragmentBuffer(seams, offset: 0, index: 1)
  }
}

/// Finds the status items and the Dock, which move to the new edges of the
/// display while the windows stay in place.
struct SeamFinder {
  /// Must match the limits in Desktop.metal.
  private static let rows = 152
  private static let maximumColumns = 4096
  private let profile: any MTLComputePipelineState
  private let search: any MTLComputePipelineState
  private let detail: any MTLBuffer

  init(device: any MTLDevice, library: any MTLLibrary) throws {
    guard let profile = library.makeFunction(name: "profileDesktop"),
      let search = library.makeFunction(name: "findSeams"),
      let detail = device.makeBuffer(
        length: (Self.rows + Self.maximumColumns) * MemoryLayout<Float>.size,
        options: .storageModePrivate)
    else { throw RenderError.unavailable }
    self.profile = try device.makeComputePipelineState(function: profile)
    self.search = try device.makeComputePipelineState(function: search)
    self.detail = detail
  }

  func encode(_ picture: ReflowPicture, into command: any MTLCommandBuffer) {
    guard let encoder = command.makeComputeCommandEncoder() else { return }
    var geometry = picture.geometry
    let length = MemoryLayout.size(ofValue: geometry)
    let columns = min(Int(picture.reflow.source.width), Self.maximumColumns)
    encoder.setComputePipelineState(profile)
    encoder.setTexture(picture.texture, index: 0)
    encoder.setBuffer(detail, offset: 0, index: 0)
    encoder.setBytes(&geometry, length: length, index: 1)
    encoder.dispatchThreads(
      MTLSize(width: Self.rows + columns, height: 1, depth: 1),
      threadsPerThreadgroup: MTLSize(width: profile.threadExecutionWidth, height: 1, depth: 1))
    encoder.setComputePipelineState(search)
    encoder.setBuffer(picture.seams, offset: 0, index: 1)
    encoder.setBytes(&geometry, length: length, index: 2)
    let one = MTLSize(width: 1, height: 1, depth: 1)
    encoder.dispatchThreads(one, threadsPerThreadgroup: one)
    encoder.endEncoding()
  }
}

/// The Mac's picture replaces its stand-in without moving anything.
struct ReflowDissolve {
  static let duration: TimeInterval = 0.2
  let picture: ReflowPicture
  private var start: TimeInterval?

  init(from picture: ReflowPicture) { self.picture = picture }

  /// Opacity of the outgoing picture, counted from its first draw.
  mutating func opacity(at time: TimeInterval) -> Float {
    let begin = start ?? time
    start = begin
    let t = Float(max(0, min(1, (time - begin) / Self.duration)))
    return 1 - t * t * (3 - 2 * t)
  }
}

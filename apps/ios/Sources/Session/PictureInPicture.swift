import AVKit
import CoreMedia

/// Shows the Mac in a small window while another app is open. An app in the
/// background cannot use Metal, so iOS draws the decoded pictures itself.
@MainActor
final class PictureInPicture: NSObject {
  /// Lies behind the desktop. The window grows out of its frame.
  final class SourceView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
  }

  static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

  let view = SourceView()
  /// The window opened, closed or was paused.
  var changed: (() -> Void)?
  private(set) var isActive = false {
    didSet { if isActive != oldValue { changed?() } }
  }
  private(set) var isPaused = false
  private var controller: AVPictureInPictureController?
  /// Runs with the host clock, so that a picture is due when it arrives.
  private let clock = AVSampleBufferRenderSynchronizer()
  private let receiver: AVSampleBufferVideoRenderer.Receiver
  private var latest: (image: DecodedDesktop, desktop: CGSize)?

  override init() {
    receiver = clock.sampleBufferReceiver(adding: view.display.sampleBufferRenderer)
    super.init()
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    clock.setRate(1, time: now, atHostTime: now)
    view.isUserInteractionEnabled = false
    view.isAccessibilityElement = false
    view.display.videoGravity = .resizeAspect
  }

  /// iOS opens the window by itself when the user leaves the app.
  var isEnabled: Bool {
    get { controller != nil }
    set {
      guard newValue != isEnabled, Self.isSupported || !newValue else { return }
      if newValue {
        let controller = AVPictureInPictureController(
          contentSource: .init(sampleBufferDisplayLayer: view.display, playbackDelegate: self))
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.requiresLinearPlayback = true
        self.controller = controller
      } else {
        stop()
        controller = nil
        latest = nil
        Task { await receiver.flush(removingDisplayedImage: true) }
      }
    }
  }

  func stop() {
    controller?.stopPictureInPicture()
    isPaused = false
    isActive = false
  }

  func show(_ image: DecodedDesktop, desktop: CGSize) {
    guard isEnabled else { return }
    latest = (image, desktop)
    guard !isPaused, let picture = Self.sample(image, showing: desktop) else { return }
    if case .cancelledDueToFlushRequiredToResume = receiver.enqueueImmediately(picture) {
      receiver.flush()
      _ = receiver.enqueueImmediately(picture)
    }
  }

  /// The encoder rounds a picture up to whole blocks. Mark the desktop inside it
  /// so that iOS leaves out the rest.
  static func sample(_ image: DecodedDesktop, showing desktop: CGSize)
    -> CMReadySampleBuffer<CMSampleBuffer.DynamicContent>?
  {
    // The decoder has finished this buffer. Metal and iOS only read its pixels.
    nonisolated(unsafe) let buffer = image.buffer
    if let content = VideoGeometry.content(in: CVImageBufferGetCleanRect(buffer), for: desktop) {
      let full = CGSize(
        width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
      let aperture: [CFString: Any] = [
        kCVImageBufferCleanApertureWidthKey: content.width,
        kCVImageBufferCleanApertureHeightKey: content.height,
        kCVImageBufferCleanApertureHorizontalOffsetKey: content.midX - full.width / 2,
        kCVImageBufferCleanApertureVerticalOffsetKey: content.midY - full.height / 2,
      ]
      CVBufferSetAttachment(
        buffer, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldPropagate)
    }
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
    guard let format else { return nil }
    return CMReadySampleBuffer(
      CMReadySampleBuffer(
        pixelBuffer: CVReadOnlyPixelBuffer(unsafeBuffer: buffer), formatDescription: format,
        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock())))
  }
}

extension PictureInPicture: @MainActor AVPictureInPictureControllerDelegate {
  func pictureInPictureControllerWillStartPictureInPicture(_: AVPictureInPictureController) {
    isActive = true
  }

  func pictureInPictureController(
    _: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error
  ) {
    isActive = false
  }

  func pictureInPictureControllerDidStopPictureInPicture(_: AVPictureInPictureController) {
    isPaused = false
    isActive = false
  }

  func pictureInPictureController(
    _: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler finished: (Bool) -> Void
  ) {
    finished(true)
  }
}

extension PictureInPicture: @MainActor AVPictureInPictureSampleBufferPlaybackDelegate {
  func pictureInPictureController(
    _ controller: AVPictureInPictureController, setPlaying playing: Bool
  ) {
    guard isPaused == playing else { return }
    isPaused = !playing
    controller.invalidatePlaybackState()
    if playing, let latest { show(latest.image, desktop: latest.desktop) }
    changed?()
  }

  func pictureInPictureControllerTimeRangeForPlayback(_: AVPictureInPictureController)
    -> CMTimeRange
  {
    CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
  }

  func pictureInPictureControllerIsPlaybackPaused(_: AVPictureInPictureController) -> Bool {
    isPaused
  }

  func pictureInPictureController(
    _: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    completionHandler()
  }
}

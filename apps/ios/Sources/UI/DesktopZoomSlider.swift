import SwiftUI
import UIKit

struct DesktopZoomSlider: UIViewRepresentable {
  let session: SessionModel

  func makeUIView(context: Context) -> TrackingSlider {
    let slider = TrackingSlider()
    slider.session = session
    slider.isContinuous = true
    slider.minimumValueImage = UIImage(systemName: "minus.magnifyingglass")
    slider.maximumValueImage = UIImage(systemName: "plus.magnifyingglass")
    slider.accessibilityLabel = String(localized: "Desktop zoom")
    slider.accessibilityIdentifier = "desktop-zoom"
    slider.addTarget(slider, action: #selector(TrackingSlider.valueChanged), for: .valueChanged)
    return slider
  }

  func updateUIView(_ slider: TrackingSlider, context: Context) {
    let range = session.display.zoomRange
    slider.isEnabled = range.lowerBound < range.upperBound
    slider.minimumValue = Float(range.lowerBound)
    slider.maximumValue = Float(range.upperBound)
    if !slider.isTracking { slider.setValue(Float(session.display.effectiveZoom), animated: false) }
    slider.accessibilityValue = Double(session.display.effectiveZoom).formatted(
      .percent.precision(.fractionLength(0)))
  }

  final class TrackingSlider: UISlider {
    weak var session: SessionModel?
    private enum TouchState { case idle, dragging, cancelled }
    private var touchState = TouchState.idle
    #if REMOTE_MEASUREMENT
      override var accessibilityValue: String? {
        get {
          guard ZoomMeasurement.enabled, let result = session?.renderer?.zoomMeasurement.result
          else {
            return super.accessibilityValue
          }
          let thumb = thumbRect(
            forBounds: bounds, trackRect: trackRect(forBounds: bounds), value: value)
          return "\(result) \(thumb.midX / max(1, bounds.width))"
        }
        set { super.accessibilityValue = newValue }
      }
    #endif

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
      touchState = .dragging
      session?.display.beginZoomTracking()
      let accepted = super.beginTracking(touch, with: event)
      if !accepted {
        touchState = .cancelled
        session?.display.cancelZoomTracking()
      }
      return accepted
    }

    @objc func valueChanged() {
      switch touchState {
      case .dragging: session?.display.previewZoom(CGFloat(value))
      case .idle: session?.display.commitZoom(CGFloat(value))
      case .cancelled: break
      }
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
      super.endTracking(touch, with: event)
      guard touchState == .dragging else { return }
      touchState = .idle
      guard session?.display.trackingZoom != nil else { return }
      session?.display.commitZoom(CGFloat(value))
    }

    override func accessibilityIncrement() {
      touchState = .idle
      super.accessibilityIncrement()
    }

    override func accessibilityDecrement() {
      touchState = .idle
      super.accessibilityDecrement()
    }

    override func cancelTracking(with event: UIEvent?) {
      touchState = .cancelled
      super.cancelTracking(with: event)
      session?.display.cancelZoomTracking()
    }
  }
}

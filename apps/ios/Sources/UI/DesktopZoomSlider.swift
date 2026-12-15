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
    slider.accessibilityLabel = "Desktop zoom"
    slider.accessibilityIdentifier = "desktop-zoom"
    slider.addTarget(slider, action: #selector(TrackingSlider.valueChanged), for: .valueChanged)
    return slider
  }

  func updateUIView(_ slider: TrackingSlider, context: Context) {
    let range = session.zoomRange
    slider.isEnabled = range.lowerBound < range.upperBound
    slider.minimumValue = Float(range.lowerBound)
    slider.maximumValue = Float(range.upperBound)
    if !slider.isTracking { slider.setValue(Float(session.effectiveZoom), animated: false) }
    slider.accessibilityValue = Double(session.effectiveZoom).formatted(
      .percent.precision(.fractionLength(0)))
  }

  final class TrackingSlider: UISlider {
    weak var session: SessionModel?
    private var trackingTouch = false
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
      trackingTouch = true
      session?.beginZoomTracking()
      let accepted = super.beginTracking(touch, with: event)
      if !accepted {
        trackingTouch = false
        session?.cancelZoomTracking()
      }
      return accepted
    }

    @objc func valueChanged() {
      if trackingTouch {
        session?.previewZoom(CGFloat(value))
      } else {
        session?.commitZoom(CGFloat(value))
      }
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
      super.endTracking(touch, with: event)
      trackingTouch = false
      guard session?.trackingZoom != nil else { return }
      session?.commitZoom(CGFloat(value))
    }

    override func cancelTracking(with event: UIEvent?) {
      trackingTouch = false
      super.cancelTracking(with: event)
      session?.cancelZoomTracking()
    }
  }
}

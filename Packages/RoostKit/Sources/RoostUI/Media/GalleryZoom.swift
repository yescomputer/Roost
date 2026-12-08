import CoreGraphics
import Foundation

/// Image-space zoom bounded by the fitted image, so panning never loses it off screen.
nonisolated struct GalleryZoom: Equatable {
  var scale: CGFloat = 1
  var offset = CGSize.zero
  static let scaleRange: ClosedRange<CGFloat> = 1...6
  /// While the fingers are down a pinch past either limit gives way with resistance; on
  /// release the zoom springs back inside the range.
  static func rubberBand(_ raw: CGFloat) -> CGFloat {
    if raw < scaleRange.lowerBound {
      return max(0.7, scaleRange.lowerBound - (scaleRange.lowerBound - raw) * 0.4)
    }
    if raw > scaleRange.upperBound {
      return scaleRange.upperBound + (raw - scaleRange.upperBound) * 0.3
    }
    return raw
  }
  func transformed(
    factor: CGFloat = 1, translation: CGSize = .zero, anchor: CGPoint,
    canvas: CGSize, image: CGSize, elastic: Bool = false
  ) -> Self {
    let raw = scale * factor
    let nextScale =
      elastic
      ? Self.rubberBand(raw) : min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, raw))
    let relative = nextScale / scale
    let next = CGSize(
      width: offset.width * relative + (canvas.width / 2 - anchor.x) * (relative - 1)
        + translation.width,
      height: offset.height * relative + (canvas.height / 2 - anchor.y) * (relative - 1)
        + translation.height)
    return Self(scale: nextScale, offset: next).bounded(canvas: canvas, image: image)
  }
  func bounded(canvas: CGSize, image: CGSize) -> Self {
    guard scale > 1, canvas.width > 0, canvas.height > 0, image.width > 0, image.height > 0 else {
      return Self(scale: scale)
    }
    let fit = min(canvas.width / image.width, canvas.height / image.height)
    let x = max(0, (image.width * fit * scale - canvas.width) / 2)
    let y = max(0, (image.height * fit * scale - canvas.height) / 2)
    return Self(
      scale: scale,
      offset: CGSize(
        width: min(x, max(-x, offset.width)), height: min(y, max(-y, offset.height))))
  }
  func doubleTapped(at point: CGPoint, canvas: CGSize, image: CGSize) -> Self {
    scale > 1 ? Self() : transformed(factor: 3, anchor: point, canvas: canvas, image: image)
  }
}

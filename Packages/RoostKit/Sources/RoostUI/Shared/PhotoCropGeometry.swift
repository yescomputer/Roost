import CoreGraphics
import Foundation

/// Coordinates always refer to the upright source, independently of preview scale or rotation.
nonisolated enum PhotoCropHandle: String, CaseIterable {
  case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left, move
  var title: String {
    switch self {
    case .topLeft: String(localized: "Top left crop corner")
    case .top: String(localized: "Top crop edge")
    case .topRight: String(localized: "Top right crop corner")
    case .right: String(localized: "Right crop edge")
    case .bottomRight: String(localized: "Bottom right crop corner")
    case .bottom: String(localized: "Bottom crop edge")
    case .bottomLeft: String(localized: "Bottom left crop corner")
    case .left: String(localized: "Left crop edge")
    case .move: String(localized: "Move crop selection")
    }
  }
  var horizontal: Int {
    switch self {
    case .topLeft, .left, .bottomLeft: -1
    case .topRight, .right, .bottomRight: 1
    default: 0
    }
  }
  var vertical: Int {
    switch self {
    case .topLeft, .top, .topRight: -1
    case .bottomLeft, .bottom, .bottomRight: 1
    default: 0
    }
  }
}

nonisolated enum PhotoCropAspect: String, CaseIterable {
  case free, original, square, portrait, landscape, wide, banner
  var title: String {
    switch self {
    case .free: String(localized: "Free")
    case .original: String(localized: "Original ratio")
    case .square: "1:1"
    case .portrait: "4:5"
    case .landscape: "4:3"
    case .wide: "16:9"
    case .banner: "3:1"
    }
  }
  func normalizedRatio(source: CGSize) -> CGFloat? {
    guard source.width > 0, source.height > 0 else { return nil }
    let pixels: CGFloat
    switch self {
    case .free: return nil
    case .original: return 1
    case .square: pixels = 1
    case .portrait: pixels = 4 / 5
    case .landscape: pixels = 4 / 3
    case .wide: pixels = 16 / 9
    case .banner: pixels = 3
    }
    return pixels * source.height / source.width
  }
}

nonisolated struct PhotoCropGeometry {
  let source: CGSize
  private var minimumWidth: CGFloat { 1 / max(1, source.width) }
  private var minimumHeight: CGFloat { 1 / max(1, source.height) }

  private func minimumWidth(for aspect: PhotoCropAspect, ratio: CGFloat) -> CGFloat {
    let pixelMinimum = max(minimumWidth, minimumHeight * ratio)
    guard aspect == .banner else { return pixelMinimum }
    let fullWidth = min(1, ratio)
    // Retain the previous 4x zoom limit and the banner export's 300x100 pixel minimum.
    // A smaller source can only use its full crop; export still rejects undersized images.
    return max(pixelMinimum, min(fullWidth, max(fullWidth / 4, 300 / source.width)))
  }

  /// The same selection after the picture turns a quarter clockwise under it.
  static func turned(_ rect: CGRect) -> CGRect {
    CGRect(x: 1 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
  }

  static func imageFrame(source: CGSize, canvas: CGSize) -> CGRect {
    guard source.width > 0, source.height > 0, canvas.width > 0, canvas.height > 0 else {
      return .zero
    }
    let scale = min(canvas.width / source.width, canvas.height / source.height)
    let size = CGSize(width: source.width * scale, height: source.height * scale)
    return CGRect(
      x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
      width: size.width, height: size.height)
  }

  func preset(_ aspect: PhotoCropAspect, within rect: CGRect) -> CGRect? {
    guard let ratio = aspect.normalizedRatio(source: source) else { return rect }
    var width = min(rect.width, rect.height * ratio)
    width = max(width, minimumWidth(for: aspect, ratio: ratio))
    let height = width / ratio
    guard width <= 1, height <= 1 else { return nil }
    return CGRect(
      x: clamp(rect.midX - width / 2, 0, 1 - width),
      y: clamp(rect.midY - height / 2, 0, 1 - height), width: width, height: height)
  }

  func drag(
    _ handle: PhotoCropHandle, from rect: CGRect, translation: CGSize, imageSize: CGSize,
    aspect: PhotoCropAspect
  ) -> CGRect {
    bounded(
      dragSelection(
        handle, from: rect, translation: translation, imageSize: imageSize, aspect: aspect))
  }

  private func dragSelection(
    _ handle: PhotoCropHandle, from rect: CGRect, translation: CGSize, imageSize: CGSize,
    aspect: PhotoCropAspect
  ) -> CGRect {
    guard imageSize.width > 0, imageSize.height > 0,
      translation.width.isFinite, translation.height.isFinite
    else { return rect }
    let dx = translation.width / imageSize.width
    let dy = translation.height / imageSize.height
    if handle == .move {
      return CGRect(
        x: clamp(rect.minX + dx, 0, 1 - rect.width),
        y: clamp(rect.minY + dy, 0, 1 - rect.height), width: rect.width, height: rect.height)
    }
    guard let ratio = aspect.normalizedRatio(source: source) else {
      let left =
        handle.horizontal < 0 ? clamp(rect.minX + dx, 0, rect.maxX - minimumWidth) : rect.minX
      let right =
        handle.horizontal > 0 ? clamp(rect.maxX + dx, rect.minX + minimumWidth, 1) : rect.maxX
      let top =
        handle.vertical < 0 ? clamp(rect.minY + dy, 0, rect.maxY - minimumHeight) : rect.minY
      let bottom =
        handle.vertical > 0 ? clamp(rect.maxY + dy, rect.minY + minimumHeight, 1) : rect.maxY
      return CGRect(
        x: left, y: top,
        width: handle.horizontal == 0 ? rect.width : right - left,
        height: handle.vertical == 0 ? rect.height : bottom - top)
    }
    let minimum = minimumWidth(for: aspect, ratio: ratio)
    if handle.horizontal == 0 {
      let anchor = handle.vertical < 0 ? rect.maxY : rect.minY
      let available = handle.vertical < 0 ? anchor : 1 - anchor
      let limit = min(available * ratio, 2 * min(rect.midX, 1 - rect.midX))
      guard limit >= minimum else { return rect }
      let width = clamp((rect.height + CGFloat(handle.vertical) * dy) * ratio, minimum, limit)
      let height = width / ratio
      return CGRect(
        x: rect.midX - width / 2, y: handle.vertical < 0 ? anchor - height : anchor,
        width: width, height: height)
    }
    if handle.vertical == 0 {
      let anchor = handle.horizontal < 0 ? rect.maxX : rect.minX
      let available = handle.horizontal < 0 ? anchor : 1 - anchor
      let limit = min(available, 2 * min(rect.midY, 1 - rect.midY) * ratio)
      guard limit >= minimum else { return rect }
      let width = clamp(rect.width + CGFloat(handle.horizontal) * dx, minimum, limit)
      let height = width / ratio
      return CGRect(
        x: handle.horizontal < 0 ? anchor - width : anchor, y: rect.midY - height / 2,
        width: width, height: height)
    }
    let anchorX = handle.horizontal < 0 ? rect.maxX : rect.minX
    let anchorY = handle.vertical < 0 ? rect.maxY : rect.minY
    let availableX = handle.horizontal < 0 ? anchorX : 1 - anchorX
    let availableY = handle.vertical < 0 ? anchorY : 1 - anchorY
    let limit = min(availableX, availableY * ratio)
    guard limit >= minimum else { return rect }
    let proposedWidth = rect.width + CGFloat(handle.horizontal) * dx
    let proposedHeight = rect.height + CGFloat(handle.vertical) * dy
    // Project the pointer onto the ratio-constrained diagonal in display points.
    let wx = imageSize.width * imageSize.width
    let wy = imageSize.height * imageSize.height
    let width = clamp(
      (proposedWidth * wx + proposedHeight * wy / ratio) / (wx + wy / (ratio * ratio)), minimum,
      limit)
    let height = width / ratio
    return CGRect(
      x: handle.horizontal < 0 ? anchorX - width : anchorX,
      y: handle.vertical < 0 ? anchorY - height : anchorY, width: width, height: height)
  }

  private func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
    min(max(value, lower), max(lower, upper))
  }

  /// Rounding at a constrained corner can produce -1 ULP. Keep the saved crop inside the
  /// strict normalized domain without loosening the shared export validation.
  private func bounded(_ rect: CGRect) -> CGRect {
    let width = min(1, max(minimumWidth, rect.width))
    let height = min(1, max(minimumHeight, rect.height))
    let x = clamp(rect.minX, 0, 1 - width)
    let y = clamp(rect.minY, 0, 1 - height)
    return CGRect(x: x, y: y, width: min(width, 1 - x), height: min(height, 1 - y))
  }
}

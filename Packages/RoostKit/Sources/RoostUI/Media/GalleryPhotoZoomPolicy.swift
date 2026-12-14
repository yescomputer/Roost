import CoreGraphics
import Foundation

/// Platform-independent zoom geometry and gesture arbitration decisions for gallery photo pages.
nonisolated enum GalleryPhotoZoomPolicy {
  static let minimumScale: CGFloat = 1
  static let maximumScale: CGFloat = 6
  static let doubleTapScale: CGFloat = 3
  static let zoomEpsilon: CGFloat = 0.01
  static let edgeTolerance: CGFloat = 1
  static let dragDismissDistance: CGFloat = 120
  static let dragDismissFlickDistance: CGFloat = 60
  static let dragDismissFlickVelocity: CGFloat = 600
  static let edgeHandoffCommitFraction: CGFloat = 0.25
  static let edgeHandoffCommitVelocity: CGFloat = 300

  struct EdgeInsets: Equatable, Sendable {
    var top: CGFloat
    var left: CGFloat
    var bottom: CGFloat
    var right: CGFloat

    static let zero = Self(top: 0, left: 0, bottom: 0, right: 0)
  }

  struct OffsetRange: Equatable, Sendable {
    var minX: CGFloat
    var maxX: CGFloat
    var minY: CGFloat
    var maxY: CGFloat
  }

  struct ViewportState: Equatable, Sendable {
    var zoomScale: CGFloat
    var contentInset: EdgeInsets
    var contentOffset: CGPoint
  }

  struct PagingNeighbors: Equatable, Sendable {
    var hasPrevious: Bool
    var hasNext: Bool

    static let none = Self(hasPrevious: false, hasNext: false)
    var hasAny: Bool { hasPrevious || hasNext }
  }

  static func maximumZoomScale(isImageLoaded: Bool) -> CGFloat {
    isImageLoaded ? maximumScale : minimumScale
  }

  static func isZoomed(_ zoomScale: CGFloat) -> Bool {
    zoomScale.isFinite && zoomScale > minimumScale + zoomEpsilon
  }

  static func shouldAnimateProgrammaticZoom(reduceMotion: Bool) -> Bool {
    !reduceMotion
  }

  static func fittedSize(imageSize: CGSize, in viewport: CGSize) -> CGSize {
    guard viewport.width.isFinite, viewport.height.isFinite,
      viewport.width > 0, viewport.height > 0
    else { return .zero }
    guard imageSize.width.isFinite, imageSize.height.isFinite,
      imageSize.width > 0, imageSize.height > 0
    else { return viewport }
    let scale = min(viewport.width / imageSize.width, viewport.height / imageSize.height)
    return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
  }

  static func contentInset(
    viewport: CGSize, fittedSize: CGSize, zoomScale: CGFloat
  ) -> EdgeInsets {
    guard viewport.width > 0, viewport.height > 0, zoomScale.isFinite, zoomScale > 0 else {
      return .zero
    }
    let scaledWidth = fittedSize.width * zoomScale
    let scaledHeight = fittedSize.height * zoomScale
    let horizontal = max(0, (viewport.width - scaledWidth) / 2)
    let vertical = max(0, (viewport.height - scaledHeight) / 2)
    return EdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
  }

  static func offsetRange(
    viewport: CGSize, fittedSize: CGSize, zoomScale: CGFloat
  ) -> OffsetRange {
    let inset = contentInset(viewport: viewport, fittedSize: fittedSize, zoomScale: zoomScale)
    let scaledWidth = fittedSize.width * max(0, zoomScale)
    let scaledHeight = fittedSize.height * max(0, zoomScale)
    let minX = -inset.left
    let maxX = max(minX, scaledWidth - viewport.width + inset.right)
    let minY = -inset.top
    let maxY = max(minY, scaledHeight - viewport.height + inset.bottom)
    return OffsetRange(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
  }

  static func clampedOffset(
    _ offset: CGPoint, viewport: CGSize, fittedSize: CGSize, zoomScale: CGFloat
  ) -> CGPoint {
    let range = offsetRange(viewport: viewport, fittedSize: fittedSize, zoomScale: zoomScale)
    return CGPoint(
      x: min(range.maxX, max(range.minX, offset.x)),
      y: min(range.maxY, max(range.minY, offset.y)))
  }

  static func resetState(viewport: CGSize, fittedSize: CGSize) -> ViewportState {
    let inset = contentInset(viewport: viewport, fittedSize: fittedSize, zoomScale: minimumScale)
    return ViewportState(
      zoomScale: minimumScale,
      contentInset: inset,
      contentOffset: CGPoint(x: -inset.left, y: -inset.top))
  }

  static func doubleTapZoomRect(
    tapPointInContent: CGPoint, viewport: CGSize, fittedSize: CGSize,
    targetScale: CGFloat = doubleTapScale
  ) -> CGRect {
    guard viewport.width > 0, viewport.height > 0,
      fittedSize.width > 0, fittedSize.height > 0,
      targetScale > 0
    else { return .zero }
    let clampedTap = CGPoint(
      x: min(fittedSize.width, max(0, tapPointInContent.x)),
      y: min(fittedSize.height, max(0, tapPointInContent.y)))
    let width = viewport.width / targetScale
    let height = viewport.height / targetScale
    return CGRect(
      x: clampedTap.x - width / 2,
      y: clampedTap.y - height / 2,
      width: width,
      height: height)
  }

  static func doubleTapTarget(
    currentScale: CGFloat, tapPointInContent: CGPoint,
    viewport: CGSize, fittedSize: CGSize, isImageLoaded: Bool
  ) -> ViewportState? {
    guard isImageLoaded, viewport.width > 0, viewport.height > 0,
      fittedSize.width > 0, fittedSize.height > 0
    else { return nil }
    if isZoomed(currentScale) {
      return resetState(viewport: viewport, fittedSize: fittedSize)
    }
    let targetScale = doubleTapScale
    let zoomRect = doubleTapZoomRect(
      tapPointInContent: tapPointInContent, viewport: viewport, fittedSize: fittedSize,
      targetScale: targetScale)
    let desired = CGPoint(
      x: zoomRect.midX * targetScale - viewport.width / 2,
      y: zoomRect.midY * targetScale - viewport.height / 2)
    let inset = contentInset(viewport: viewport, fittedSize: fittedSize, zoomScale: targetScale)
    let offset = clampedOffset(
      desired, viewport: viewport, fittedSize: fittedSize, zoomScale: targetScale)
    return ViewportState(zoomScale: targetScale, contentInset: inset, contentOffset: offset)
  }

  static func rebasedAfterResize(
    currentScale: CGFloat, currentOffset: CGPoint,
    oldViewport: CGSize, oldFittedSize: CGSize,
    newViewport: CGSize, newFittedSize: CGSize
  ) -> ViewportState {
    guard isZoomed(currentScale),
      oldViewport.width > 0, oldViewport.height > 0,
      oldFittedSize.width > 0, oldFittedSize.height > 0,
      newViewport.width > 0, newViewport.height > 0,
      newFittedSize.width > 0, newFittedSize.height > 0
    else {
      return resetState(viewport: newViewport, fittedSize: newFittedSize)
    }
    let clampedScale = min(maximumScale, max(minimumScale, currentScale))
    let oldScaledWidth = oldFittedSize.width * clampedScale
    let oldScaledHeight = oldFittedSize.height * clampedScale
    let normalizedX = min(1, max(0, (currentOffset.x + oldViewport.width / 2) / oldScaledWidth))
    let normalizedY = min(1, max(0, (currentOffset.y + oldViewport.height / 2) / oldScaledHeight))

    let newScaledWidth = newFittedSize.width * clampedScale
    let newScaledHeight = newFittedSize.height * clampedScale
    let desired = CGPoint(
      x: normalizedX * newScaledWidth - newViewport.width / 2,
      y: normalizedY * newScaledHeight - newViewport.height / 2)
    let inset = contentInset(
      viewport: newViewport, fittedSize: newFittedSize, zoomScale: clampedScale)
    let offset = clampedOffset(
      desired, viewport: newViewport, fittedSize: newFittedSize, zoomScale: clampedScale)
    return ViewportState(zoomScale: clampedScale, contentInset: inset, contentOffset: offset)
  }

  /// Decides whether the photo scroll view's pan recognizer should claim a gesture or yield to
  /// an enclosing pager / drag-dismiss recognizer.
  static func shouldInnerPanBegin(
    zoomScale: CGFloat, contentOffset: CGPoint, viewport: CGSize, fittedSize: CGSize,
    direction: CGPoint, neighbors: PagingNeighbors, isImageLoaded: Bool, touchCount: Int = 1,
    isRTL: Bool = false
  ) -> Bool {
    if touchCount >= 2, isImageLoaded {
      return true
    }
    guard isZoomed(zoomScale) else {
      return false
    }
    let isHorizontal = abs(direction.x) > abs(direction.y)
    guard isHorizontal else {
      return true
    }
    let range = offsetRange(viewport: viewport, fittedSize: fittedSize, zoomScale: zoomScale)
    let hasNeighborPastRightEdge = isRTL ? neighbors.hasPrevious : neighbors.hasNext
    let hasNeighborPastLeftEdge = isRTL ? neighbors.hasNext : neighbors.hasPrevious
    if direction.x < 0, contentOffset.x >= range.maxX - edgeTolerance, hasNeighborPastRightEdge {
      return false
    }
    if direction.x > 0, contentOffset.x <= range.minX + edgeTolerance, hasNeighborPastLeftEdge {
      return false
    }
    return true
  }

  /// Returns true when the zoomed photo must block an ancestor dismiss pan (such as UIKit's
  /// zoom-transition interactive dismiss at a scroll view's top edge) while still letting the
  /// inner scroll view pan and bounce.
  static func shouldBlockAncestorDismiss(
    zoomScale: CGFloat, contentOffset: CGPoint, viewport: CGSize, fittedSize: CGSize,
    direction: CGPoint, neighbors: PagingNeighbors, isImageLoaded: Bool, touchCount: Int = 1,
    isRTL: Bool = false
  ) -> Bool {
    guard isZoomed(zoomScale) else { return false }
    return shouldInnerPanBegin(
      zoomScale: zoomScale,
      contentOffset: contentOffset,
      viewport: viewport,
      fittedSize: fittedSize,
      direction: direction,
      neighbors: neighbors,
      isImageLoaded: isImageLoaded,
      touchCount: touchCount,
      isRTL: isRTL)
  }

  /// A horizontal paging container only claims predominantly horizontal drags so vertical
  /// downward drags pass through to system zoom-transition or custom drag-to-dismiss.
  static func shouldPagerPanBegin(direction: CGPoint) -> Bool {
    abs(direction.x) > abs(direction.y)
  }

  static func shouldBeginDragDismiss(
    allowsDragDismiss: Bool, zoomScale: CGFloat, direction: CGPoint
  ) -> Bool {
    allowsDragDismiss
      && !isZoomed(zoomScale)
      && direction.y > 0
      && abs(direction.y) > abs(direction.x)
  }

  static func shouldCompleteDragDismiss(translation: CGPoint, velocity: CGPoint) -> Bool {
    guard translation.y.isFinite, translation.x.isFinite, velocity.y.isFinite,
      translation.y > 0, abs(translation.x) < translation.y / 2
    else { return false }
    return translation.y > dragDismissDistance
      || (translation.y > dragDismissFlickDistance && velocity.y > dragDismissFlickVelocity)
  }

  /// Returns the logical page step (`+1` next, `-1` previous) when dragging past a horizontal
  /// image edge that has a neighbor page, or `nil` when that edge should simply bounce.
  static func edgeHandoffStep(
    overscrollX: CGFloat, neighbors: PagingNeighbors, isRTL: Bool = false
  ) -> Int? {
    guard overscrollX.isFinite, abs(overscrollX) > 0.5 else { return nil }
    if overscrollX > 0 {
      let hasNeighbor = isRTL ? neighbors.hasPrevious : neighbors.hasNext
      guard hasNeighbor else { return nil }
      return isRTL ? -1 : 1
    } else {
      let hasNeighbor = isRTL ? neighbors.hasNext : neighbors.hasPrevious
      guard hasNeighbor else { return nil }
      return isRTL ? 1 : -1
    }
  }

  /// Decides whether releasing a continuous drag that crossed from a zoomed photo edge into
  /// the enclosing pager should commit the adjacent page turn.
  static func shouldCommitEdgeHandoff(
    dragPastEdge: CGFloat, velocityX: CGFloat, pageWidth: CGFloat
  ) -> Bool {
    guard dragPastEdge.isFinite, velocityX.isFinite, pageWidth > 0, abs(dragPastEdge) > 1 else {
      return false
    }
    if abs(dragPastEdge) >= pageWidth * edgeHandoffCommitFraction {
      return true
    }
    // `dragPastEdge` is positive when pulling the right edge left (negative velocityX),
    // and negative when pulling the left edge right (positive velocityX).
    let flickingInSameDirection =
      (dragPastEdge > 0 && velocityX < -edgeHandoffCommitVelocity)
      || (dragPastEdge < 0 && velocityX > edgeHandoffCommitVelocity)
    return flickingInSameDirection && abs(dragPastEdge) > 20
  }
}

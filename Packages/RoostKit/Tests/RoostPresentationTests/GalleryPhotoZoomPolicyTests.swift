import CoreGraphics
import Testing

@testable import RoostUI

struct GalleryPhotoZoomPolicyTests {
  private let viewport = CGSize(width: 400, height: 600)
  private let squareImage = CGSize(width: 1200, height: 1200)

  @Test func scaleBoundsAndProgrammaticAnimationRespectImageLoadAndReduceMotion() {
    #expect(GalleryPhotoZoomPolicy.minimumScale == 1)
    #expect(GalleryPhotoZoomPolicy.maximumScale == 6)
    #expect(GalleryPhotoZoomPolicy.maximumZoomScale(isImageLoaded: false) == 1)
    #expect(GalleryPhotoZoomPolicy.maximumZoomScale(isImageLoaded: true) == 6)
    #expect(!GalleryPhotoZoomPolicy.isZoomed(1))
    #expect(!GalleryPhotoZoomPolicy.isZoomed(1.005))
    #expect(GalleryPhotoZoomPolicy.isZoomed(1.05))
    #expect(GalleryPhotoZoomPolicy.shouldAnimateProgrammaticZoom(reduceMotion: false))
    #expect(!GalleryPhotoZoomPolicy.shouldAnimateProgrammaticZoom(reduceMotion: true))
  }

  @Test func fittedSizeAndInsetsCenterUnzoomedAndWideImages() {
    let squareFitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: viewport)
    #expect(squareFitted == CGSize(width: 400, height: 400))

    let reset = GalleryPhotoZoomPolicy.resetState(viewport: viewport, fittedSize: squareFitted)
    #expect(reset.zoomScale == 1)
    #expect(reset.contentInset == .init(top: 100, left: 0, bottom: 100, right: 0))
    #expect(reset.contentOffset == CGPoint(x: 0, y: -100))

    let wideFitted = GalleryPhotoZoomPolicy.fittedSize(
      imageSize: CGSize(width: 2000, height: 500), in: viewport)
    #expect(wideFitted == CGSize(width: 400, height: 100))
    let wideRange = GalleryPhotoZoomPolicy.offsetRange(
      viewport: viewport, fittedSize: wideFitted, zoomScale: 2)
    #expect(wideRange.minX == 0 && wideRange.maxX == 400)
    #expect(wideRange.minY == -200 && wideRange.maxY == -200)

    #expect(GalleryPhotoZoomPolicy.fittedSize(imageSize: .zero, in: viewport) == viewport)
    #expect(GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: .zero) == .zero)
  }

  @Test func doubleTapCentersTappedPointClampsEdgesAndResetsWhenZoomed() {
    let fitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: viewport)
    #expect(
      GalleryPhotoZoomPolicy.doubleTapTarget(
        currentScale: 1, tapPointInContent: CGPoint(x: 100, y: 200),
        viewport: viewport, fittedSize: fitted, isImageLoaded: false) == nil)

    let tap = CGPoint(x: 100, y: 200)
    let rect = GalleryPhotoZoomPolicy.doubleTapZoomRect(
      tapPointInContent: tap, viewport: viewport, fittedSize: fitted)
    #expect(abs(rect.midX - tap.x) < 0.001)
    #expect(abs(rect.midY - tap.y) < 0.001)
    #expect(abs(rect.width - viewport.width / 3) < 0.001)
    #expect(abs(rect.height - viewport.height / 3) < 0.001)

    let zoomed = GalleryPhotoZoomPolicy.doubleTapTarget(
      currentScale: 1, tapPointInContent: tap,
      viewport: viewport, fittedSize: fitted, isImageLoaded: true)
    #expect(zoomed?.zoomScale == 3)
    #expect(zoomed?.contentInset == .zero)
    #expect(zoomed?.contentOffset == CGPoint(x: 100, y: 300))

    // Verify tapped content coordinate lands at viewport center.
    let screenX = tap.x * 3 - (zoomed?.contentOffset.x ?? 0)
    let screenY = tap.y * 3 - (zoomed?.contentOffset.y ?? 0)
    #expect(abs(screenX - viewport.width / 2) < 0.001)
    #expect(abs(screenY - viewport.height / 2) < 0.001)

    // Tapping near top-left edge clamps flush to (0, 0) without exposing empty space.
    let corner = GalleryPhotoZoomPolicy.doubleTapTarget(
      currentScale: 1, tapPointInContent: CGPoint(x: -40, y: 10),
      viewport: viewport, fittedSize: fitted, isImageLoaded: true)
    #expect(corner?.contentOffset == .zero)

    // Second double-tap while zoomed resets to unzoomed centered state.
    let restored = GalleryPhotoZoomPolicy.doubleTapTarget(
      currentScale: 3, tapPointInContent: .zero,
      viewport: viewport, fittedSize: fitted, isImageLoaded: true)
    #expect(restored == GalleryPhotoZoomPolicy.resetState(viewport: viewport, fittedSize: fitted))
  }

  @Test func resizeRebasesZoomedOffsetInsideNewViewportBounds() {
    let oldFitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: viewport)
    let landscape = CGSize(width: 600, height: 400)
    let newFitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: landscape)
    let rebased = GalleryPhotoZoomPolicy.rebasedAfterResize(
      currentScale: 3, currentOffset: CGPoint(x: 800, y: 600),
      oldViewport: viewport, oldFittedSize: oldFitted,
      newViewport: landscape, newFittedSize: newFitted)
    let newRange = GalleryPhotoZoomPolicy.offsetRange(
      viewport: landscape, fittedSize: newFitted, zoomScale: 3)
    #expect(rebased.zoomScale == 3)
    #expect(rebased.contentOffset.x >= newRange.minX && rebased.contentOffset.x <= newRange.maxX)
    #expect(rebased.contentOffset.y >= newRange.minY && rebased.contentOffset.y <= newRange.maxY)

    let unzoomed = GalleryPhotoZoomPolicy.rebasedAfterResize(
      currentScale: 1, currentOffset: CGPoint(x: 0, y: -100),
      oldViewport: viewport, oldFittedSize: oldFitted,
      newViewport: landscape, newFittedSize: newFitted)
    #expect(
      unzoomed == GalleryPhotoZoomPolicy.resetState(viewport: landscape, fittedSize: newFitted))
  }

  @Test func innerPanArbitrationYieldsWhenUnzoomedOrAtEdgeWithNeighbor() {
    let fitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: viewport)
    let both = GalleryPhotoZoomPolicy.PagingNeighbors(hasPrevious: true, hasNext: true)
    let first = GalleryPhotoZoomPolicy.PagingNeighbors(hasPrevious: false, hasNext: true)
    let last = GalleryPhotoZoomPolicy.PagingNeighbors(hasPrevious: true, hasNext: false)

    // Unzoomed single-finger pan always yields to outer pager or drag-dismiss.
    #expect(
      !GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 1, contentOffset: CGPoint(x: 0, y: -100), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: -200, y: 0), neighbors: both, isImageLoaded: true))
    // Two-finger pan during pinch stays on the photo when loaded.
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 1, contentOffset: CGPoint(x: 0, y: -100), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: -200, y: 0), neighbors: both, isImageLoaded: true, touchCount: 2))

    // Zoomed interior pan belongs to the photo.
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 400, y: 300), viewport: viewport,
        fittedSize: fitted,
        direction: CGPoint(x: -200, y: 0), neighbors: both, isImageLoaded: true))
    // Zoomed vertical pan belongs to the photo even at horizontal edge (blocks drag-dismiss).
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 0), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 0, y: 250), neighbors: both, isImageLoaded: true))

    // At right edge dragging left: yields when next page exists, bounces on last page.
    #expect(
      !GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 300), viewport: viewport,
        fittedSize: fitted,
        direction: CGPoint(x: -200, y: 10), neighbors: first, isImageLoaded: true))
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 300), viewport: viewport,
        fittedSize: fitted,
        direction: CGPoint(x: -200, y: 10), neighbors: last, isImageLoaded: true))
    // At right edge dragging right (back into photo): stays on the photo.
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 300), viewport: viewport,
        fittedSize: fitted,
        direction: CGPoint(x: 200, y: 0), neighbors: both, isImageLoaded: true))

    // At left edge dragging right: yields when previous page exists, bounces on first page.
    #expect(
      !GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 0, y: 300), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 200, y: 10), neighbors: last, isImageLoaded: true))
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 0, y: 300), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 200, y: 10), neighbors: first, isImageLoaded: true))

    // RTL flips which physical edge leads to next vs previous.
    #expect(
      !GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 0, y: 300), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 200, y: 0), neighbors: first, isImageLoaded: true, isRTL: true))
    #expect(
      GalleryPhotoZoomPolicy.shouldInnerPanBegin(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 300), viewport: viewport,
        fittedSize: fitted,
        direction: CGPoint(x: -200, y: 0), neighbors: first, isImageLoaded: true, isRTL: true))
  }

  @Test func dragDismissRequiresUnzoomedDownwardGestureAndEnabledPolicy() {
    #expect(GalleryPhotoZoomPolicy.shouldPagerPanBegin(direction: CGPoint(x: -180, y: 40)))
    #expect(GalleryPhotoZoomPolicy.shouldPagerPanBegin(direction: CGPoint(x: 180, y: -40)))
    #expect(!GalleryPhotoZoomPolicy.shouldPagerPanBegin(direction: CGPoint(x: 20, y: 150)))
    #expect(!GalleryPhotoZoomPolicy.shouldPagerPanBegin(direction: CGPoint(x: 0, y: 0)))

    #expect(
      GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: true, zoomScale: 1, direction: CGPoint(x: 20, y: 150)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: false, zoomScale: 1, direction: CGPoint(x: 0, y: 150)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: true, zoomScale: 2, direction: CGPoint(x: 0, y: 150)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: true, zoomScale: 1, direction: CGPoint(x: 180, y: 100)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldBeginDragDismiss(
        allowsDragDismiss: true, zoomScale: 1, direction: CGPoint(x: 0, y: -150)))

    #expect(
      GalleryPhotoZoomPolicy.shouldCompleteDragDismiss(
        translation: CGPoint(x: 20, y: 130), velocity: CGPoint(x: 0, y: 100)))
    #expect(
      GalleryPhotoZoomPolicy.shouldCompleteDragDismiss(
        translation: CGPoint(x: 10, y: 70), velocity: CGPoint(x: 0, y: 750)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldCompleteDragDismiss(
        translation: CGPoint(x: 10, y: 80), velocity: CGPoint(x: 0, y: 200)))
    #expect(
      !GalleryPhotoZoomPolicy.shouldCompleteDragDismiss(
        translation: CGPoint(x: 80, y: 130), velocity: CGPoint(x: 0, y: 800)))
  }

  @Test func ancestorDismissGuardAndContinuousEdgeHandoffRespectEdgesAndThresholds() {
    let fitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: squareImage, in: viewport)
    let first = GalleryPhotoZoomPolicy.PagingNeighbors(hasPrevious: false, hasNext: true)
    let last = GalleryPhotoZoomPolicy.PagingNeighbors(hasPrevious: true, hasNext: false)

    // Unzoomed never blocks ancestor zoom-transition dismiss.
    #expect(
      !GalleryPhotoZoomPolicy.shouldBlockAncestorDismiss(
        zoomScale: 1, contentOffset: CGPoint(x: 0, y: -100), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 0, y: 200), neighbors: first, isImageLoaded: true))
    // Zoomed blocks ancestor dismiss on downward drag even at the top edge.
    #expect(
      GalleryPhotoZoomPolicy.shouldBlockAncestorDismiss(
        zoomScale: 3, contentOffset: CGPoint(x: 400, y: 0), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: 0, y: 200), neighbors: first, isImageLoaded: true))
    // Zoomed at right edge dragging left yields so outer pager can advance.
    #expect(
      !GalleryPhotoZoomPolicy.shouldBlockAncestorDismiss(
        zoomScale: 3, contentOffset: CGPoint(x: 800, y: 0), viewport: viewport, fittedSize: fitted,
        direction: CGPoint(x: -200, y: 0), neighbors: first, isImageLoaded: true))

    // Continuous edge handoff steps only into existing neighbors, respecting RTL.
    #expect(GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: 12, neighbors: first) == 1)
    #expect(GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: -12, neighbors: first) == nil)
    #expect(GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: 12, neighbors: last) == nil)
    #expect(GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: -12, neighbors: last) == -1)
    #expect(
      GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: -12, neighbors: first, isRTL: true) == 1)
    #expect(
      GalleryPhotoZoomPolicy.edgeHandoffStep(overscrollX: 12, neighbors: first, isRTL: true) == nil)

    // Commit threshold: >= 25% of page width or quick flick past edge.
    #expect(
      GalleryPhotoZoomPolicy.shouldCommitEdgeHandoff(
        dragPastEdge: 110, velocityX: -50, pageWidth: 400))
    #expect(
      GalleryPhotoZoomPolicy.shouldCommitEdgeHandoff(
        dragPastEdge: 40, velocityX: -400, pageWidth: 400))
    #expect(
      !GalleryPhotoZoomPolicy.shouldCommitEdgeHandoff(
        dragPastEdge: 40, velocityX: -50, pageWidth: 400))
    #expect(
      !GalleryPhotoZoomPolicy.shouldCommitEdgeHandoff(
        dragPastEdge: 40, velocityX: 400, pageWidth: 400))
  }
}

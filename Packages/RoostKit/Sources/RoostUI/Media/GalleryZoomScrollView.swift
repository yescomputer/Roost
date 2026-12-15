#if canImport(UIKit)
  import Foundation
  import RoostMedia
  import SwiftUI
  import UIKit

  struct GalleryPhotoSourceIdentity: Equatable {
    let resource: RoostMedia.ImageResource
    let access: ImageAccess
    let loader: ObjectIdentifier
  }

  extension GalleryPhotoZoomPolicy.EdgeInsets {
    fileprivate var uiEdgeInsets: UIEdgeInsets {
      UIEdgeInsets(top: top, left: left, bottom: bottom, right: right)
    }
  }

  /// Native UIKit zooming container for gallery photos. All scale, centering, resize,
  /// double-tap, and paging handoff decisions delegate to `GalleryPhotoZoomPolicy`.
  @MainActor final class GalleryZoomingScrollView: UIScrollView {
    let imageView = UIImageView()
    let doubleTapRecognizer = UITapGestureRecognizer()
    let singleTapRecognizer = UITapGestureRecognizer()

    var neighbors: GalleryPhotoZoomPolicy.PagingNeighbors = .none
    var reduceMotion = false
    var onZoomedChange: ((Bool) -> Void)?
    var onSingleTap: (() -> Void)?

    private(set) var isImageLoaded = false
    private(set) var fittedImageSize: CGSize = .zero

    private struct EdgeHandoffAnchor {
      let edgeOffsetX: CGFloat
      let startTranslationX: CGFloat
      let directionSign: CGFloat
    }

    private var imageAspectSize: CGSize = .zero
    private var fallbackAspectSize: CGSize = .zero
    private var lastLaidOutViewportSize: CGSize = .zero
    private var currentSourceIdentity: GalleryPhotoSourceIdentity?
    private var currentCGImage: CGImage?
    private var lastReportedZoomed = false
    private var lastResetToken = 0
    private var wasSelected = true
    private var isApplyingLayout = false
    private var activeEdgeHandoff: EdgeHandoffAnchor?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      clipsToBounds = true
      showsHorizontalScrollIndicator = false
      showsVerticalScrollIndicator = false
      contentInsetAdjustmentBehavior = .never
      bounces = true
      bouncesZoom = true
      alwaysBounceHorizontal = false
      alwaysBounceVertical = false
      decelerationRate = .normal
      minimumZoomScale = GalleryPhotoZoomPolicy.minimumScale
      maximumZoomScale = GalleryPhotoZoomPolicy.minimumScale

      imageView.contentMode = .scaleAspectFit
      imageView.clipsToBounds = true
      imageView.isUserInteractionEnabled = false
      imageView.backgroundColor = .clear
      imageView.accessibilityIgnoresInvertColors = true
      addSubview(imageView)

      doubleTapRecognizer.numberOfTapsRequired = 2
      doubleTapRecognizer.addTarget(self, action: #selector(handleDoubleTap(_:)))

      singleTapRecognizer.numberOfTapsRequired = 1
      singleTapRecognizer.addTarget(self, action: #selector(handleSingleTap(_:)))
      singleTapRecognizer.require(toFail: doubleTapRecognizer)

      addGestureRecognizer(doubleTapRecognizer)
      addGestureRecognizer(singleTapRecognizer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) is not implemented")
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard !isApplyingLayout, bounds.width > 0, bounds.height > 0 else { return }
      guard bounds.size != lastLaidOutViewportSize else { return }
      relayoutForCurrentBounds(preserveZoom: true)
      reportZoomedIfNeeded(deferCallback: true)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if gestureRecognizer === panGestureRecognizer {
        let velocity = panGestureRecognizer.velocity(in: self)
        let translation = panGestureRecognizer.translation(in: self)
        let direction =
          (abs(velocity.x) > 1 || abs(velocity.y) > 1) ? velocity : translation
        let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
        let allow = GalleryPhotoZoomPolicy.shouldInnerPanBegin(
          zoomScale: zoomScale,
          contentOffset: contentOffset,
          viewport: bounds.size,
          fittedSize: fittedImageSize,
          direction: direction,
          neighbors: neighbors,
          isImageLoaded: isImageLoaded,
          touchCount: panGestureRecognizer.numberOfTouches,
          isRTL: isRTL)
        if !allow { return false }
      }
      return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    func configure(
      image: LoadedImage?,
      sourceIdentity: GalleryPhotoSourceIdentity,
      fallbackAspectSize: CGSize,
      imageLabel: String,
      isSelected: Bool,
      neighbors: GalleryPhotoZoomPolicy.PagingNeighbors,
      reduceMotion: Bool,
      resetToken: Int
    ) {
      self.neighbors = neighbors
      self.reduceMotion = reduceMotion
      self.fallbackAspectSize = fallbackAspectSize

      let sourceChanged = currentSourceIdentity != nil && currentSourceIdentity != sourceIdentity
      currentSourceIdentity = sourceIdentity

      let wasLoaded = isImageLoaded
      let nextLoaded = image != nil
      isImageLoaded = nextLoaded
      maximumZoomScale = GalleryPhotoZoomPolicy.maximumZoomScale(isImageLoaded: nextLoaded)

      imageView.isAccessibilityElement = nextLoaded
      imageView.accessibilityTraits = nextLoaded ? .image : []
      imageView.accessibilityLabel = nextLoaded ? imageLabel : nil

      if let loaded = image {
        let nextAspect = CGSize(
          width: CGFloat(loaded.decoded.sourceWidth),
          height: CGFloat(loaded.decoded.sourceHeight))
        let cgImage = loaded.decoded.image
        let imageChanged = currentCGImage !== cgImage
        let aspectChanged = aspectRatioDiffers(from: imageAspectSize, to: nextAspect)
        imageAspectSize = nextAspect

        if imageChanged {
          currentCGImage = cgImage
          imageView.image = UIImage(cgImage: cgImage)
          if !wasLoaded, loaded.source == .network, !reduceMotion {
            imageView.alpha = 0
            UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut]) {
              self.imageView.alpha = 1
            }
          } else {
            imageView.alpha = 1
          }
        }

        if sourceChanged || !wasLoaded {
          relayoutForCurrentBounds(preserveZoom: false)
          reportZoomedIfNeeded(deferCallback: true)
        } else if aspectChanged {
          relayoutForCurrentBounds(preserveZoom: true)
          reportZoomedIfNeeded(deferCallback: true)
        }
      } else {
        currentCGImage = nil
        imageAspectSize = .zero
        imageView.image = nil
        imageView.alpha = 1
        if wasLoaded || sourceChanged || GalleryPhotoZoomPolicy.isZoomed(zoomScale) {
          relayoutForCurrentBounds(preserveZoom: false)
          reportZoomedIfNeeded(deferCallback: true)
        }
      }

      if wasSelected, !isSelected, GalleryPhotoZoomPolicy.isZoomed(zoomScale) {
        resetZoom(animated: false, deferCallback: true)
      }
      wasSelected = isSelected

      if resetToken != lastResetToken {
        lastResetToken = resetToken
        if GalleryPhotoZoomPolicy.isZoomed(zoomScale) {
          resetZoom(
            animated: GalleryPhotoZoomPolicy.shouldAnimateProgrammaticZoom(
              reduceMotion: reduceMotion),
            deferCallback: true)
        }
      }
    }

    func handleDidZoom() {
      guard !isApplyingLayout else { return }
      if activeEdgeHandoff != nil {
        activeEdgeHandoff = nil
        enclosingPager()?.handoffTarget?.cancelEdgeHandoff(animated: false)
      }
      let inset = GalleryPhotoZoomPolicy.contentInset(
        viewport: bounds.size, fittedSize: fittedImageSize, zoomScale: zoomScale)
      contentInset = inset.uiEdgeInsets
      reportZoomedIfNeeded(deferCallback: false)
    }

    func handleDidScroll() {
      guard !isApplyingLayout, !isZooming, isDragging,
        GalleryPhotoZoomPolicy.isZoomed(zoomScale),
        let pager = enclosingPager(),
        let target = pager.handoffTarget
      else { return }
      let coordinateView = pager.superview ?? window ?? self
      let currentTranslationX = panGestureRecognizer.translation(in: coordinateView).x

      if let anchor = activeEdgeHandoff {
        let deltaX = anchor.startTranslationX - currentTranslationX
        if deltaX * anchor.directionSign > 0 {
          pinContentOffsetX(anchor.edgeOffsetX)
          target.updateEdgeHandoff(deltaX: deltaX)
        } else {
          activeEdgeHandoff = nil
          target.updateEdgeHandoff(deltaX: 0)
        }
        return
      }

      let range = GalleryPhotoZoomPolicy.offsetRange(
        viewport: bounds.size, fittedSize: fittedImageSize, zoomScale: zoomScale)
      let overscrollX: CGFloat
      if contentOffset.x > range.maxX {
        overscrollX = contentOffset.x - range.maxX
      } else if contentOffset.x < range.minX {
        overscrollX = contentOffset.x - range.minX
      } else {
        return
      }
      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      guard
        GalleryPhotoZoomPolicy.edgeHandoffStep(
          overscrollX: overscrollX, neighbors: neighbors, isRTL: isRTL) != nil
      else { return }
      let edgeOffsetX = overscrollX > 0 ? range.maxX : range.minX
      let directionSign: CGFloat = overscrollX > 0 ? 1 : -1
      activeEdgeHandoff = EdgeHandoffAnchor(
        edgeOffsetX: edgeOffsetX,
        startTranslationX: currentTranslationX,
        directionSign: directionSign)
      pinContentOffsetX(edgeOffsetX)
      target.updateEdgeHandoff(deltaX: 0)
    }

    func handleWillEndDragging() -> CGFloat? {
      guard let anchor = activeEdgeHandoff else { return nil }
      activeEdgeHandoff = nil
      guard let pager = enclosingPager(), let target = pager.handoffTarget else {
        return anchor.edgeOffsetX
      }
      let coordinateView = pager.superview ?? window ?? self
      let deltaX = anchor.startTranslationX - panGestureRecognizer.translation(in: coordinateView).x
      let velocityX = panGestureRecognizer.velocity(in: coordinateView).x
      target.finishEdgeHandoff(deltaX: deltaX, velocityX: velocityX, animated: true)
      return anchor.edgeOffsetX
    }

    func handleDidEndDragging() {
      guard activeEdgeHandoff != nil else { return }
      activeEdgeHandoff = nil
      enclosingPager()?.handoffTarget?.cancelEdgeHandoff(animated: true)
    }

    private func pinContentOffsetX(_ x: CGFloat) {
      isApplyingLayout = true
      contentOffset = CGPoint(x: x, y: contentOffset.y)
      isApplyingLayout = false
    }

    private func enclosingPager() -> GalleryPagingScrollView? {
      var current = superview
      while let view = current {
        if let pager = view as? GalleryPagingScrollView { return pager }
        current = view.superview
      }
      return nil
    }

    func performDoubleTap(at pointInImageView: CGPoint) {
      guard
        let target = GalleryPhotoZoomPolicy.doubleTapTarget(
          currentScale: zoomScale,
          tapPointInContent: pointInImageView,
          viewport: bounds.size,
          fittedSize: fittedImageSize,
          isImageLoaded: isImageLoaded)
      else { return }
      applyViewportState(
        target,
        animated: GalleryPhotoZoomPolicy.shouldAnimateProgrammaticZoom(reduceMotion: reduceMotion),
        deferCallback: false)
    }

    func resetZoom(animated: Bool, deferCallback: Bool = false) {
      guard bounds.width > 0, bounds.height > 0 else {
        isApplyingLayout = true
        zoomScale = GalleryPhotoZoomPolicy.minimumScale
        contentInset = .zero
        contentOffset = .zero
        isApplyingLayout = false
        reportZoomedIfNeeded(deferCallback: deferCallback)
        return
      }
      let target = GalleryPhotoZoomPolicy.resetState(
        viewport: bounds.size, fittedSize: fittedImageSize)
      applyViewportState(target, animated: animated, deferCallback: deferCallback)
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
      guard recognizer.state == .ended else { return }
      performDoubleTap(at: recognizer.location(in: imageView))
    }

    @objc private func handleSingleTap(_ recognizer: UITapGestureRecognizer) {
      guard recognizer.state == .ended else { return }
      onSingleTap?()
    }

    private func applyViewportState(
      _ state: GalleryPhotoZoomPolicy.ViewportState, animated: Bool, deferCallback: Bool
    ) {
      let apply = {
        self.isApplyingLayout = true
        self.zoomScale = state.zoomScale
        self.contentInset = state.contentInset.uiEdgeInsets
        self.contentOffset = state.contentOffset
        self.isApplyingLayout = false
      }
      if animated {
        UIView.animate(
          withDuration: 0.28, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
          options: [.beginFromCurrentState, .allowUserInteraction],
          animations: apply)
      } else {
        apply()
      }
      reportZoomedIfNeeded(deferCallback: deferCallback)
    }

    private func relayoutForCurrentBounds(preserveZoom: Bool) {
      let viewport = bounds.size
      guard viewport.width > 0, viewport.height > 0 else { return }
      let targetImageSize =
        imageAspectSize.width > 0 && imageAspectSize.height > 0
        ? imageAspectSize : fallbackAspectSize
      let newFitted = GalleryPhotoZoomPolicy.fittedSize(imageSize: targetImageSize, in: viewport)
      let nextState: GalleryPhotoZoomPolicy.ViewportState
      if preserveZoom, lastLaidOutViewportSize.width > 0, lastLaidOutViewportSize.height > 0,
        fittedImageSize.width > 0, fittedImageSize.height > 0
      {
        nextState = GalleryPhotoZoomPolicy.rebasedAfterResize(
          currentScale: zoomScale,
          currentOffset: contentOffset,
          oldViewport: lastLaidOutViewportSize,
          oldFittedSize: fittedImageSize,
          newViewport: viewport,
          newFittedSize: newFitted)
      } else {
        nextState = GalleryPhotoZoomPolicy.resetState(viewport: viewport, fittedSize: newFitted)
      }

      isApplyingLayout = true
      zoomScale = GalleryPhotoZoomPolicy.minimumScale
      imageView.transform = .identity
      imageView.frame = CGRect(origin: .zero, size: newFitted)
      contentSize = newFitted
      fittedImageSize = newFitted
      lastLaidOutViewportSize = viewport
      zoomScale = nextState.zoomScale
      contentInset = nextState.contentInset.uiEdgeInsets
      contentOffset = nextState.contentOffset
      isApplyingLayout = false
    }

    private func reportZoomedIfNeeded(deferCallback: Bool) {
      let zoomed = GalleryPhotoZoomPolicy.isZoomed(zoomScale)
      guard zoomed != lastReportedZoomed else { return }
      lastReportedZoomed = zoomed
      if deferCallback {
        Task { @MainActor [weak self] in
          guard let self, self.lastReportedZoomed == zoomed else { return }
          self.onZoomedChange?(zoomed)
        }
      } else {
        onZoomedChange?(zoomed)
      }
    }

    private func aspectRatioDiffers(from lhs: CGSize, to rhs: CGSize) -> Bool {
      guard lhs.width > 0, lhs.height > 0, rhs.width > 0, rhs.height > 0 else { return false }
      return abs((lhs.width / lhs.height) - (rhs.width / rhs.height)) > 0.01
    }
  }

  @MainActor struct GalleryZoomScrollView: UIViewRepresentable {
    let image: LoadedImage?
    let sourceIdentity: GalleryPhotoSourceIdentity
    let fallbackAspectSize: CGSize
    let imageLabel: String
    let isSelected: Bool
    let neighbors: GalleryPhotoZoomPolicy.PagingNeighbors
    let reduceMotion: Bool
    let resetToken: Int
    let onZoomedChange: (Bool) -> Void
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> GalleryZoomingScrollView {
      let scrollView = GalleryZoomingScrollView()
      scrollView.delegate = context.coordinator
      scrollView.doubleTapRecognizer.delegate = context.coordinator
      scrollView.singleTapRecognizer.delegate = context.coordinator
      context.coordinator.scrollView = scrollView
      updateCallbacks(on: scrollView)
      scrollView.configure(
        image: image,
        sourceIdentity: sourceIdentity,
        fallbackAspectSize: fallbackAspectSize,
        imageLabel: imageLabel,
        isSelected: isSelected,
        neighbors: neighbors,
        reduceMotion: reduceMotion,
        resetToken: resetToken)
      return scrollView
    }

    func updateUIView(_ scrollView: GalleryZoomingScrollView, context: Context) {
      context.coordinator.scrollView = scrollView
      updateCallbacks(on: scrollView)
      scrollView.configure(
        image: image,
        sourceIdentity: sourceIdentity,
        fallbackAspectSize: fallbackAspectSize,
        imageLabel: imageLabel,
        isSelected: isSelected,
        neighbors: neighbors,
        reduceMotion: reduceMotion,
        resetToken: resetToken)
    }

    private func updateCallbacks(on scrollView: GalleryZoomingScrollView) {
      scrollView.onZoomedChange = onZoomedChange
      scrollView.onSingleTap = onSingleTap
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate
    {
      weak var scrollView: GalleryZoomingScrollView?

      func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        guard let zoomView = scrollView as? GalleryZoomingScrollView, zoomView.isImageLoaded else {
          return nil
        }
        return zoomView.imageView
      }

      func scrollViewDidZoom(_ scrollView: UIScrollView) {
        (scrollView as? GalleryZoomingScrollView)?.handleDidZoom()
      }

      func scrollViewDidEndZooming(
        _ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat
      ) {
        (scrollView as? GalleryZoomingScrollView)?.handleDidZoom()
      }

      func scrollViewDidScroll(_ scrollView: UIScrollView) {
        (scrollView as? GalleryZoomingScrollView)?.handleDidScroll()
      }

      func scrollViewWillEndDragging(
        _ scrollView: UIScrollView, withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
      ) {
        if let pinnedX = (scrollView as? GalleryZoomingScrollView)?.handleWillEndDragging() {
          unsafe targetContentOffset.pointee.x = pinnedX
        }
      }

      func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        (scrollView as? GalleryZoomingScrollView)?.handleDidEndDragging()
      }

      func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
      ) -> Bool {
        guard let zoomView = scrollView else { return false }
        return gestureRecognizer === zoomView.singleTapRecognizer
          && otherGestureRecognizer === zoomView.doubleTapRecognizer
      }
    }
  }
#endif

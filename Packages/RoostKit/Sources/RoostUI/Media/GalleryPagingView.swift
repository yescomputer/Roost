#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  @MainActor protocol GalleryPagingHandoffTarget: AnyObject {
    var pageViewportWidth: CGFloat { get }
    func updateEdgeHandoff(deltaX: CGFloat)
    func finishEdgeHandoff(deltaX: CGFloat, velocityX: CGFloat, animated: Bool)
    func cancelEdgeHandoff(animated: Bool)
  }

  /// Horizontal paging scroll view exposed as a concrete class so a zoomed child photo scroll view
  /// can hand off continuous edge drags without relying on private UIKit hierarchy details.
  @MainActor final class GalleryPagingScrollView: UIScrollView {
    weak var handoffTarget: (any GalleryPagingHandoffTarget)?

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      if gestureRecognizer === panGestureRecognizer {
        let velocity = panGestureRecognizer.velocity(in: self)
        let translation = panGestureRecognizer.translation(in: self)
        let direction =
          (abs(velocity.x) > 1 || abs(velocity.y) > 1) ? velocity : translation
        if !GalleryPhotoZoomPolicy.shouldPagerPanBegin(direction: direction) {
          return false
        }
      }
      return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
  }

  @MainActor
  final class GalleryPagingViewController<PageContent: View>: UIViewController,
    UIScrollViewDelegate, GalleryPagingHandoffTarget
  {
    private static var pageSpacing: CGFloat { 16 }

    let pagingScrollView = GalleryPagingScrollView()
    var onSelectionChanged: ((MediaIdentity) -> Void)?

    private var collection: [Media] = []
    private var selectedID: MediaIdentity?
    private var reduceMotion = false
    private var pages: [MediaIdentity: UIHostingController<PageContent>] = [:]
    private var lastLaidOutSize: CGSize = .zero
    private var isProgrammaticScroll = false

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      view.clipsToBounds = true

      pagingScrollView.delegate = self
      pagingScrollView.handoffTarget = self
      pagingScrollView.isPagingEnabled = true
      pagingScrollView.showsHorizontalScrollIndicator = false
      pagingScrollView.showsVerticalScrollIndicator = false
      pagingScrollView.contentInsetAdjustmentBehavior = .never
      pagingScrollView.bounces = true
      pagingScrollView.alwaysBounceHorizontal = false
      pagingScrollView.alwaysBounceVertical = false
      pagingScrollView.delaysContentTouches = false
      pagingScrollView.backgroundColor = .clear
      view.addSubview(pagingScrollView)
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let bounds = view.bounds
      guard bounds.width > 0, bounds.height > 0 else { return }
      let sizeChanged = bounds.size != lastLaidOutSize
      lastLaidOutSize = bounds.size
      layoutPages(in: bounds)
      if sizeChanged, !pagingScrollView.isDragging, !pagingScrollView.isDecelerating {
        snapToSelected(animated: false)
      }
    }

    func update(
      collection: [Media],
      selectedID: MediaIdentity,
      isScrollEnabled: Bool,
      reduceMotion: Bool,
      makePage: (Media) -> PageContent
    ) {
      let collectionChanged = self.collection.map(\.id) != collection.map(\.id)
      let selectionChanged = self.selectedID != selectedID
      self.collection = collection
      self.selectedID = selectedID
      self.reduceMotion = reduceMotion
      pagingScrollView.isScrollEnabled = isScrollEnabled

      let validIDs = Set(collection.map(\.id))
      for (id, controller) in pages where !validIDs.contains(id) {
        controller.willMove(toParent: nil)
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        pages.removeValue(forKey: id)
      }

      for media in collection {
        let rootView = makePage(media)
        if let existing = pages[media.id] {
          existing.rootView = rootView
        } else {
          let controller = UIHostingController(rootView: rootView)
          controller.view.backgroundColor = .clear
          controller.view.clipsToBounds = true
          addChild(controller)
          pagingScrollView.addSubview(controller.view)
          controller.didMove(toParent: self)
          pages[media.id] = controller
        }
      }

      if view.bounds.width > 0, view.bounds.height > 0 {
        if collectionChanged || lastLaidOutSize != view.bounds.size {
          lastLaidOutSize = view.bounds.size
          layoutPages(in: view.bounds)
        }
        if selectionChanged || collectionChanged,
          !pagingScrollView.isDragging, !pagingScrollView.isDecelerating
        {
          snapToSelected(animated: false)
        }
      }
    }

    var pageViewportWidth: CGFloat {
      view.bounds.width
    }

    func updateEdgeHandoff(deltaX: CGFloat) {
      let stride = pageStride(for: view.bounds.width)
      guard stride > 0, !collection.isEmpty else { return }
      let baseX = CGFloat(selectedPhysicalSlot) * stride
      let maxOffsetX = max(0, CGFloat(collection.count - 1) * stride)
      let targetX = min(maxOffsetX, max(0, baseX + deltaX))
      isProgrammaticScroll = true
      pagingScrollView.setContentOffset(CGPoint(x: targetX, y: 0), animated: false)
      isProgrammaticScroll = false
    }

    func finishEdgeHandoff(deltaX: CGFloat, velocityX: CGFloat, animated: Bool) {
      let width = view.bounds.width
      let stride = pageStride(for: width)
      guard stride > 0, !collection.isEmpty else { return }
      let currentSlot = selectedPhysicalSlot
      var targetSlot = currentSlot
      if GalleryPhotoZoomPolicy.shouldCommitEdgeHandoff(
        dragPastEdge: deltaX, velocityX: velocityX, pageWidth: width)
      {
        let physicalStep = deltaX > 0 ? 1 : -1
        targetSlot = min(collection.count - 1, max(0, currentSlot + physicalStep))
      }
      let targetOffset = CGPoint(x: CGFloat(targetSlot) * stride, y: 0)
      let targetIndex = logicalIndex(forPhysicalSlot: targetSlot)
      let targetID = collection[targetIndex].id
      let shouldAnimate = animated && !reduceMotion

      // The page chosen is chosen at once, so the title and position change with the move
      // rather than after it; the update it brings finds the selection already in place and
      // does not snap the scroll.
      if targetID != selectedID {
        selectedID = targetID
        onSelectionChanged?(targetID)
      }

      if shouldAnimate {
        // The page carries on at the finger's speed instead of stopping and starting again.
        let remaining = targetOffset.x - pagingScrollView.contentOffset.x
        let speed = abs(remaining) > 1 ? max(0, -velocityX / remaining) : 0
        isProgrammaticScroll = true
        UIView.animate(
          ReadingStyle.motion(reduced: false, velocity: Double(speed)),
          changes: { self.pagingScrollView.contentOffset = targetOffset },
          completion: { self.isProgrammaticScroll = false })
      } else {
        isProgrammaticScroll = true
        pagingScrollView.setContentOffset(targetOffset, animated: false)
        isProgrammaticScroll = false
      }
    }

    func cancelEdgeHandoff(animated: Bool) {
      snapToSelected(animated: animated && !reduceMotion)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      settleCurrentPage()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate {
        settleCurrentPage()
      }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      if !isProgrammaticScroll {
        settleCurrentPage()
      }
    }

    private var isRTL: Bool {
      view.effectiveUserInterfaceLayoutDirection == .rightToLeft
    }

    private var selectedLogicalIndex: Int {
      guard let selectedID, let index = collection.firstIndex(where: { $0.id == selectedID }) else {
        return 0
      }
      return index
    }

    private var selectedPhysicalSlot: Int {
      physicalSlot(forLogicalIndex: selectedLogicalIndex)
    }

    private func physicalSlot(forLogicalIndex index: Int) -> Int {
      guard !collection.isEmpty else { return 0 }
      let clamped = min(collection.count - 1, max(0, index))
      return isRTL ? (collection.count - 1 - clamped) : clamped
    }

    private func logicalIndex(forPhysicalSlot slot: Int) -> Int {
      guard !collection.isEmpty else { return 0 }
      let clamped = min(collection.count - 1, max(0, slot))
      return isRTL ? (collection.count - 1 - clamped) : clamped
    }

    private func pageStride(for viewportWidth: CGFloat) -> CGFloat {
      viewportWidth + Self.pageSpacing
    }

    private func layoutPages(in bounds: CGRect) {
      let spacing = Self.pageSpacing
      let stride = pageStride(for: bounds.width)
      pagingScrollView.frame = CGRect(
        x: -spacing / 2, y: 0, width: stride, height: bounds.height)
      pagingScrollView.contentSize = CGSize(
        width: stride * CGFloat(max(1, collection.count)), height: bounds.height)

      for (index, media) in collection.enumerated() {
        guard let controller = pages[media.id] else { continue }
        let slot = physicalSlot(forLogicalIndex: index)
        let targetFrame = CGRect(
          x: CGFloat(slot) * stride + spacing / 2, y: 0,
          width: bounds.width, height: bounds.height)
        if controller.view.frame != targetFrame {
          controller.view.frame = targetFrame
        }
      }
    }

    private func snapToSelected(animated: Bool) {
      let stride = pageStride(for: view.bounds.width)
      guard stride > 0, !collection.isEmpty else { return }
      let targetOffset = CGPoint(x: CGFloat(selectedPhysicalSlot) * stride, y: 0)
      guard abs(pagingScrollView.contentOffset.x - targetOffset.x) > 0.5 else { return }
      isProgrammaticScroll = true
      pagingScrollView.setContentOffset(targetOffset, animated: animated)
      if !animated {
        isProgrammaticScroll = false
      }
    }

    private func settleCurrentPage() {
      let stride = pageStride(for: view.bounds.width)
      guard stride > 0, !collection.isEmpty else { return }
      let slot = Int((pagingScrollView.contentOffset.x / stride).rounded())
      let index = logicalIndex(forPhysicalSlot: slot)
      let settledID = collection[index].id
      guard settledID != selectedID else { return }
      selectedID = settledID
      onSelectionChanged?(settledID)
    }
  }

  @MainActor struct GalleryPagingView<PageContent: View>: UIViewControllerRepresentable {
    let collection: [Media]
    @Binding var selectedID: MediaIdentity
    let isScrollEnabled: Bool
    let reduceMotion: Bool
    let page: (Media) -> PageContent

    @Environment(\.readingDisplay.imageQuality) private var imageQuality
    @Environment(\.networkPath) private var networkPath

    func makeUIViewController(context: Context)
      -> GalleryPagingViewController<GalleryHostedPage<PageContent>>
    {
      let controller = GalleryPagingViewController<GalleryHostedPage<PageContent>>()
      controller.onSelectionChanged = { nextID in
        if selectedID != nextID {
          selectedID = nextID
        }
      }
      controller.update(
        collection: collection,
        selectedID: selectedID,
        isScrollEnabled: isScrollEnabled,
        reduceMotion: reduceMotion
      ) { media in
        GalleryHostedPage(
          imageQuality: imageQuality, networkPath: networkPath, content: page(media))
      }
      return controller
    }

    func updateUIViewController(
      _ controller: GalleryPagingViewController<GalleryHostedPage<PageContent>>,
      context: Context
    ) {
      controller.onSelectionChanged = { nextID in
        if selectedID != nextID {
          selectedID = nextID
        }
      }
      controller.update(
        collection: collection,
        selectedID: selectedID,
        isScrollEnabled: isScrollEnabled,
        reduceMotion: reduceMotion
      ) { media in
        GalleryHostedPage(
          imageQuality: imageQuality, networkPath: networkPath, content: page(media))
      }
    }
  }

  struct GalleryHostedPage<Content: View>: View {
    let imageQuality: ImageQualityPreference
    let networkPath: NetworkPathState
    let content: Content

    var body: some View {
      content
        .transformEnvironment(\.readingDisplay) { $0.imageQuality = imageQuality }
        .environment(\.networkPath, networkPath)
    }
  }
#endif

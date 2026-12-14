#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Reading Chrome, Local Search, ZStack Visibility & Dynamic Item Sizing

    func syncCollectionInteractionProperties(for input: TimelineCollectionInput) {
      let desiredDismissMode: UIScrollView.KeyboardDismissMode =
        input.dismissesKeyboardInteractively ? .interactive : .none
      if collectionView.keyboardDismissMode != desiredDismissMode {
        collectionView.keyboardDismissMode = desiredDismissMode
      }

      let desiredIdentifier: String =
        input.isLocalSearch
        ? (input.query.timeline == .bookmarks
          ? "bookmark-search-results" : "community-search-results")
        : "timeline-page"
      if collectionView.accessibilityIdentifier != desiredIdentifier {
        collectionView.accessibilityIdentifier = desiredIdentifier
      }

      let hiddenFromAccessibility = !input.environment.timelinePageVisible
      if collectionView.isHidden != hiddenFromAccessibility {
        collectionView.isHidden = hiddenFromAccessibility
      }
      if view.accessibilityElementsHidden != hiddenFromAccessibility {
        view.accessibilityElementsHidden = hiddenFromAccessibility
      }
      if collectionView.accessibilityElementsHidden != hiddenFromAccessibility {
        collectionView.accessibilityElementsHidden = hiddenFromAccessibility
      }
    }

    func resetReadingChromeFromPage() {
      chromeAdapter.reset()
      pendingChromeInsetTransition = false
    }

    func performScrollToTop(animated: Bool) {
      restoreStateMachine.cancelActive()
      chromeAdapter.reset()
      pendingChromeInsetTransition = false
      pendingAnimatedJumpTarget = nil
      pendingFractionalSelfSizeAnchor = nil
      collectionView.layoutIfNeeded()
      let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
      guard abs(collectionView.contentOffset.y - topOffset.y) > 0.5 else {
        pendingAnimatedScrollToTop = false
        return
      }
      if animated {
        pendingAnimatedScrollToTop = true
        layout.suppressesAboveTopCompensation = true
        collectionView.setContentOffset(topOffset, animated: true)
      } else {
        pendingAnimatedScrollToTop = false
        layout.suppressesAboveTopCompensation = true
        defer { layout.suppressesAboveTopCompensation = false }
        collectionView.setContentOffset(topOffset, animated: false)
        collectionView.layoutIfNeeded()
        let verifiedTop = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
        if abs(collectionView.contentOffset.y - verifiedTop.y) > 0.5 {
          collectionView.setContentOffset(verifiedTop, animated: false)
          collectionView.layoutIfNeeded()
        }
      }
    }

    func finishAnimatedScrollToTopIfNeeded() {
      guard pendingAnimatedScrollToTop else { return }
      pendingAnimatedScrollToTop = false
      layout.suppressesAboveTopCompensation = false
      guard !restoreStateMachine.isUserInteracting else { return }
      collectionView.layoutIfNeeded()
      let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
      if abs(collectionView.contentOffset.y - topOffset.y) > 0.5 {
        collectionView.setContentOffset(topOffset, animated: false)
        collectionView.layoutIfNeeded()
      }
    }

    func syncReadingChromeInput(_ input: TimelineCollectionInput) {
      if input.readingChromeResetSequence != lastHandledChromeResetSequence {
        lastHandledChromeResetSequence = input.readingChromeResetSequence
        chromeAdapter.reset()
        pendingChromeInsetTransition = false
      }
      if !input.supportsReadingChrome || !input.readingChromeEnabled || !input.isPageActive
        || input.isLocalSearch
      {
        if chromeAdapter.hidden {
          chromeAdapter.reset()
          pendingChromeInsetTransition = false
          input.onReadingChromeHiddenChanged(false)
        }
      }
    }

    func observeReadingChrome(forceLayoutChanged: Bool) {
      guard isViewLoaded, let input = currentInput, input.isPageActive, !input.isLocalSearch else {
        return
      }
      guard collectionView.bounds.height > 0 else { return }
      let rawOffsetY = Double(collectionView.contentOffset.y)
      let topInset = Double(collectionView.adjustedContentInset.top)
      let bottomInset = Double(
        max(0, collectionView.adjustedContentInset.bottom - shortThreadTrailingInset))
      let boundsHeight = Double(collectionView.bounds.height)
      let contentHeight = Double(
        layout.engine.contentHeight > 0
          ? layout.engine.contentHeight : collectionView.contentSize.height)
      let userScrolling = scrollPhase == .interacting || scrollPhase == .decelerating
      let coasting = scrollPhase == .decelerating

      let toggled = chromeAdapter.observe(
        rawOffsetY: rawOffsetY,
        topInset: topInset,
        bottomInset: bottomInset,
        boundsHeight: boundsHeight,
        contentHeight: contentHeight,
        userScrolling: userScrolling,
        coasting: coasting,
        mode: input.readingChromeMode,
        enabled: input.supportsReadingChrome && input.readingChromeEnabled,
        forceLayoutChanged: forceLayoutChanged)

      if toggled {
        pendingChromeInsetTransition = true
        input.onReadingChromeHiddenChanged(chromeAdapter.hidden)
      }
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      chromeAdapter.willEndDragging(velocityPointsPerMillisecond: Double(velocity.y))
    }

    /// Called when this controller's page becomes hidden inside a parent `ZStack` (where UIKit
    /// does not invoke `viewWillDisappear` / `viewDidDisappear`).
    func handleBecameInactive() {
      guard isViewLoaded else { return }
      pendingReappearVisualAnchor = captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      environmentGenerationAtDisappear = environmentGeneration
      layoutKeyAtDisappear = layout.heightCache.layoutKey
      endDisplayForAllVisibleCells()
      lastReportedVisibleEntries = []
      if chromeAdapter.hidden {
        chromeAdapter.reset()
        pendingChromeInsetTransition = false
        currentInput?.onReadingChromeHiddenChanged(false)
      } else {
        chromeAdapter.reset()
        pendingChromeInsetTransition = false
      }
    }

    /// Called when this controller's page becomes active again inside a parent `ZStack`.
    func handleBecameActive() {
      guard isViewLoaded else { return }
      reconfigureStaleVisibleCellsIfNeeded()
      restoreReappearAnchorIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
    }

    func updateSectionControlsPinIfNeeded(normalizedOffset: CGFloat) {
      guard let input = currentInput else { return }
      let pinned: Bool
      if !input.isLocalSearch, appliedItems.contains(.sectionControls),
        let controlsTop = layout.frame(for: .sectionControls)?.minY
      {
        pinned = normalizedOffset > controlsTop
      } else {
        pinned = false
      }
      if input.surface.sectionControlsPinned != pinned {
        input.surface.sectionControlsPinned = pinned
      }
    }

    func reconfigureEmptyStateIfViewportHeightChanged() {
      guard isViewLoaded, currentInput != nil else { return }
      let height = visibleViewportHeight()
      guard height > 1, abs(height - lastConfiguredEmptyStateHeight) > 1.0 else { return }
      var targets: [TimelineListItemID] = []
      if appliedItems.contains(.emptyState) { targets.append(.emptyState) }
      if appliedItems.contains(.deletedPostDetail) { targets.append(.deletedPostDetail) }
      guard !targets.isEmpty else { return }
      lastConfiguredEmptyStateHeight = height
      for id in targets {
        layout.invalidateItemHeight(id)
      }
      var snapshot = dataSource.snapshot()
      let valid = targets.filter { snapshot.indexOfItem($0) != nil }
      guard !valid.isEmpty else { return }
      snapshot.reconfigureItems(valid)
      dataSource.apply(snapshot, animatingDifferences: false)
      collectionView.layoutIfNeeded()
    }

    func resolveLocalSearchPositioningAction(
      transition: TimelineLocalSearchAnchorState.Transition,
      input: TimelineCollectionInput,
      newItems: [TimelineListItemID]
    ) -> PositioningAction? {
      switch transition {
      case .none:
        return nil
      case .enteredSearch, .searchQueryChanged:
        return .scrollToTop(animated: false)
      case .exitedSearch(let savedAnchor, let useFraction):
        if let savedAnchor, newItems.contains(savedAnchor.itemID) {
          return .farRestore(anchor: savedAnchor, useFraction: useFraction)
        }
        if let savedAnchor,
          let renderID = savedAnchor.itemID.renderingIdentity,
          let entry = input.model.entryIdentity(for: renderID),
          let projected = input.model.projectedAnchor(
            ViewportAnchor(entryID: entry.entryID, offset: Double(savedAnchor.intraRowOffset))),
          let fallback = resolveVisualAnchor(for: projected, input: input)
        {
          return .farRestore(anchor: fallback, useFraction: false)
        }
        return .scrollToTop(animated: false)
      }
    }

    func itemRequiresForcedReconfigure(
      _ itemID: TimelineListItemID, input: TimelineCollectionInput
    ) -> Bool {
      switch input.signatures[itemID] {
      case .ownerHeader(token: nil), .sectionControls:
        return true
      default:
        return false
      }
    }

    func estimatedHeightForItem(_ itemID: TimelineListItemID) -> CGFloat? {
      switch itemID {
      case .emptyState, .deletedPostDetail:
        return max(200, visibleViewportHeight())
      case .ownerHeader:
        return 180
      case .sectionControls:
        return 56
      case .localSearchHeader:
        return 44
      case .earlierWindowFallback:
        return 84
      case .inlineLoading, .publishedReplyNotice:
        return 56
      case .inlineRetry, .detailEmptyReplies:
        return 120
      case .appendContinuation, .laterWindow:
        return 64
      case .postInteractionVisibility:
        return 56
      case .articleBlock:
        return 110
      case .articleTail:
        return 220
      case .row, .localSearchRow:
        return nil
      }
    }
  }
#endif

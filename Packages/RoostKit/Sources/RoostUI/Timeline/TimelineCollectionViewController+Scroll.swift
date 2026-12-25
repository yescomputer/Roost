#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Top Status Safe Area, Short-Thread Trailing Space & Trait/Width Changes

    /// The bars over the list (the page's status bars and segments, the new-posts capsule) as
    /// additional safe area. Status bars fixed over the bottom edge make it hard; floating glass
    /// only takes room. A bar that comes or goes while the list rests moves the list with the
    /// same motion SwiftUI gives the bar, rather than the bar sliding in over a list that has
    /// already jumped; during a scroll, a restore or before the list shows, it applies at once.
    func applyAdditionalSafeAreaInsets(
      topStatus: CGFloat, bottomStatus: CGFloat, bottomFloating: CGFloat
    ) {
      let nextTopStatus = HomeScrollControllerMetrics.sanitizedInsetHeight(topStatus)
      let nextBottom = HomeScrollControllerMetrics.sanitizedInsetHeight(bottomStatus)
      let nextFloating = HomeScrollControllerMetrics.sanitizedInsetHeight(bottomFloating)
      let topChanged = abs(nextTopStatus - topStatusInsetHeight) > 0.5
      let bottomChanged =
        abs(nextBottom - bottomStatusInsetHeight) > 0.5
        || abs(nextFloating - bottomFloatingInsetHeight) > 0.5
      guard topChanged || bottomChanged else { return }

      topStatusInsetHeight = nextTopStatus
      bottomStatusInsetHeight = nextBottom
      bottomFloatingInsetHeight = nextFloating
      let desiredBottomEdge: UIScrollEdgeEffect.Style =
        bottomStatusInsetHeight > 0.5 ? .hard : .automatic
      let resting =
        isViewLoaded && collectionView.window != nil && lastLayoutWidth > 0
        && scrollPhase == .idle && !restoreStateMachine.isUserInteracting
        && !pendingAnimatedScrollToTop && !(unsafe UIAccessibility.isReduceMotionEnabled)
      let apply = { [self] in
        additionalSafeAreaInsets.top = nextTopStatus
        additionalSafeAreaInsets.bottom = nextBottom + nextFloating
        guard isViewLoaded else { return }
        view.layoutIfNeeded()
        observeReadingChrome(forceLayoutChanged: true)
        if bottomChanged, collectionView.bottomEdgeEffect.style !== desiredBottomEdge {
          collectionView.bottomEdgeEffect.style = desiredBottomEdge
        }
        if topChanged {
          preserveVisibleTopAcrossTopInsetChangeIfNeeded(statusBarInsetChanged: true)
          syncStickyPositionForTopInsetChangeIfNeeded()
        }
      }
      if resting {
        UIView.animate(ReadingStyle.motion, changes: apply)
      } else {
        apply()
      }
      guard isViewLoaded else { return }
      reconfigureEmptyStateIfViewportHeightChanged()
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
    }

    /// Keeps the current visual reading line (`contentOffset.y + adjustedContentInset.top`) steady
    /// when a status bar appears/disappears, at top of list, or on non-chrome pages, while letting
    /// reading-chrome hide/show move the reading row into the freed bar space per plan §6.
    func preserveVisibleTopAcrossTopInsetChangeIfNeeded(statusBarInsetChanged: Bool = false) {
      guard isViewLoaded, collectionView.superview === view, lastLayoutWidth > 0,
        collectionView.bounds.height > 0
      else { return }
      let currentTopInset = collectionView.adjustedContentInset.top
      guard let previousTopInset = lastAdjustedTopInset else {
        lastAdjustedTopInset = currentTopInset
        return
      }
      guard abs(currentTopInset - previousTopInset) > 0.5 else { return }
      lastAdjustedTopInset = currentTopInset
      if pendingAnimatedScrollToTop, !restoreStateMachine.isUserInteracting {
        let targetY = -currentTopInset
        if abs(collectionView.contentOffset.y - targetY) <= 1.0 {
          finishAnimatedScrollToTopIfNeeded()
        } else {
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: true)
        }
        reportViewportMetrics()
        return
      }
      let supportsChrome = currentInput?.supportsReadingChrome == true
      let atTop = lastReportedNormalizedOffset <= 2.0
      guard
        TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
          supportsReadingChrome: supportsChrome,
          isUserInteracting: restoreStateMachine.isUserInteracting,
          atTop: atTop,
          statusBarInsetChanged: statusBarInsetChanged
            || (preservesRestoredVisibleTop && !pendingChromeInsetTransition),
          readingChromeTransitioning: pendingChromeInsetTransition)
      else {
        reportViewportMetrics()
        return
      }
      let targetVisibleTop = atTop ? 0 : lastReportedNormalizedOffset
      let targetY = clampedContentOffsetY(forVisibleTop: targetVisibleTop)
      if abs(collectionView.contentOffset.y - targetY) > 0.5 {
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
      }
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
    }

    /// Maintains bottom content inset on short detail threads so the focal post (plus any
    /// intra-row offset) stays reachable at the top of the viewport, excluding existing trailing
    /// inset so repeated updates never oscillate or grow.
    @discardableResult
    func updateShortThreadTrailingInsetIfNeeded(
      explicitFocalIntraRowOffset: CGFloat? = nil
    ) -> CGFloat {
      guard let input = currentInput, input.isDetailPage,
        collectionView.bounds.height > 0
      else {
        if shortThreadTrailingInset > 0 {
          collectionView.contentInset.bottom = max(
            0, collectionView.contentInset.bottom - shortThreadTrailingInset)
          shortThreadTrailingInset = 0
        }
        return 0
      }

      guard let focalID = focalItemID(), let focalFrame = layout.frame(for: focalID) else {
        if shortThreadTrailingInset > 0 {
          collectionView.contentInset.bottom = max(
            0, collectionView.contentInset.bottom - shortThreadTrailingInset)
          shortThreadTrailingInset = 0
        }
        return 0
      }

      let baseBottomInset = max(
        0, collectionView.adjustedContentInset.bottom - shortThreadTrailingInset)
      let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let intra: CGFloat
      if let explicitFocalIntraRowOffset {
        intra = max(0, explicitFocalIntraRowOffset)
      } else if focalFrame.minY > 0.5 {
        let rawIntra = visibleTop - focalFrame.minY
        intra = rawIntra > 1.0 ? min(focalFrame.height, rawIntra) : 0
      } else {
        intra = 0
      }

      let needed = TimelineAnchorCalculator.shortThreadTrailingInset(
        focalMinY: focalFrame.minY,
        focalIntraRowOffset: intra,
        contentHeight: layout.engine.contentHeight,
        boundsHeight: collectionView.bounds.height,
        adjustedTopInset: collectionView.adjustedContentInset.top,
        baseBottomInset: baseBottomInset)

      if abs(needed - shortThreadTrailingInset) > 0.5 {
        let baseManualBottom = max(
          0, collectionView.contentInset.bottom - shortThreadTrailingInset)
        shortThreadTrailingInset = needed
        collectionView.contentInset.bottom = baseManualBottom + needed
      }
      return shortThreadTrailingInset
    }

    func handleContainerWidthOrTraitChange() {
      guard let input = currentInput, isViewLoaded, collectionView.bounds.width > 0 else { return }
      let nextKey = makeLayoutCacheKey(for: input)
      let preAnchor: TimelineVisualAnchor? = {
        if let stable = lastStableVisualAnchor, appliedItems.contains(stable.itemID) {
          return stable
        }
        return captureCurrentVisualAnchor()
      }()
      let invalidated = layout.updateLayoutCacheKey(nextKey)
      guard invalidated else { return }

      environmentGeneration &+= 1
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      applyVisibleTraitChangeSnapshot()
      layout.invalidateLayout()

      if !restoreStateMachine.isUserInteracting,
        let anchor = preAnchor, appliedItems.contains(anchor.itemID)
      {
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: true)
      } else {
        collectionView.layoutIfNeeded()
      }
      remeasureVisibleFullWidthCellsIfNeeded(preservingAnchor: preAnchor)
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      imagePrefetcher.cancelAll()
      inlinePlaybackCoordinator.requestDeferredEvaluation()
      recordStableVisualAnchorIfReady()
    }

    /// Re-verifies visible cell self-sizing once a UIKit rotation/size transition completes.
    /// During `viewWillTransition`, mid-animation bounds/trait layout can cache a stale height for
    /// a hosted SwiftUI cell (e.g. truncated text after rotating landscape -> portrait) until a
    /// later reconfigure pass runs.
    func reconcileVisibleCellsAfterSizeTransition() {
      guard let input = currentInput, isViewLoaded, collectionView.superview === view,
        collectionView.bounds.width > 0
      else { return }
      let nextKey = makeLayoutCacheKey(for: input)
      if layout.heightCache.layoutKey.map({ nextKey.invalidatesHeights(relativeTo: $0) }) ?? true {
        handleContainerWidthOrTraitChange()
        return
      }
      var snapshot = dataSource.snapshot()
      let existingVisible = collectionView.indexPathsForVisibleItems
        .compactMap { dataSource.itemIdentifier(for: $0) }
        .filter { snapshot.indexOfItem($0) != nil }
      guard !existingVisible.isEmpty else { return }

      let preAnchor: TimelineVisualAnchor? = {
        if let stable = lastStableVisualAnchor, appliedItems.contains(stable.itemID) {
          return stable
        }
        return captureCurrentVisualAnchor()
      }()

      environmentGeneration &+= 1
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      for itemID in existingVisible {
        layout.invalidateItemHeight(itemID)
      }
      snapshot.reconfigureItems(existingVisible)
      dataSource.apply(snapshot, animatingDifferences: false)
      for cell in collectionView.visibleCells {
        (cell as? TimelineHostedCollectionCell)?.invalidateIntrinsicContentSize()
      }
      layout.invalidateLayout()

      if !restoreStateMachine.isUserInteracting,
        let anchor = preAnchor, appliedItems.contains(anchor.itemID)
      {
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: true)
      } else {
        collectionView.layoutIfNeeded()
      }
      remeasureVisibleFullWidthCellsIfNeeded(preservingAnchor: preAnchor)
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      recordStableVisualAnchorIfReady()
    }

    /// Custom `UICollectionViewLayout` does not always re-invoke `preferredLayoutAttributesFitting`
    /// on already-visible cells after a bounds/trait invalidation when their fallback height is
    /// already close or layout runs inside a rotation transition. Explicitly fit any visible
    /// full-width cell still unmeasured for the current layout key.
    private func remeasureVisibleFullWidthCellsIfNeeded(
      preservingAnchor preAnchor: TimelineVisualAnchor?
    ) {
      let width = collectionView.bounds.width
      guard width > 0 else { return }
      var heightChanged = false
      for indexPath in collectionView.indexPathsForVisibleItems {
        guard indexPath.section == 0,
          layout.engine.mode(at: indexPath.item) != .gridTile,
          let itemID = dataSource.itemIdentifier(for: indexPath),
          !layout.heightCache.isMeasured(itemID),
          let cell = collectionView.cellForItem(at: indexPath),
          cell is TimelineHostedCollectionCell || cell is TimelineNativePostCell,
          let currentAttrs = layout.layoutAttributesForItem(at: indexPath)
        else { continue }
        cell.contentView.layoutIfNeeded()
        let fitted = cell.preferredLayoutAttributesFitting(currentAttrs)
        if layout.recordDirectlyMeasuredHeight(fitted.size.height, for: itemID, at: indexPath) {
          heightChanged = true
        }
      }
      guard heightChanged else { return }
      layout.invalidateLayout()
      if !restoreStateMachine.isUserInteracting,
        let anchor = preAnchor, appliedItems.contains(anchor.itemID)
      {
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: true)
      } else {
        collectionView.layoutIfNeeded()
      }
    }

    func handleItemDidSelfSize(_ itemID: TimelineListItemID, oldFrame: CGRect, newFrame: CGRect) {
      if !layout.suppressesAboveTopCompensation, !restoreStateMachine.isUserInteracting,
        let pending = pendingFractionalSelfSizeAnchor, pending.itemID == itemID
      {
        pendingFractionalSelfSizeAnchor = nil
        let targetVisibleTop = newFrame.minY + reflowOffset(pending, height: newFrame.height)
        let targetY = clampedContentOffsetY(forVisibleTop: targetVisibleTop)
        if abs(collectionView.contentOffset.y - targetY) > 0.5 {
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
        }
        recordStableVisualAnchorIfReady()
      } else if !layout.suppressesAboveTopCompensation, case .row(.focal) = itemID,
        let stable = lastStableVisualAnchor, stable.itemID == itemID,
        abs(
          oldFrame.minY + stable.intraRowOffset - collectionView.contentOffset.y
            - collectionView.adjustedContentInset.top) <= 1
      {
        preserveLineAfterChange(stable.readingLine, in: itemID)
      }
      if !layout.suppressesAboveTopCompensation {
        updateShortThreadTrailingInsetIfNeeded()
        if itemID == currentInput?.entityHeaderItemID || itemID == currentInput?.stickyAfterItemID {
          reportViewportMetrics()
        }
      }
    }

    func recordStableVisualAnchorIfReady() {
      guard isViewLoaded, lastLayoutWidth > 0, lastLayoutHeight > 0,
        abs(collectionView.bounds.width - lastLayoutWidth) <= 0.5,
        abs(collectionView.bounds.height - lastLayoutHeight) <= 0.5
      else { return }
      lastStableVisualAnchor = captureCurrentVisualAnchor()
    }

    // MARK: - Article Outline Navigation & Disappear/Reappear Persistence

    /// Saves the current split-Article paragraph anchor to `ArticleReadingPositionStore` (or clears
    /// it when resting above/below the paragraphs) so returning from an embedded post restores the
    /// exact paragraph even if the detail page is recreated.
    func persistCurrentArticleAnchor() {
      guard let input = currentInput, input.isDetailPage, let store = input.articlePositions else {
        return
      }
      let visual = captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      if let paragraph = TimelineViewportAnchorMapper.articleParagraphAnchor(
        from: visual, owner: input.account)
      {
        store.save(paragraph, for: input.account, query: input.query)
      } else {
        store.clear(for: input.account, query: input.query)
      }
    }

    func captureDisappearState() {
      guard isViewLoaded else { return }
      let visual = captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      pendingReappearVisualAnchor = visual
      environmentGenerationAtDisappear = environmentGeneration
      layoutKeyAtDisappear = layout.heightCache.layoutKey
      persistCurrentArticleAnchor()
    }

    func restoreReappearAnchorIfNeeded() {
      guard isViewLoaded, collectionView.bounds.width > 0, collectionView.bounds.height > 0,
        let saved = pendingReappearVisualAnchor
      else { return }
      pendingReappearVisualAnchor = nil
      guard !restoreStateMachine.isUserInteracting, appliedItems.contains(saved.itemID) else {
        return
      }
      let layoutChangedWhileAway =
        layoutKeyAtDisappear != layout.heightCache.layoutKey
        || environmentGenerationAtDisappear != environmentGeneration
      if layoutChangedWhileAway {
        performSynchronousAnchorPreservation(anchor: saved, useFraction: true)
      } else if let frame = layout.frame(for: saved.itemID) {
        let expectedY = clampedContentOffsetY(forVisibleTop: frame.minY + saved.intraRowOffset)
        if abs(collectionView.contentOffset.y - expectedY) > 1.0 {
          performSynchronousAnchorPreservation(anchor: saved, useFraction: false)
        }
      }
      recordStableVisualAnchorIfReady()
    }

    func scrollToArticleAnchor(_ anchor: ArticleScrollAnchor, animated: Bool) {
      guard let input = currentInput, input.isDetailPage else { return }
      restoreStateMachine.cancelActive()
      pendingFractionalSelfSizeAnchor = nil
      pendingAnimatedJumpTarget = nil
      collectionView.layoutIfNeeded()

      let focalRow = TimelineRowRenderingIdentity.focal(input.query, input.account)
      let targetID = TimelineArticleSplitPlan.itemID(for: anchor.target, rowIdentity: focalRow)
      guard let indexPath = dataSource.indexPath(for: targetID) else { return }

      if animated {
        pendingAnimatedJumpTarget = targetID
        collectionView.scrollToItem(at: indexPath, at: .top, animated: true)
      } else {
        performSynchronousFarRestore(
          anchor: TimelineVisualAnchor(itemID: targetID, intraRowOffset: 0),
          useFraction: false,
          overrideUser: true)
        reportViewportMetrics()
        updateVisibleCellsAndEntries()
        recordStableVisualAnchorIfReady()
      }
    }

    // MARK: - UICollectionViewDelegate (Visibility & Offscreen Teardown)

    func collectionView(
      _ collectionView: UICollectionView,
      willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      handleWillDisplayCell(cell, at: indexPath)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      didEndDisplaying cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      handleDidEndDisplayingCell(cell)
      updateVisibleEntriesListOnly()
    }

    func endDisplayForAllVisibleCells() {
      guard isViewLoaded else { return }
      for cell in collectionView.visibleCells {
        endDisplayForCell(cell)
      }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      pullArmed = false
      refreshedDuringDrag = scrollView.refreshControl?.isRefreshing == true
      hasUserInteracted = true
      pendingChromeInsetTransition = false
      preservesRestoredVisibleTop = false
      pendingAnimatedJumpTarget = nil
      if pendingAnimatedScrollToTop {
        pendingAnimatedScrollToTop = false
        layout.suppressesAboveTopCompensation = false
      }
      pendingReappearVisualAnchor = nil
      pendingFractionalSelfSizeAnchor = nil
      restoreStateMachine.userDidBeginInteracting()
      chromeAdapter.willBeginDragging()
      transitionScrollPhase(to: .interacting)
      inlinePlaybackCoordinator.scrollPhaseChanged(to: .interacting)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      if scrollView.isDragging { updatePullReadiness() }
      if pendingAnimatedScrollToTop, !restoreStateMachine.isUserInteracting,
        abs(collectionView.contentOffset.y - (-collectionView.adjustedContentInset.top)) <= 0.5
      {
        finishAnimatedScrollToTopIfNeeded()
      }
      observeReadingChrome(forceLayoutChanged: false)
      preserveVisibleTopAcrossTopInsetChangeIfNeeded(statusBarInsetChanged: false)
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      inlinePlaybackCoordinator.didScroll(offsetY: collectionView.contentOffset.y)
      if !layout.suppressesAboveTopCompensation {
        recordStableVisualAnchorIfReady()
      }
      checkNearBottomPagination()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      finishPullToRefresh()
      chromeAdapter.didEndDragging(willDecelerate: decelerate)
      if decelerate {
        transitionScrollPhase(to: .decelerating)
        inlinePlaybackCoordinator.scrollPhaseChanged(to: .decelerating)
      } else {
        restoreStateMachine.userDidEndInteracting()
        transitionScrollPhase(to: .idle)
        inlinePlaybackCoordinator.scrollPhaseChanged(to: .idle)
        recordStableVisualAnchorIfReady()
        settleViewportAndSave()
      }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      chromeAdapter.didEndDecelerating()
      restoreStateMachine.userDidEndInteracting()
      transitionScrollPhase(to: .idle)
      inlinePlaybackCoordinator.scrollPhaseChanged(to: .idle)
      recordStableVisualAnchorIfReady()
      settleViewportAndSave()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      finishAnimatedScrollToTopIfNeeded()
      if let target = pendingAnimatedJumpTarget {
        pendingAnimatedJumpTarget = nil
        if !restoreStateMachine.isUserInteracting, let frame = layout.frame(for: target) {
          let targetY = clampedContentOffsetY(forVisibleTop: frame.minY)
          if abs(collectionView.contentOffset.y - targetY) > 1.0 {
            performSynchronousFarRestore(
              anchor: TimelineVisualAnchor(itemID: target, intraRowOffset: 0),
              useFraction: false,
              overrideUser: true)
          }
        }
      }
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      inlinePlaybackCoordinator.didSettleScroll()
      recordStableVisualAnchorIfReady()
      settleViewportAndSave()
    }

    // MARK: - Visibility, Metrics & Pagination Reporting

    private func transitionScrollPhase(to next: ScrollPhase) {
      let previous = scrollPhase
      scrollPhase = next
      guard let input = currentInput, input.isPageActive, !input.isLocalSearch else { return }
      let nearBottom = isNearBottom()
      if paginationTrigger.phaseChanged(from: previous, to: next, nearBottom: nearBottom),
        input.model.loadOlderIfAvailable()
      {
        paginationTrigger.didRequest()
      }
    }

    private func checkNearBottomPagination() {
      guard let input = currentInput, input.isPageActive, !input.isLocalSearch else { return }
      if paginationTrigger.shouldLoadOlder(nearBottom: isNearBottom(), phase: scrollPhase),
        input.model.loadOlderIfAvailable()
      {
        paginationTrigger.didRequest()
      }
    }

    private func isNearBottom() -> Bool {
      let visibleMaxY =
        collectionView.contentOffset.y + collectionView.bounds.height
        - collectionView.adjustedContentInset.bottom
      return TimelineVisibilityCalculator.isNearBottom(
        visibleMaxY: visibleMaxY, contentHeight: layout.engine.contentHeight)
    }

    func visibleContentRect() -> CGRect {
      let stickyOverlay = layout.stickyPinnedOverlayHeight()
      let top =
        collectionView.contentOffset.y + collectionView.adjustedContentInset.top + stickyOverlay
      let height = max(
        0,
        collectionView.bounds.height - collectionView.adjustedContentInset.top - stickyOverlay
          - collectionView.adjustedContentInset.bottom)
      return CGRect(x: 0, y: top, width: collectionView.bounds.width, height: height)
    }

    func visibleFraction(for itemFrame: CGRect) -> Double {
      TimelineVisibilityCalculator.visibleFraction(
        itemFrame: itemFrame, visibleRect: visibleContentRect())
    }

    func updateVisibleCellsAndEntries() {
      guard isViewLoaded else { return }
      guard let input = currentInput, input.isPageVisible else {
        translationPrefetcher.cancel()
        endDisplayForAllVisibleCells()
        return
      }
      let visibleRect = visibleContentRect()
      var visibleEntries: [EntryIdentity] = []
      var seenEntries: Set<EntryIdentity> = []
      let sortedIndexPaths = collectionView.indexPathsForVisibleItems.sorted()
      var lastVisible: Int?

      for indexPath in sortedIndexPaths {
        guard let itemID = dataSource.itemIdentifier(for: indexPath) else { continue }
        let cell = collectionView.cellForItem(at: indexPath)
        let frame = cell?.frame ?? layout.frame(for: itemID) ?? .zero
        let fraction = TimelineVisibilityCalculator.visibleFraction(
          itemFrame: frame, visibleRect: visibleRect)
        if fraction > 0 { lastVisible = indexPath.item }
        updateCellVisibility(cell, fraction: fraction)

        if TimelineVisibilityCalculator.isVisibleForList(fraction: fraction),
          let renderID = itemID.renderingIdentity,
          let entry = input.model.entryIdentity(for: renderID),
          seenEntries.insert(entry).inserted
        {
          visibleEntries.append(entry)
        }
      }

      scheduleTranslationPrefetch(after: lastVisible)
      reportVisibleEntries(visibleEntries, input: input)
    }

    private func reportVisibleEntries(_ entries: [EntryIdentity], input: TimelineCollectionInput) {
      guard !positioningSnapshot, pendingInitialRestore == nil,
        restoreStateMachine.activeRestore == nil, entries != lastReportedVisibleEntries
      else { return }
      lastReportedVisibleEntries = entries
      input.onVisibleEntriesChanged(entries)
    }

    private func updateVisibleEntriesListOnly() {
      guard let input = currentInput, input.isPageActive, isViewLoaded else { return }
      let visibleRect = visibleContentRect()
      var visibleEntries: [EntryIdentity] = []
      var seenEntries: Set<EntryIdentity> = []
      for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
        guard let itemID = dataSource.itemIdentifier(for: indexPath),
          let renderID = itemID.renderingIdentity,
          let entry = input.model.entryIdentity(for: renderID)
        else { continue }
        let frame =
          collectionView.cellForItem(at: indexPath)?.frame
          ?? layout.frame(for: itemID)
          ?? .zero
        let fraction = TimelineVisibilityCalculator.visibleFraction(
          itemFrame: frame, visibleRect: visibleRect)
        if TimelineVisibilityCalculator.isVisibleForList(fraction: fraction),
          seenEntries.insert(entry).inserted
        {
          visibleEntries.append(entry)
        }
      }
      reportVisibleEntries(visibleEntries, input: input)
    }

    func reportViewportMetrics() {
      guard isViewLoaded, collectionView.superview === view, let input = currentInput else {
        return
      }
      let normalizedOffset =
        collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      if lastLayoutWidth > 0 {
        lastAdjustedTopInset = collectionView.adjustedContentInset.top
        lastReportedNormalizedOffset = normalizedOffset
      }
      let atTop = normalizedOffset <= 2
      if atTop != lastReportedAtTop {
        lastReportedAtTop = atTop
        input.onAtTopChanged(atTop)
      }
      syncStickyPositionForTopInsetChangeIfNeeded()
      updateEntityHeaderVisibilityIfNeeded(normalizedOffset: normalizedOffset)
    }

    private func settleViewportAndSave() {
      guard let input = currentInput, !input.isLocalSearch, pendingInitialRestore == nil else {
        return
      }
      if hasRestoredInitialAnchor || input.pageState?.viewport == nil
        || ![TimelineCacheState.fresh, .stale].contains(input.cacheState)
      {
        input.onScrollSettled()
      }
    }

    // MARK: - Helpers & Viewport Anchor Mapping

    func resetStateForNewPage() {
      dismissPresentedGallery(animated: false)
      pendingGalleryAfterTransition = false
      lastResolvedDismissZoom = nil
      inlinePlaybackCoordinator.stopAll()
      imagePrefetcher.cancelAll()
      translationPrefetcher.cancel()
      galleryZoomRegistry.removeAll()
      actionButtonPool.drain()
      endDisplayForAllVisibleCells()
      layout.resetCache()
      restoreStateMachine.resetForNewPage()
      paginationTrigger = TimelinePaginationTrigger()
      scrollPhase = .idle
      if shortThreadTrailingInset > 0 {
        collectionView.contentInset.bottom = max(
          0, collectionView.contentInset.bottom - shortThreadTrailingInset)
        shortThreadTrailingInset = 0
      }
      hasRestoredInitialAnchor = false
      hasRestoredSavedArticleAnchor = false
      hasUserInteracted = false
      lastHandledEffectRevision = 0
      pendingInitialRestore = nil
      lastStableVisualAnchor = nil
      pendingReappearVisualAnchor = nil
      environmentGenerationAtDisappear = 0
      layoutKeyAtDisappear = nil
      pendingAnimatedJumpTarget = nil
      pendingFractionalSelfSizeAnchor = nil
      appliedItems = []
      appliedSignatures = [:]
      appliedContents = [:]
      appliedCellKinds = [:]
      appliedSnapshotVersion = 0
      lastReportedVisibleEntries = []
      lastReportedContentHeight = 0
      lastAdjustedTopInset = nil
      lastReportedNormalizedOffset = 0
      chromeAdapter.reset()
      pendingChromeInsetTransition = false
      preservesRestoredVisibleTop = false
      localSearchAnchorState.reset()
      sortAnchorState.reset()
      appliedSectionControlsToken = nil
      appliedHasStickySectionControls = false
      lastConfiguredEmptyStateHeight = 0
      pendingAnimatedScrollToTop = false
      detachedNormalizedOffset = nil
      detachedVisualAnchor = nil
      pendingReattachNormalizedOffset = nil
      layout.suppressesAboveTopCompensation = false
    }

    func resolveVisualAnchor(
      for anchor: ViewportAnchor, input: TimelineCollectionInput
    ) -> TimelineVisualAnchor? {
      let projected = input.model.projectedAnchor(anchor) ?? anchor
      let entry = EntryIdentity(query: input.query, entryID: projected.entryID)
      let renderID = input.model.renderingIdentity(for: entry)
      let items = !appliedItems.isEmpty ? appliedItems : input.items
      let frames = layout.engine.count == items.count ? layout.engine.frames : []
      return TimelineViewportAnchorMapper.visualTarget(
        for: projected, rowIdentity: renderID, items: items, frames: frames)
    }

    func focalEquivalentOffset(for anchor: TimelineVisualAnchor) -> CGFloat? {
      guard let input = currentInput, input.isDetailPage else { return nil }
      let focalRow = TimelineRowRenderingIdentity.focal(input.query, input.account)
      guard anchor.itemID.renderingIdentity == focalRow else { return nil }
      guard let headerFrame = layout.frame(for: .row(focalRow)) else {
        return anchor.intraRowOffset
      }
      guard let itemFrame = layout.frame(for: anchor.itemID) else { return anchor.intraRowOffset }
      return max(0, (itemFrame.minY - headerFrame.minY) + anchor.intraRowOffset)
    }

    func focalItemID() -> TimelineListItemID? {
      guard let input = currentInput, input.isDetailPage else { return nil }
      let candidate = TimelineListItemID.row(.focal(input.query, input.account))
      return appliedItems.contains(candidate) ? candidate : nil
    }

    func makeLayoutCacheKey(for input: TimelineCollectionInput) -> TimelineLayoutCacheKey {
      let dynamicType = DynamicTypeSize(traitCollection.preferredContentSizeCategory) ?? .large
      return TimelineLayoutCacheKey(
        width: max(1, collectionView.bounds.width),
        bodySize: input.environment.readingDisplay.typography.bodySize,
        detailSize: input.environment.readingDisplay.typography.detailSize,
        lineHeight: input.environment.readingDisplay.lineHeight,
        density: input.environment.readingDisplay.density,
        mediaSize: input.environment.readingDisplay.mediaSize,
        dynamicType: dynamicType,
        verticalSizeClassCompact: traitCollection.verticalSizeClass == .compact)
    }

    func visibleViewportHeight() -> CGFloat {
      let baseBottom = max(0, collectionView.adjustedContentInset.bottom - shortThreadTrailingInset)
      return max(
        0, collectionView.bounds.height - collectionView.adjustedContentInset.top - baseBottom)
    }

    /// The height a page-filling state (empty, deleted post) centres in: the viewport under the
    /// section controls when they lead the list, so the state sits in the middle of what is left
    /// and the list does not scroll by the controls' height.
    func fillingViewportHeight() -> CGFloat {
      let leadingControls =
        layout.hasStickySectionControls && layout.stickyAfterItemID == nil
        ? layout.plannedStickyHeight : 0
      return max(0, visibleViewportHeight() - leadingControls)
    }

    func clampedContentOffsetY(forVisibleTop visibleTop: CGFloat) -> CGFloat {
      let contentHeight =
        layout.engine.contentHeight > 0
        ? layout.engine.contentHeight
        : collectionView.contentSize.height
      return TimelineAnchorCalculator.targetContentOffsetY(
        itemMinY: visibleTop,
        intraRowOffset: 0,
        adjustedTopInset: collectionView.adjustedContentInset.top,
        adjustedBottomInset: collectionView.adjustedContentInset.bottom,
        contentHeight: contentHeight,
        boundsHeight: collectionView.bounds.height)
    }

    func captureCurrentVisualAnchor() -> TimelineVisualAnchor? {
      guard !appliedItems.isEmpty, layout.engine.count == appliedItems.count else { return nil }
      guard collectionView.superview === view else {
        return detachedVisualAnchor ?? lastStableVisualAnchor
      }
      let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let viewportHeight = visibleViewportHeight()
      var anchor = TimelineAnchorCalculator.captureAnchor(
        items: appliedItems,
        frames: layout.engine.frames,
        visibleTop: visibleTop,
        viewportHeight: viewportHeight > 0 ? viewportHeight : nil,
        preferRowsOnly: true)
      if let current = anchor, current.intraRowOffset > 0, scrollPhase == .idle {
        anchor?.readingLine = visiblePostCell(current.itemID)?.readingLine(
          at: current.intraRowOffset)
      }
      return anchor
    }

    func currentViewportAnchor(for renderingID: UUID) -> ViewportAnchor? {
      guard let input = currentInput, input.renderingID == renderingID,
        !input.isLocalSearch, pendingInitialRestore == nil
      else { return nil }
      guard let visual = captureCurrentVisualAnchor() else { return nil }
      return TimelineViewportAnchorMapper.modelAnchor(
        from: visual,
        items: appliedItems,
        frames: layout.engine.frames,
        entryIDForRow: { input.model.entryIdentity(for: $0)?.entryID })
    }
  }
#endif

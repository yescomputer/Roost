#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Top Status Safe Area, Short-Thread Trailing Space & Trait/Width Changes

    func applyTopStatusInsetHeight(_ next: CGFloat) {
      let clamped = next.isFinite && next > 0.5 ? next : 0
      guard abs(clamped - topStatusInsetHeight) > 0.5 else { return }
      topStatusInsetHeight = clamped
      additionalSafeAreaInsets.top = clamped
      view.layoutIfNeeded()
      preserveVisibleTopAcrossTopInsetChangeIfNeeded()
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
    }

    /// Keeps the current visual reading line (`contentOffset.y + adjustedContentInset.top`) steady
    /// whenever UIKit changes the top safe area inset (for example during portrait <-> landscape
    /// rotation or when a top status bar appears/disappears).
    func preserveVisibleTopAcrossTopInsetChangeIfNeeded() {
      guard isViewLoaded, lastLayoutWidth > 0, collectionView.bounds.height > 0 else { return }
      let currentTopInset = collectionView.adjustedContentInset.top
      guard let previousTopInset = lastAdjustedTopInset else {
        lastAdjustedTopInset = currentTopInset
        return
      }
      guard abs(currentTopInset - previousTopInset) > 0.5 else { return }
      lastAdjustedTopInset = currentTopInset
      guard !restoreStateMachine.isUserInteracting else { return }
      let targetVisibleTop = lastReportedNormalizedOffset <= 2.0 ? 0 : lastReportedNormalizedOffset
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
      } else {
        let rawIntra = visibleTop - focalFrame.minY
        intra = rawIntra > 1.0 ? min(focalFrame.height, rawIntra) : 0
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
      let preAnchor = captureCurrentVisualAnchor()
      let invalidated = layout.updateLayoutCacheKey(nextKey)
      guard invalidated else { return }

      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      var snapshot = dataSource.snapshot()
      let visibleIDs = collectionView.indexPathsForVisibleItems.compactMap {
        dataSource.itemIdentifier(for: $0)
      }
      let existingVisible = visibleIDs.filter { snapshot.indexOfItem($0) != nil }
      if !existingVisible.isEmpty {
        snapshot.reconfigureItems(existingVisible)
        dataSource.apply(snapshot, animatingDifferences: false)
      } else {
        layout.invalidateLayout()
      }

      if !input.hasPendingArticleRestore(), !restoreStateMachine.isUserInteracting,
        let anchor = preAnchor, appliedItems.contains(anchor.itemID)
      {
        performSynchronousAnchorPreservation(
          targetID: anchor.itemID, intraRowOffset: anchor.intraRowOffset)
      } else {
        collectionView.layoutIfNeeded()
      }
      updateShortThreadTrailingInsetIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      syncFocalArticleOriginIfNeeded()
    }

    func handleItemDidSelfSize(_ itemID: TimelineListItemID) {
      if isFocalItem(itemID) {
        syncFocalArticleOriginIfNeeded()
      }
      if !layout.suppressesAboveTopCompensation {
        updateShortThreadTrailingInsetIfNeeded()
      }
    }

    // MARK: - Refresh Control

    func syncRefreshControl(enabled: Bool) {
      guard isViewLoaded else { return }
      if enabled {
        if collectionView.refreshControl == nil {
          let control = UIRefreshControl()
          control.addTarget(self, action: #selector(handleRefreshControl), for: .valueChanged)
          collectionView.refreshControl = control
        }
      } else {
        collectionView.refreshControl = nil
      }
    }

    @objc private func handleRefreshControl(_ sender: UIRefreshControl) {
      guard let action = currentInput?.refreshAction else {
        sender.endRefreshing()
        return
      }
      refreshTask?.cancel()
      refreshTask = Task { @MainActor [weak self, weak sender] in
        await action()
        sender?.endRefreshing()
        self?.refreshTask = nil
      }
    }

    // MARK: - Article Coordinates & Navigation Bridge

    /// Receives a block frame in cell-local coordinates from `ArticleReadingView` and translates it
    /// into collection-view content coordinates before forwarding to `ArticleReadingPositionTracker`.
    func receiveArticleBlockFrameInCell(
      scope: ArticleScrollScope, articleID: String, blockID: String, frameInCell: CGRect
    ) {
      guard frameInCell.height > 0, frameInCell.minY.isFinite else { return }
      let key = ArticleBlockKey(scope: scope, articleID: articleID, blockID: blockID)
      articleBlockFramesInCell[key] = frameInCell
      let originY = focalCellOriginY()
      lastReportedFocalOriginY = originY
      let contentFrame = frameInCell.offsetBy(dx: 0, dy: originY)
      currentInput?.onArticleBlockFrameInContent(scope, articleID, blockID, contentFrame)
    }

    func receiveArticleBeginningOffsetInCell(
      scope: ArticleScrollScope, articleID: String, yInCell: CGFloat
    ) {
      guard yInCell.isFinite, yInCell >= 0 else { return }
      articleBeginningInCell = (scope, articleID, yInCell)
    }

    /// Re-emits cached cell-local Article block frames whenever the focal cell's `minY` shifts
    /// (for instance when ancestors are inserted above an Article focal post).
    func syncFocalArticleOriginIfNeeded() {
      guard !articleBlockFramesInCell.isEmpty else { return }
      let originY = focalCellOriginY()
      if let previous = lastReportedFocalOriginY, abs(previous - originY) <= 0.5 { return }
      lastReportedFocalOriginY = originY
      for (key, localFrame) in articleBlockFramesInCell {
        let contentFrame = localFrame.offsetBy(dx: 0, dy: originY)
        currentInput?.onArticleBlockFrameInContent(
          key.scope, key.articleID, key.blockID, contentFrame)
      }
    }

    func focalCellOriginY() -> CGFloat {
      guard let focalID = focalItemID(), let frame = layout.frame(for: focalID) else { return 0 }
      return frame.minY
    }

    func scrollToArticleAnchor(_ anchor: ArticleScrollAnchor, animated: Bool) {
      restoreStateMachine.cancelActive()
      collectionView.layoutIfNeeded()
      let originY = focalCellOriginY()
      switch anchor.target {
      case .beginning(let articleID):
        let y: CGFloat
        if let beginning = articleBeginningInCell, beginning.articleID == articleID {
          y = originY + beginning.y
        } else {
          y = originY
        }
        let targetY = clampedContentOffsetY(forVisibleTop: y)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .block(let articleID, let blockID):
        let key = ArticleBlockKey(scope: anchor.scope, articleID: articleID, blockID: blockID)
        guard let localFrame = articleBlockFramesInCell[key] else {
          let targetY = clampedContentOffsetY(forVisibleTop: originY)
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
          return
        }
        let targetY = clampedContentOffsetY(forVisibleTop: originY + localFrame.minY)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }
      }
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
    }

    var canApplyArticleRestore: Bool {
      isViewLoaded && currentInput != nil && collectionView.window != nil
        && collectionView.bounds.height > 0
    }

    func applyArticleRestoreNormalizedOffset(_ normalizedOffset: CGFloat) {
      guard canApplyArticleRestore, normalizedOffset.isFinite else {
        return
      }
      restoreStateMachine.cancelActive()
      collectionView.layoutIfNeeded()
      let targetY = clampedContentOffsetY(forVisibleTop: normalizedOffset)
      collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
      collectionView.layoutIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
    }

    // MARK: - UICollectionViewDelegate (Visibility & Offscreen Teardown)

    func collectionView(
      _ collectionView: UICollectionView,
      willDisplay cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      guard let hosted = cell as? TimelineHostedCollectionCell else { return }
      if hosted.configuredEnvironmentGeneration != environmentGeneration,
        let itemID = dataSource.itemIdentifier(for: indexPath)
      {
        var snapshot = dataSource.snapshot()
        if snapshot.indexOfItem(itemID) != nil {
          snapshot.reconfigureItems([itemID])
          dataSource.apply(snapshot, animatingDifferences: false)
        }
      }
      let fraction = visibleFraction(for: cell.frame)
      hosted.hostedVisibility?.update(displayed: true, fraction: fraction)
    }

    func collectionView(
      _ collectionView: UICollectionView,
      didEndDisplaying cell: UICollectionViewCell,
      forItemAt indexPath: IndexPath
    ) {
      guard let hosted = cell as? TimelineHostedCollectionCell else { return }
      hosted.hostedVisibility?.endDisplay()
      updateVisibleEntriesListOnly()
    }

    func endDisplayForAllVisibleCells() {
      guard isViewLoaded else { return }
      for cell in collectionView.visibleCells {
        (cell as? TimelineHostedCollectionCell)?.hostedVisibility?.endDisplay()
      }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      restoreStateMachine.userDidBeginInteracting()
      currentInput?.onUserScrollBegan()
      transitionScrollPhase(to: .interacting)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      preserveVisibleTopAcrossTopInsetChangeIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      checkNearBottomPagination()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if decelerate {
        transitionScrollPhase(to: .decelerating)
      } else {
        restoreStateMachine.userDidEndInteracting()
        transitionScrollPhase(to: .idle)
        settleViewportAndSave()
      }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      restoreStateMachine.userDidEndInteracting()
      transitionScrollPhase(to: .idle)
      settleViewportAndSave()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      settleViewportAndSave()
    }

    // MARK: - Visibility, Metrics & Pagination Reporting

    private func transitionScrollPhase(to next: ScrollPhase) {
      let previous = scrollPhase
      scrollPhase = next
      guard let input = currentInput, input.isPageActive else { return }
      let nearBottom = isNearBottom()
      if paginationTrigger.phaseChanged(from: previous, to: next, nearBottom: nearBottom),
        input.model.loadOlderIfAvailable()
      {
        paginationTrigger.didRequest()
      }
    }

    private func checkNearBottomPagination() {
      guard let input = currentInput, input.isPageActive else { return }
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
      let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let height = max(
        0,
        collectionView.bounds.height - collectionView.adjustedContentInset.top
          - collectionView.adjustedContentInset.bottom)
      return CGRect(x: 0, y: top, width: collectionView.bounds.width, height: height)
    }

    func visibleFraction(for itemFrame: CGRect) -> Double {
      TimelineVisibilityCalculator.visibleFraction(
        itemFrame: itemFrame, visibleRect: visibleContentRect())
    }

    func updateVisibleCellsAndEntries() {
      guard isViewLoaded else { return }
      let visibleRect = visibleContentRect()
      var visibleEntries: [EntryIdentity] = []
      let sortedIndexPaths = collectionView.indexPathsForVisibleItems.sorted()

      for indexPath in sortedIndexPaths {
        guard let itemID = dataSource.itemIdentifier(for: indexPath) else { continue }
        let frame =
          collectionView.cellForItem(at: indexPath)?.frame
          ?? layout.frame(for: itemID)
          ?? .zero
        let fraction = TimelineVisibilityCalculator.visibleFraction(
          itemFrame: frame, visibleRect: visibleRect)

        if let cell = collectionView.cellForItem(at: indexPath) as? TimelineHostedCollectionCell {
          cell.hostedVisibility?.update(displayed: true, fraction: fraction)
        }

        if let input = currentInput,
          TimelineVisibilityCalculator.isVisibleForList(fraction: fraction),
          let renderID = itemID.renderingIdentity,
          let entry = input.model.entryIdentity(for: renderID)
        {
          visibleEntries.append(entry)
          input.model.recordContentPosition(
            entry, y: Double(frame.minY), renderingID: input.renderingID)
        }
      }

      if visibleEntries != lastReportedVisibleEntries {
        lastReportedVisibleEntries = visibleEntries
        currentInput?.onVisibleEntriesChanged(visibleEntries)
      }
    }

    private func updateVisibleEntriesListOnly() {
      guard let input = currentInput, isViewLoaded else { return }
      let visibleRect = visibleContentRect()
      var visibleEntries: [EntryIdentity] = []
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
        if TimelineVisibilityCalculator.isVisibleForList(fraction: fraction) {
          visibleEntries.append(entry)
        }
      }
      if visibleEntries != lastReportedVisibleEntries {
        lastReportedVisibleEntries = visibleEntries
        input.onVisibleEntriesChanged(visibleEntries)
      }
    }

    func reportViewportMetrics() {
      guard isViewLoaded, let input = currentInput else { return }
      let rawOffset = collectionView.contentOffset.y
      let normalizedOffset = rawOffset + collectionView.adjustedContentInset.top
      if lastLayoutWidth > 0 {
        lastAdjustedTopInset = collectionView.adjustedContentInset.top
        lastReportedNormalizedOffset = normalizedOffset
      }
      let visibleHeight = max(
        0,
        collectionView.bounds.height - collectionView.adjustedContentInset.top
          - collectionView.adjustedContentInset.bottom)
      let atTop = normalizedOffset <= 2
      if atTop != lastReportedAtTop {
        lastReportedAtTop = atTop
        input.onAtTopChanged(atTop)
      }
      input.onViewportMetricsChanged(
        normalizedOffset,
        rawOffset,
        collectionView.bounds.width,
        collectionView.bounds.height,
        visibleHeight,
        collectionView.contentSize.height)
    }

    private func settleViewportAndSave() {
      guard let input = currentInput else { return }
      let rawOffset = collectionView.contentOffset.y
      let normalizedOffset = rawOffset + collectionView.adjustedContentInset.top
      input.model.recordScrollOffset(
        Double(rawOffset), renderingID: input.renderingID,
        normalizedOffset: Double(normalizedOffset))
      input.onScrollSettled()
    }
  }
#endif

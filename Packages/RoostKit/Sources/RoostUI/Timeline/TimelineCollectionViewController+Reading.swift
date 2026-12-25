#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  extension TimelineCollectionViewController {
    // MARK: - Reading Chrome, Local Search, ZStack Visibility & Dynamic Item Sizing

    func attachCollectionViewToRootView() {
      guard collectionView.superview !== view else { return }
      view.addSubview(collectionView)
      NSLayoutConstraint.activate([
        collectionView.topAnchor.constraint(equalTo: view.topAnchor),
        collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])
    }

    var isAtTopForReselection: Bool {
      guard isViewLoaded, collectionView.superview === view else { return lastReportedAtTop }
      return HomeScrollControllerMetrics.isAtTop(
        contentOffsetY: collectionView.contentOffset.y,
        adjustedTopInset: collectionView.adjustedContentInset.top)
    }

    var isAnimatingProgrammaticScroll: Bool {
      pendingAnimatedScrollToTop || pendingAnimatedJumpTarget != nil
    }

    func settleViewportIntoModelForDetachOrTeardown() {
      guard let input = currentInput, !input.isLocalSearch, pendingInitialRestore == nil else {
        return
      }
      guard
        hasRestoredInitialAnchor || input.pageState?.viewport == nil
          || (input.cacheState != .fresh && input.cacheState != .stale)
      else { return }
      guard let anchor = currentViewportAnchor(for: input.renderingID) else { return }
      input.model.recordViewportAnchor(anchor, renderingID: input.renderingID)
    }

    func restoreDetachedScrollPositionIfNeeded() {
      guard let saved = pendingReattachNormalizedOffset,
        collectionView.superview === view,
        collectionView.bounds.width > 0,
        collectionView.bounds.height > 0
      else { return }
      pendingReattachNormalizedOffset = nil
      detachedVisualAnchor = nil
      collectionView.layoutIfNeeded()
      let topInset = collectionView.adjustedContentInset.top
      lastAdjustedTopInset = topInset
      let targetY = clampedContentOffsetY(forVisibleTop: saved)
      if abs(collectionView.contentOffset.y - targetY) > 0.5 {
        layout.suppressesAboveTopCompensation = true
        defer { layout.suppressesAboveTopCompensation = false }
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
      }
      preservesRestoredVisibleTop = saved > 2.0
      layout.invalidateStickySupplementaryPosition()
      syncStickyPinnedSurfaceState()
      updateEntityHeaderVisibilityIfNeeded(
        normalizedOffset: collectionView.contentOffset.y + collectionView.adjustedContentInset.top)
    }

    func syncCollectionInteractionProperties(for input: TimelineCollectionInput) {
      let desiredDismissMode: UIScrollView.KeyboardDismissMode =
        input.dismissesKeyboardInteractively ? .interactive : .none
      if collectionView.keyboardDismissMode != desiredDismissMode {
        collectionView.keyboardDismissMode = desiredDismissMode
      }

      let desiredEdgeStyle: UIScrollEdgeEffect.Style =
        input.usesHardTopScrollEdge ? .hard : .automatic
      if collectionView.topEdgeEffect.style !== desiredEdgeStyle {
        collectionView.topEdgeEffect.style = desiredEdgeStyle
      }

      if homeActiveListBridge !== input.homeActiveListBridge {
        homeActiveListBridge?.unbindController(self)
        homeActiveListBridge = input.homeActiveListBridge
      }

      let activeRowState = input.environment.postContext.rowState
      if boundRowState !== activeRowState {
        boundRowState?.onItemLayoutStateChanged = nil
        boundRowState?.onReaderContentChanged = nil
        boundRowState = activeRowState
        activeRowState?.onItemLayoutStateChanged = { [weak self] item, byReader in
          if byReader { self?.prepareReaderRowChange(for: item.renderingIdentity) }
          self?.scheduleCellSelfSizing(for: item.renderingIdentity)
        }
        activeRowState?.onReaderContentChanged = { [weak self] renderingID in
          self?.prepareReaderRowChange(for: renderingID)
          self?.scheduleCellSelfSizing(for: renderingID)
        }
      }

      let hiddenFromAccessibility = !input.environment.timelinePageVisible
      let desiredIdentifier: String? =
        hiddenFromAccessibility
        ? nil
        : (input.isLocalSearch
          ? (input.query.timeline == .bookmarks
            ? "bookmark-search-results" : "community-search-results")
          : "timeline-page")
      if collectionView.accessibilityIdentifier != desiredIdentifier {
        collectionView.accessibilityIdentifier = desiredIdentifier
      }

      if hiddenFromAccessibility {
        homeActiveListBridge?.unbindController(self)
        if collectionView.superview != nil, pendingDetachTask == nil {
          if collectionView.refreshControl?.isRefreshing == true {
            collectionView.refreshControl?.endRefreshing()
          }
          detachedVisualAnchor = captureCurrentVisualAnchor() ?? lastStableVisualAnchor
          detachedNormalizedOffset =
            collectionView.contentOffset.y + collectionView.adjustedContentInset.top
          pendingReattachNormalizedOffset = nil
          settleViewportIntoModelForDetachOrTeardown()
          if collectionView.window != nil, !view.isHidden {
            // Another kept page took its place: SwiftUI fades this one out over it
            // (`keptPage`), so the list stays until the fade has finished.
            pendingDetachTask = Task { @MainActor [weak self] in
              try? await Task.sleep(for: .seconds(ReadingStyle.fadeDuration + 0.05))
              guard let self, !Task.isCancelled else { return }
              self.pendingDetachTask = nil
              self.detachHiddenCollectionView()
            }
          } else {
            detachHiddenCollectionView()
          }
        }
      } else {
        if let pendingDetachTask {
          // Shown again before it left: the list never moved, so nothing needs restoring.
          pendingDetachTask.cancel()
          self.pendingDetachTask = nil
          detachedVisualAnchor = nil
          detachedNormalizedOffset = nil
        }
        if collectionView.superview !== view {
          attachCollectionViewToRootView()
          if let saved = detachedNormalizedOffset {
            detachedNormalizedOffset = nil
            pendingReattachNormalizedOffset = saved
          }
          if view.bounds.width > 0, view.bounds.height > 0 {
            view.layoutIfNeeded()
          }
        }
        homeActiveListBridge?.bindActiveController(self)
      }

      let hiddenNow = hiddenFromAccessibility && pendingDetachTask == nil
      if view.isHidden != hiddenNow {
        view.isHidden = hiddenNow
      }
      if view.isUserInteractionEnabled == hiddenFromAccessibility {
        view.isUserInteractionEnabled = !hiddenFromAccessibility
      }
      if collectionView.isHidden != hiddenNow {
        collectionView.isHidden = hiddenNow
      }
      if view.accessibilityElementsHidden != hiddenFromAccessibility {
        view.accessibilityElementsHidden = hiddenFromAccessibility
      }
      if collectionView.accessibilityElementsHidden != hiddenFromAccessibility {
        collectionView.accessibilityElementsHidden = hiddenFromAccessibility
      }
    }

    /// A hidden page's list leaves the window; its rows then learn the page is hidden.
    func detachHiddenCollectionView() {
      guard isViewLoaded, let input = currentInput, !input.environment.timelinePageVisible
      else { return }
      collectionView.removeFromSuperview()
      view.isHidden = true
      collectionView.isHidden = true
      reconfigureStaleVisibleCellsIfNeeded()
    }

    /// Runs inside the reader's tap, before SwiftUI redraws a hosted row: the row starts its
    /// crossfade and clips to its bounds now, so its new content never shows over the row below
    /// while it waits to be measured. A native row does the same when it lays out the change.
    private func prepareReaderRowChange(for renderingID: TimelineRowRenderingIdentity) {
      noteReaderRowChange(renderingID)
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      for cell in collectionView.visibleCells {
        guard let hosted = cell as? TimelineHostedCollectionCell,
          hosted.hostedItemID?.renderingIdentity == renderingID
        else { continue }
        hosted.contentView.crossfadeNextDraw()
        if !reduceMotion { hosted.clipsToBounds = true }
      }
    }

    func scheduleCellSelfSizing(for targetRenderingID: TimelineRowRenderingIdentity) {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.isViewLoaded, self.collectionView.superview === self.view else {
          return
        }
        for cell in self.collectionView.visibleCells {
          if let hosted = cell as? TimelineHostedCollectionCell,
            let itemID = hosted.hostedItemID,
            itemID.renderingIdentity == targetRenderingID
          {
            self.applyRowHeightChange(for: itemID)
          } else if let native = cell as? TimelineNativePostCell,
            let itemID = native.boundItemID,
            itemID.renderingIdentity == targetRenderingID
          {
            native.invalidateLayoutAndRequestResize()
          }
        }
        self.readerRowChanges.remove(targetRenderingID)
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
      preservesRestoredVisibleTop = false
      pendingAnimatedJumpTarget = nil
      pendingFractionalSelfSizeAnchor = nil
      collectionView.layoutIfNeeded()
      let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
      // A refresh that goes to the top while its control still spins is already there; ending
      // the refresh settles the list. Moving it now left the control's space open for good.
      guard abs(collectionView.contentOffset.y - topOffset.y) > 0.5,
        collectionView.refreshControl?.isRefreshing != true
          || collectionView.contentOffset.y > topOffset.y + 0.5
      else {
        pendingAnimatedScrollToTop = false
        return
      }
      if animated {
        pendingAnimatedScrollToTop = true
        layout.suppressesAboveTopCompensation = true
        // From far down, scrolling the whole way would lay out and measure every row passed;
        // jump to a screen from the top and scroll the last screen, as Mail and Photos do.
        let screen = collectionView.bounds.height
        if screen > 0, collectionView.contentOffset.y - topOffset.y > screen * 2 {
          collectionView.setContentOffset(
            CGPoint(x: 0, y: topOffset.y + screen), animated: false)
          collectionView.layoutIfNeeded()
        }
        collectionView.setContentOffset(
          CGPoint(x: 0, y: -collectionView.adjustedContentInset.top), animated: true)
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

    /// A tap on the status bar goes the way choosing the tab again does, rather than the
    /// system's own scroll: the hidden bars and the new-posts pill reset, rows measured on the
    /// way up do not shift what shows, and a long way up starts a screen from the top.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
      guard scrollView === collectionView, let input = currentInput else { return true }
      if chromeAdapter.hidden { input.onReadingChromeHiddenChanged(false) }
      input.model.clearNewPostNotice()
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      performScrollToTop(animated: !reduceMotion)
      return false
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
        preservesRestoredVisibleTop = false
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
      pendingReappearVisualAnchor =
        detachedVisualAnchor ?? captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      environmentGenerationAtDisappear = environmentGeneration
      layoutKeyAtDisappear = layout.heightCache.layoutKey
      inlinePlaybackCoordinator.stopAll()
      imagePrefetcher.cancelAll()
      translationPrefetcher.cancel()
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
      if let input = currentInput {
        syncInlinePlaybackState(for: input)
      }
      inlinePlaybackCoordinator.didSettleScroll()
    }

    func reconfigureEmptyStateIfViewportHeightChanged() {
      guard isViewLoaded, currentInput != nil else { return }
      let height = fillingViewportHeight()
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
      case .ownerHeader(token: nil):
        return true
      default:
        return false
      }
    }

    func estimatedHeightForItem(_ itemID: TimelineListItemID) -> CGFloat? {
      switch itemID {
      case .retainedFeedback:
        return 64
      case .emptyState, .deletedPostDetail:
        return max(200, fillingViewportHeight())
      case .ownerHeader, .localSearchCommunityHeader:
        return 180
      case .communityLocalSearchControls:
        return 56
      case .localSearchHeader:
        return 44
      case .earlierWindowFallback:
        return 84
      case .inlineLoading, .publishedReplyNotice:
        return 56
      case .inlineRetry, .detailEmptyReplies:
        return 120
      case .listEmptyPosts:
        return 220
      case .profileEmptySection:
        return 200
      case .appendContinuation, .laterWindow:
        return 64
      case .loadedFilterStatus:
        return 120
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

    // MARK: - Synchronous Anchor Preservation & Far Restore

    /// Synchronous same-turn anchor preservation (apply -> layout -> trailing inset -> offset -> converge).
    func performSynchronousAnchorPreservation(
      anchor: TimelineVisualAnchor, useFraction: Bool = false
    ) {
      guard
        let token = restoreStateMachine.beginRestore(
          targetID: anchor.itemID,
          intraRowOffset: anchor.intraRowOffset,
          intraRowFraction: anchor.intraRowFraction,
          useFraction: useFraction)
      else {
        collectionView.layoutIfNeeded()
        return
      }
      pendingAnimatedScrollToTop = false
      pendingFractionalSelfSizeAnchor = nil
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      collectionView.layoutIfNeeded()
      for _ in 0..<6 {
        guard restoreStateMachine.canApply(token: token) else { return }
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: focalEquivalentOffset(for: anchor))
        guard let frame = layout.frame(for: anchor.itemID) else {
          restoreStateMachine.markCompleted(token: token)
          return
        }
        let resolvedIntra =
          useFraction
          ? reflowOffset(anchor, height: frame.height)
          : anchor.resolvedOffset(forItemHeight: frame.height, useFraction: false)
        let targetY = clampedContentOffsetY(forVisibleTop: frame.minY + resolvedIntra)
        let error = abs(collectionView.contentOffset.y - targetY)
        switch restoreStateMachine.evaluatePass(token: token, error: error, targetY: targetY) {
        case .reached, .stop:
          if useFraction, anchor.intraRowFraction > 0.001,
            !layout.heightCache.isMeasured(anchor.itemID)
          {
            pendingFractionalSelfSizeAnchor = anchor
          }
          return
        case .apply:
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
          collectionView.layoutIfNeeded()
        }
      }
      restoreStateMachine.markCompleted(token: token)
      if useFraction, anchor.intraRowFraction > 0.001, !layout.heightCache.isMeasured(anchor.itemID)
      {
        pendingFractionalSelfSizeAnchor = anchor
      }
    }

    /// Synchronous far-anchor restore (scrollToItem -> layout -> bounded offset convergence)
    /// used on initial display, outline jumps, or embedded-post/gallery return so no top-frame flash occurs.
    func performSynchronousFarRestore(
      anchor: TimelineVisualAnchor, useFraction: Bool = false, overrideUser: Bool = false
    ) {
      guard let indexPath = dataSource.indexPath(for: anchor.itemID) else {
        collectionView.layoutIfNeeded()
        return
      }
      guard
        let token = restoreStateMachine.beginRestore(
          targetID: anchor.itemID,
          intraRowOffset: anchor.intraRowOffset,
          intraRowFraction: anchor.intraRowFraction,
          useFraction: useFraction,
          overrideUser: overrideUser)
      else {
        collectionView.layoutIfNeeded()
        return
      }
      pendingAnimatedScrollToTop = false
      pendingFractionalSelfSizeAnchor = nil
      preservesRestoredVisibleTop = true
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      collectionView.layoutIfNeeded()
      collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
      collectionView.layoutIfNeeded()

      for _ in 0..<TimelineRestoreStateMachine.defaultMaxPasses {
        guard restoreStateMachine.canApply(token: token) else { return }
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: focalEquivalentOffset(for: anchor))
        guard let frame = layout.frame(for: anchor.itemID) else {
          restoreStateMachine.markCompleted(token: token)
          return
        }
        let resolvedIntra = anchor.resolvedOffset(
          forItemHeight: frame.height, useFraction: useFraction)
        let targetY = clampedContentOffsetY(forVisibleTop: frame.minY + resolvedIntra)
        let error = abs(collectionView.contentOffset.y - targetY)
        switch restoreStateMachine.evaluatePass(token: token, error: error, targetY: targetY) {
        case .reached:
          // One verification layout pass in case newly materialized cells shifted height.
          collectionView.layoutIfNeeded()
          if let verified = layout.frame(for: anchor.itemID) {
            let verifiedIntra = anchor.resolvedOffset(
              forItemHeight: verified.height, useFraction: useFraction)
            let verifiedY = clampedContentOffsetY(forVisibleTop: verified.minY + verifiedIntra)
            if abs(collectionView.contentOffset.y - verifiedY) > 0.5 {
              collectionView.setContentOffset(CGPoint(x: 0, y: verifiedY), animated: false)
              collectionView.layoutIfNeeded()
            }
          }
          if useFraction, anchor.intraRowFraction > 0.001,
            !layout.heightCache.isMeasured(anchor.itemID)
          {
            pendingFractionalSelfSizeAnchor = anchor
          }
          return
        case .stop:
          return
        case .apply:
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
          collectionView.layoutIfNeeded()
        }
      }
      restoreStateMachine.markCompleted(token: token)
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

    /// A refresh the reader asked for without pulling (choosing Home again at its top) shows
    /// as one: the list moves down to show the refresh control spinning until the read ends.
    /// A list without the control, or off screen, just reads.
    func refreshVisibly(_ read: @escaping @MainActor () async -> Void) {
      guard isViewLoaded, collectionView.window != nil, scrollPhase == .idle,
        let control = collectionView.refreshControl, !control.isRefreshing
      else {
        Task { await read() }
        return
      }
      refreshTask?.cancel()
      let top = -collectionView.adjustedContentInset.top
      control.beginRefreshing()
      let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
      collectionView.setContentOffset(
        CGPoint(x: 0, y: top - control.frame.height), animated: !reduceMotion)
      refreshTask = Task { @MainActor [weak self, weak control] in
        await read()
        control?.endRefreshing()
        self?.refreshTask = nil
      }
    }

    /// UIKit can require a much longer drag under a tall navigation bar. Measure the
    /// bounce past the resting top and leave an already triggered native refresh alone.
    private var pullDistance: CGFloat {
      max(0, -(collectionView.contentOffset.y + collectionView.adjustedContentInset.top))
    }

    func updatePullReadiness() {
      guard let input = currentInput, input.isPageActive, !refreshedDuringDrag,
        collectionView.refreshControl?.isRefreshing == false
      else { return }
      if !pullArmed, pullDistance >= 96 {
        pullArmed = true
        ReadingHaptic.selection.play(input.environment.readingServices.preferences)
      } else if pullDistance < 76 {
        pullArmed = false
      }
    }

    func finishPullToRefresh() {
      defer { pullArmed = false }
      guard !refreshedDuringDrag, let control = collectionView.refreshControl,
        !control.isRefreshing,
        refreshTask == nil, currentInput?.isPageActive == true,
        pullDistance >= (pullArmed ? 76 : 96)
      else { return }
      control.beginRefreshing()
      handleRefreshControl(control)
    }

    @objc private func handleRefreshControl(_ sender: UIRefreshControl) {
      // A fast native refresh can finish before this same finger lifts.
      guard refreshTask == nil else { return }
      guard !refreshedDuringDrag else {
        sender.endRefreshing()
        return
      }
      refreshedDuringDrag = true
      guard let input = currentInput, input.isPageActive, let action = input.refreshAction else {
        sender.endRefreshing()
        return
      }
      let token = input.renderingID
      ReadingHaptic.press.play(input.environment.readingServices.preferences)
      refreshTask = Task { @MainActor [weak self, weak sender] in
        await action()
        guard !Task.isCancelled else { return }
        sender?.endRefreshing()
        if let active = self?.currentInput, active.renderingID == token, active.isPageActive {
          ReadingHaptic.selection.play(active.environment.readingServices.preferences)
        }
        self?.refreshTask = nil
      }
    }
  }
#endif

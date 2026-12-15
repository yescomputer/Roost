#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// UIKit reading list controller owning one vertical `UICollectionView`, one diffable data
  /// source, and one cached-height `TimelineCollectionLayout`.
  ///
  /// Holds no second copy of business state: reads snapshots from `TimelinePageModel`, supplies
  /// live anchors via `TimelineViewportProviding`, and applies snapshot updates + anchor
  /// compensation synchronously in a single main-thread turn.
  @MainActor
  final class TimelineCollectionViewController: UIViewController, UICollectionViewDelegate,
    TimelineViewportProviding
  {
    let layout: TimelineCollectionLayout
    let collectionView: UICollectionView

    var dataSource: UICollectionViewDiffableDataSource<Int, TimelineListItemID>!
    private var cellRegistration:
      UICollectionView.CellRegistration<TimelineHostedCollectionCell, TimelineListItemID>!
    var supplementaryRegistration:
      UICollectionView.SupplementaryRegistration<TimelineHostedSupplementaryView>!

    var currentInput: TimelineCollectionInput?
    private var pendingInitialInput: TimelineCollectionInput?
    var appliedItems: [TimelineListItemID] = []
    var appliedSignatures: [TimelineListItemID: TimelineListItemSignature] = [:]
    var appliedEnvironment: TimelineHostedEnvironment?
    var appliedContents: [TimelineListItemID: TimelineListItemContent] = [:]
    var environmentGeneration: UInt64 = 1

    var restoreStateMachine = TimelineRestoreStateMachine()
    var paginationTrigger = TimelinePaginationTrigger()
    var scrollPhase: ScrollPhase = .idle
    var shortThreadTrailingInset: CGFloat = 0
    var extraTopInsetHeight: CGFloat = 0
    var topStatusInsetHeight: CGFloat = 0
    var bottomStatusInsetHeight: CGFloat = 0
    var hasRestoredInitialAnchor = false
    var hasRestoredSavedArticleAnchor = false
    var hasUserInteracted = false
    var lastHandledEffectRevision: UInt64 = 0
    var pendingInitialRestore: (anchor: TimelineVisualAnchor, useFraction: Bool)?
    var lastStableVisualAnchor: TimelineVisualAnchor?
    var pendingReappearVisualAnchor: TimelineVisualAnchor?
    var environmentGenerationAtDisappear: UInt64 = 0
    var layoutKeyAtDisappear: TimelineLayoutCacheKey?
    var pendingAnimatedJumpTarget: TimelineListItemID?
    var pendingFractionalSelfSizeAnchor: TimelineVisualAnchor?
    var lastLayoutWidth: CGFloat = 0
    var lastLayoutHeight: CGFloat = 0
    var lastReportedContentHeight: CGFloat = 0
    var lastAdjustedTopInset: CGFloat?
    var lastReportedNormalizedOffset: CGFloat = 0
    var lastReportedVisibleEntries: [EntryIdentity] = []
    var lastReportedAtTop = true
    var refreshTask: Task<Void, Never>?
    var traitRegistration: (any UITraitChangeRegistration)?
    var chromeAdapter = TimelineChromeScrollAdapter()
    var lastHandledChromeResetSequence: UInt64 = 0
    var pendingChromeInsetTransition = false
    var localSearchAnchorState = TimelineLocalSearchAnchorState()
    var sortAnchorState = TimelineSortAnchorState()
    var appliedSectionControlsToken: AnyHashable?
    var appliedHasStickySectionControls = false
    var lastAppliedPageActive = true
    var lastConfiguredEmptyStateHeight: CGFloat = 0
    var pendingAnimatedScrollToTop = false
    var detachedNormalizedOffset: CGFloat?
    var detachedVisualAnchor: TimelineVisualAnchor?
    var pendingReattachNormalizedOffset: CGFloat?
    weak var homeStripBridge: HomeStripBridge?
    weak var boundRowState: TimelineRowStateStore?

    init() {
      let layout = TimelineCollectionLayout()
      self.layout = layout
      self.collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
      refreshTask?.cancel()
      endDisplayForAllVisibleCells()
      homeStripBridge?.unbindController(self)
      boundRowState?.onItemLayoutStateChanged = nil
      settleViewportIntoModelForDetachOrTeardown()
      if currentInput?.model.viewportProvider === self {
        currentInput?.model.viewportProvider = nil
      }
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear

      collectionView.backgroundColor = .clear
      collectionView.alwaysBounceVertical = true
      collectionView.allowsSelection = false
      collectionView.contentInsetAdjustmentBehavior = .automatic
      collectionView.selfSizingInvalidation = .enabledIncludingConstraints
      collectionView.delegate = self
      collectionView.translatesAutoresizingMaskIntoConstraints = false
      attachCollectionViewToRootView()

      configureLayoutCallbacks()
      configureDataSource()
      registerTraitObservers()

      if let initial = pendingInitialInput {
        pendingInitialInput = nil
        applyInput(initial)
      }
    }

    override func viewSafeAreaInsetsDidChange() {
      super.viewSafeAreaInsetsDidChange()
      restoreDetachedScrollPositionIfNeeded()
      observeReadingChrome(forceLayoutChanged: true)
      preserveVisibleTopAcrossTopInsetChangeIfNeeded(statusBarInsetChanged: false)
      syncStickyPositionForTopInsetChangeIfNeeded()
      reconfigureEmptyStateIfViewportHeightChanged()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let width = collectionView.bounds.width
      let height = collectionView.bounds.height
      guard collectionView.superview === view, width > 0, height > 0 else { return }

      restoreDetachedScrollPositionIfNeeded()
      preserveVisibleTopAcrossTopInsetChangeIfNeeded(statusBarInsetChanged: false)
      syncStickyPositionForTopInsetChangeIfNeeded()
      reconfigureEmptyStateIfViewportHeightChanged()

      let widthChanged = lastLayoutWidth > 0 && abs(width - lastLayoutWidth) > 0.5
      let heightChanged = lastLayoutHeight > 0 && abs(height - lastLayoutHeight) > 0.5

      if widthChanged || heightChanged {
        lastLayoutWidth = width
        lastLayoutHeight = height
        currentInput?.onViewportSizeChanged(width, height)
        if widthChanged {
          handleContainerWidthOrTraitChange()
        } else {
          updateShortThreadTrailingInsetIfNeeded()
          reportViewportMetrics()
        }
      } else if lastLayoutWidth == 0 {
        lastLayoutWidth = width
        lastLayoutHeight = height
        currentInput?.onViewportSizeChanged(width, height)
      }

      if let pending = pendingInitialRestore {
        pendingInitialRestore = nil
        performSynchronousFarRestore(
          anchor: pending.anchor, useFraction: pending.useFraction)
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: focalEquivalentOffset(for: pending.anchor))
        reportViewportMetrics()
        updateVisibleCellsAndEntries()
      }

      let currentContentHeight = collectionView.contentSize.height
      if abs(currentContentHeight - lastReportedContentHeight) > 0.5 {
        lastReportedContentHeight = currentContentHeight
        reportViewportMetrics()
      }
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      reconfigureStaleVisibleCellsIfNeeded()
      restoreReappearAnchorIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      reconfigureStaleVisibleCellsIfNeeded()
      restoreReappearAnchorIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      captureDisappearState()
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      endDisplayForAllVisibleCells()
    }

    func reconfigureStaleVisibleCellsIfNeeded() {
      guard isViewLoaded, currentInput != nil else { return }
      var stale: [TimelineListItemID] = []
      var seen: Set<TimelineListItemID> = []
      for indexPath in collectionView.indexPathsForVisibleItems {
        guard
          let cell = collectionView.cellForItem(at: indexPath) as? TimelineHostedCollectionCell,
          cell.configuredEnvironmentGeneration != environmentGeneration,
          let itemID = dataSource.itemIdentifier(for: indexPath),
          seen.insert(itemID).inserted
        else { continue }
        stale.append(itemID)
      }
      guard !stale.isEmpty else { return }
      var snapshot = dataSource.snapshot()
      let valid = stale.filter { snapshot.indexOfItem($0) != nil }
      if !valid.isEmpty {
        snapshot.reconfigureItems(valid)
        dataSource.apply(snapshot, animatingDifferences: false)
        collectionView.layoutIfNeeded()
      }
      if let input = currentInput {
        syncLiveStickySectionControlsViewIfNeeded(
          input: input, envChanged: false, layoutInvalidated: false)
      }
    }

    func tearDown() {
      refreshTask?.cancel()
      refreshTask = nil
      endDisplayForAllVisibleCells()
      homeStripBridge?.unbindController(self)
      homeStripBridge = nil
      boundRowState?.onItemLayoutStateChanged = nil
      boundRowState = nil
      settleViewportIntoModelForDetachOrTeardown()
      if currentInput?.model.viewportProvider === self {
        currentInput?.model.viewportProvider = nil
      }
      currentInput = nil
    }

    private func configureLayoutCallbacks() {
      layout.itemIDForIndexPath = { [weak self] indexPath in
        self?.dataSource?.itemIdentifier(for: indexPath)
      }
      layout.estimatedHeightOverride = { [weak self] itemID in
        self?.estimatedHeightForItem(itemID)
      }
      layout.onDidSelfSizeItem = { [weak self] itemID, oldFrame, newFrame in
        self?.handleItemDidSelfSize(itemID, oldFrame: oldFrame, newFrame: newFrame)
      }
      layout.onStickyPinnedChanged = { [weak self] pinned in
        guard let surface = self?.currentInput?.surface,
          surface.sectionControlsPinned != pinned
        else { return }
        surface.sectionControlsPinned = pinned
      }
      layout.onStickyHeightChanged = { [weak self] height in
        guard let surface = self?.currentInput?.surface,
          abs(surface.sectionControlsHeight - height) > 0.5
        else { return }
        surface.sectionControlsHeight = height
      }
    }

    private func configureDataSource() {
      cellRegistration = UICollectionView.CellRegistration<
        TimelineHostedCollectionCell, TimelineListItemID
      > { [weak self] cell, _, itemID in
        self?.configureHostedCell(cell, itemID: itemID)
      }

      dataSource = UICollectionViewDiffableDataSource<Int, TimelineListItemID>(
        collectionView: collectionView
      ) { [weak self] collectionView, indexPath, itemID in
        guard let self else { return UICollectionViewCell() }
        return collectionView.dequeueConfiguredReusableCell(
          using: self.cellRegistration, for: indexPath, item: itemID)
      }
      configureSupplementaryRegistration()
    }

    func configureHostedCell(_ cell: TimelineHostedCollectionCell, itemID: TimelineListItemID) {
      guard let input = currentInput, let content = appliedContents[itemID] else { return }

      let visibility: TimelineHostedCellVisibility
      if cell.hostedItemID == itemID, let existing = cell.hostedVisibility {
        visibility = existing
      } else {
        cell.hostedVisibility?.endDisplay()
        let created = TimelineHostedCellVisibility()
        cell.hostedVisibility = created
        cell.hostedItemID = itemID
        visibility = created
      }

      let containerWidth = collectionView.bounds.width
      let viewportHeight = visibleViewportHeight()
      if itemID == .emptyState || itemID == .deletedPostDetail {
        lastConfiguredEmptyStateHeight = viewportHeight
      }
      let cellEnvironment = input.environment.withCellContext(
        containerWidth: containerWidth, visibility: visibility)

      cell.contentConfiguration = UIHostingConfiguration {
        TimelineHostedItemRootView(
          itemID: itemID,
          content: content,
          dependencies: input.dependencies,
          environment: cellEnvironment,
          visibleViewportHeight: viewportHeight
        )
      }
      .margins(.all, 0)
      cell.configuredEnvironmentGeneration = environmentGeneration
      cell.backgroundColor = .clear
    }

    private func registerTraitObservers() {
      traitRegistration = registerForTraitChanges(
        [UITraitPreferredContentSizeCategory.self, UITraitLayoutDirection.self]
      ) { (controller: TimelineCollectionViewController, _) in
        controller.handleContainerWidthOrTraitChange()
      }
    }

    // MARK: - Snapshot & Environment Updates

    func applyInput(_ input: TimelineCollectionInput) {
      guard isViewLoaded else {
        pendingInitialInput = input
        input.model.viewportProvider = self
        return
      }

      let previousInput = currentInput
      let pageIdentityChanged =
        previousInput.map {
          $0.query != input.query || $0.account != input.account
            || $0.renderingID != input.renderingID
        } ?? true

      if pageIdentityChanged {
        if let oldModel = previousInput?.model, oldModel.viewportProvider === self {
          oldModel.viewportProvider = nil
        }
        resetStateForNewPage()
      }

      currentInput = input
      input.model.viewportProvider = self
      syncRefreshControl(enabled: input.refreshAction != nil)
      syncCollectionInteractionProperties(for: input)
      syncReadingChromeInput(input)

      let becameInactive =
        previousInput != nil && !pageIdentityChanged && lastAppliedPageActive && !input.isPageActive
      let becameActive =
        previousInput != nil && !pageIdentityChanged && !lastAppliedPageActive && input.isPageActive
      lastAppliedPageActive = input.isPageActive
      if becameInactive {
        handleBecameInactive()
      }

      let resolvedExtraTop = max(
        input.extraTopInsetHeight, input.homeStripBridge?.stripHeight ?? 0)
      applyAdditionalSafeAreaInsets(
        extraTop: resolvedExtraTop,
        topStatus: input.topStatusInsetHeight,
        bottomStatus: input.bottomStatusInsetHeight)

      // Check global layout cache key (width + typography + line height + density + media size + Dynamic Type).
      let currentKey = makeLayoutCacheKey(for: input)
      let layoutKeyInvalidated = layout.updateLayoutCacheKey(currentKey)

      // Determine whether non-structural environment values changed enough to reconfigure visible cells.
      let envRenderingChanged =
        appliedEnvironment.map { input.environment.renderingDiffers(from: $0) } ?? false
      let envLayoutChanged =
        appliedEnvironment.map { input.environment.layoutHeightDiffers(from: $0) } ?? false
      appliedEnvironment = input.environment
      if envRenderingChanged || layoutKeyInvalidated || envLayoutChanged {
        environmentGeneration &+= 1
      }

      // Capture visual anchor BEFORE applying snapshot or invalidating layout.
      // If UIKit resized `collectionView.bounds` before SwiftUI delivered `applyInput`, prefer
      // `lastStableVisualAnchor` captured at the previous bounds so intermediate UIKit offset
      // clamping or self-sizing cannot drift the anchor to an adjacent paragraph.
      let boundsChangedSinceLastLayout =
        lastLayoutWidth > 0
        && (abs(collectionView.bounds.width - lastLayoutWidth) > 0.5
          || abs(collectionView.bounds.height - lastLayoutHeight) > 0.5)
      let preApplyAnchor: TimelineVisualAnchor? = {
        guard !pageIdentityChanged else { return nil }
        if boundsChangedSinceLastLayout,
          let stable = lastStableVisualAnchor,
          appliedItems.contains(stable.itemID)
        {
          return stable
        }
        return captureCurrentVisualAnchor() ?? lastStableVisualAnchor
      }()

      let localSearchTransition: TimelineLocalSearchAnchorState.Transition =
        pageIdentityChanged
        ? .none
        : localSearchAnchorState.transition(
          isSearching: input.isLocalSearch,
          searchText: input.localSearchText,
          currentOriginalAnchor: { preApplyAnchor ?? lastStableVisualAnchor },
          currentLayoutKey: currentKey)

      let sortTransition: TimelineSortAnchorState.Transition =
        (pageIdentityChanged || input.isLocalSearch)
        ? .none
        : sortAnchorState.transition(
          to: input.profilePostSort,
          currentLatestAnchor: { preApplyAnchor ?? lastStableVisualAnchor },
          isAtTop: lastReportedNormalizedOffset <= 2.0,
          isPinned: layout.isStickyPinned(),
          currentLayoutKey: currentKey)

      // Sync per-row content versions so modified rows invalidate only their own cached heights.
      _ = layout.syncContentVersions(input.rowVersions)
      let layoutStructureChanged = layout.updateStructureConfiguration(
        modes: input.itemModes,
        hasStickySectionControls: input.sectionControlsContent != nil,
        stickyAfterItemID: input.stickyAfterItemID)
      if layoutKeyInvalidated || envLayoutChanged || layoutStructureChanged {
        layout.markNeedsFullRebuild()
      }

      let oldItems = appliedItems
      let oldSet = Set(oldItems)
      let newItems = input.items
      let newSet = Set(newItems)
      let structureChanged = oldItems != newItems

      // Collect items that remain in both snapshots and need in-place cell reconfiguration.
      var toReconfigure: [TimelineListItemID] = []
      var reconfigureSet: Set<TimelineListItemID> = []
      let visibleItemIDs: Set<TimelineListItemID> =
        (envRenderingChanged || layoutKeyInvalidated)
        ? Set(
          collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        )
        : []

      for itemID in newItems where oldSet.contains(itemID) {
        let signatureChanged = appliedSignatures[itemID] != input.signatures[itemID]
        let forced = itemRequiresForcedReconfigure(itemID, input: input)
        if signatureChanged || forced || visibleItemIDs.contains(itemID) {
          if reconfigureSet.insert(itemID).inserted {
            toReconfigure.append(itemID)
          }
          if signatureChanged || forced {
            layout.invalidateItemHeight(itemID)
          }
        }
      }

      appliedContents = input.contents
      appliedSignatures = input.signatures
      appliedItems = newItems
      layout.pruneCache(retaining: newSet, preservingOriginalRows: input.isLocalSearch)

      // Decide positioning action before applying the snapshot.
      let positioningAction = resolvePositioningAction(
        input: input,
        pageIdentityChanged: pageIdentityChanged,
        structureChanged: structureChanged,
        layoutKeyInvalidated: layoutKeyInvalidated || envLayoutChanged,
        localSearchTransition: localSearchTransition,
        sortTransition: sortTransition,
        oldItems: oldItems,
        newItems: newItems,
        preApplyAnchor: preApplyAnchor)

      if structureChanged || !toReconfigure.isEmpty {
        var snapshot = NSDiffableDataSourceSnapshot<Int, TimelineListItemID>()
        snapshot.appendSections([0])
        snapshot.appendItems(newItems, toSection: 0)
        if !toReconfigure.isEmpty {
          snapshot.reconfigureItems(toReconfigure)
        }
        dataSource.apply(snapshot, animatingDifferences: false)
      }
      if layoutKeyInvalidated || envLayoutChanged || layoutStructureChanged {
        layout.invalidateLayout()
      }

      guard collectionView.bounds.width > 0, collectionView.bounds.height > 0 else {
        switch positioningAction {
        case .farRestore(let anchor, let useFraction, _),
          .preserveAnchor(let anchor, let useFraction):
          pendingInitialRestore = (anchor, useFraction)
        default:
          break
        }
        return
      }

      if layoutKeyInvalidated || envLayoutChanged || layoutStructureChanged {
        layout.suppressesAboveTopCompensation = true
        defer { layout.suppressesAboveTopCompensation = false }
        executePositioningAction(positioningAction, input: input)
      } else {
        executePositioningAction(positioningAction, input: input)
      }
      if case .none = positioningAction {
        restoreDetachedScrollPositionIfNeeded()
      } else {
        pendingReattachNormalizedOffset = nil
        detachedVisualAnchor = nil
      }
      syncLiveStickySectionControlsViewIfNeeded(
        input: input,
        envChanged: envRenderingChanged,
        layoutInvalidated: layoutKeyInvalidated || envLayoutChanged || layoutStructureChanged)
      if boundsChangedSinceLastLayout {
        lastLayoutWidth = collectionView.bounds.width
        lastLayoutHeight = collectionView.bounds.height
      }
      updateShortThreadTrailingInsetIfNeeded(
        explicitFocalIntraRowOffset: explicitFocalOffset(from: positioningAction))
      if becameActive {
        handleBecameActive()
      } else {
        reportViewportMetrics()
        updateVisibleCellsAndEntries()
      }
      recordStableVisualAnchorIfReady()
      let currentContentHeight = collectionView.contentSize.height
      if abs(currentContentHeight - lastReportedContentHeight) > 0.5 {
        lastReportedContentHeight = currentContentHeight
        reportViewportMetrics()
      }
    }

    // MARK: - Positioning & Anchor Resolution

    enum PositioningAction {
      case none
      case scrollToTop(animated: Bool)
      case scrollToItem(
        TimelineListItemID, alignment: TimelineListScrollRequest.Alignment, animated: Bool)
      case scrollToNormalizedOffset(CGFloat, animated: Bool)
      case preserveAnchor(anchor: TimelineVisualAnchor, useFraction: Bool)
      case farRestore(anchor: TimelineVisualAnchor, useFraction: Bool, overrideUser: Bool = false)
    }

    private func explicitFocalOffset(from action: PositioningAction) -> CGFloat? {
      switch action {
      case .preserveAnchor(let anchor, _), .farRestore(let anchor, _, _):
        return focalEquivalentOffset(for: anchor)
      default:
        return nil
      }
    }

    private func resolvePositioningAction(
      input: TimelineCollectionInput,
      pageIdentityChanged: Bool,
      structureChanged: Bool,
      layoutKeyInvalidated: Bool,
      localSearchTransition: TimelineLocalSearchAnchorState.Transition,
      sortTransition: TimelineSortAnchorState.Transition,
      oldItems: [TimelineListItemID],
      newItems: [TimelineListItemID],
      preApplyAnchor: TimelineVisualAnchor?
    ) -> PositioningAction {
      // 1. Explicit one-shot sequenced scroll request (keyboard j/k, gallery return, outline jump, top).
      if let request = input.scrollRequest,
        restoreStateMachine.consumeRequestIfNew(request.sequence)
      {
        switch request.kind {
        case .top(let animated):
          return .scrollToTop(animated: animated)
        case .item(let id, let alignment, let animated):
          return .scrollToItem(id, alignment: alignment, animated: animated)
        case .normalizedOffset(let y, let animated):
          return .scrollToNormalizedOffset(y, animated: animated)
        case .anchor(let anchor):
          if let target = resolveVisualAnchor(for: anchor, input: input) {
            return .farRestore(anchor: target, useFraction: false, overrideUser: true)
          }
          return .none
        }
      }

      // 1a. If an animated scroll-to-top (e.g. Home tab topAndRefresh) is in flight when a
      // snapshot update arrives, finish cleanly at top so UIKit cannot swallow the end callback
      // or pull the list back down via anchor preservation.
      if pendingAnimatedScrollToTop, !restoreStateMachine.isUserInteracting {
        if let rev = input.pageState?.revision {
          lastHandledEffectRevision = rev
        }
        return .scrollToTop(animated: false)
      }

      // 1b. Local search snapshot transitions (Bookmarks / Community loaded search in same controller).
      if let localAction = resolveLocalSearchPositioningAction(
        transition: localSearchTransition, input: input, newItems: newItems)
      {
        return localAction
      }
      if input.isLocalSearch {
        if layoutKeyInvalidated, !restoreStateMachine.isUserInteracting,
          let anchor = preApplyAnchor, newItems.contains(anchor.itemID)
        {
          return .preserveAnchor(anchor: anchor, useFraction: true)
        }
        return .none
      }

      // 1c. Profile posts sort switch (.latest <-> .popular) inside the same controller.
      if let sortAction = resolveProfileSortPositioningAction(
        transition: sortTransition, input: input, newItems: newItems)
      {
        return sortAction
      }

      // 2. Saved mid-article paragraph anchor (e.g. detail page recreated after embedded post return).
      if input.isDetailPage, !hasRestoredSavedArticleAnchor, !hasUserInteracted,
        !restoreStateMachine.isUserInteracting,
        let savedParagraph = input.articlePositions?.anchor(for: input.account, query: input.query)
      {
        let focalRow = TimelineRowRenderingIdentity.focal(input.query, input.account)
        let visual = savedParagraph.visualAnchor(for: focalRow)
        if newItems.contains(visual.itemID) {
          hasRestoredSavedArticleAnchor = true
          hasRestoredInitialAnchor = true
          if let rev = input.pageState?.revision {
            lastHandledEffectRevision = rev
          }
          return .farRestore(anchor: visual, useFraction: true)
        }
      }

      // 3. First display of loaded rows: restore saved viewport anchor before first on-screen frame.
      if !hasRestoredInitialAnchor, !input.rows.isEmpty,
        input.cacheState == .fresh || input.cacheState == .stale
      {
        hasRestoredInitialAnchor = true
        if let rev = input.pageState?.revision {
          lastHandledEffectRevision = rev
        }
        let savedViewport = input.pageState?.viewport ?? input.initialFallbackAnchor
        let projected = savedViewport.flatMap { input.model.projectedAnchor($0) }
        let target = projected.flatMap { resolveVisualAnchor(for: $0, input: input) }
        switch TimelineInitialRestorePolicy.resolve(
          projected: projected,
          firstRowEntryID: input.rows.first?.id.entryID,
          target: target,
          preApplyAnchor: preApplyAnchor,
          newItems: newItems)
        {
        case .stayAtTop:
          return .scrollToTop(animated: false)
        case .preserve(let anchor):
          return .preserveAnchor(anchor: anchor, useFraction: false)
        case .farRestore(let anchor):
          return .farRestore(anchor: anchor, useFraction: false)
        case .none:
          break
        }
      }

      // 4. Authoritative domain effect (.preserve / .fallback) on new TimelineState revision.
      if !input.model.isViewportRetained,
        let state = input.pageState,
        state.revision != lastHandledEffectRevision
      {
        lastHandledEffectRevision = state.revision
        switch state.effect {
        case .preserve(let domainAnchor):
          if let target = resolveVisualAnchor(for: domainAnchor, input: input) {
            if let pre = preApplyAnchor,
              newItems.contains(pre.itemID),
              oldItems.contains(pre.itemID)
            {
              if pre.itemID.renderingIdentity == target.itemID.renderingIdentity {
                if !pre.itemID.isRowHeader
                  || (abs(target.intraRowOffset) <= 0.5 && pre.intraRowOffset > 0.5)
                  || !input.isDetailPage
                {
                  return .preserveAnchor(anchor: pre, useFraction: false)
                }
              } else if hasUserInteracted {
                return .preserveAnchor(anchor: pre, useFraction: false)
              }
            }
            return .preserveAnchor(anchor: target, useFraction: false)
          }
        case .fallback(let maybeAnchor):
          if let fallback = maybeAnchor,
            let target = resolveVisualAnchor(for: fallback, input: input)
          {
            return .farRestore(anchor: target, useFraction: false)
          }
          return .scrollToTop(animated: false)
        case .none:
          break
        }
      }

      // 5. Layout invalidation (rotation, typography, line height, density, Dynamic Type) preserves
      // reading row/paragraph at its relative fractional position.
      if layoutKeyInvalidated, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor, newItems.contains(anchor.itemID)
      {
        return .preserveAnchor(anchor: anchor, useFraction: true)
      }

      // 6. Structural insertion/removal above current anchor preserves anchor even without domain effect.
      if structureChanged, !pageIdentityChanged, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor,
        let oldIndex = oldItems.firstIndex(of: anchor.itemID),
        let newIndex = newItems.firstIndex(of: anchor.itemID),
        oldIndex != newIndex
      {
        return .preserveAnchor(anchor: anchor, useFraction: false)
      }

      if pageIdentityChanged {
        return .scrollToTop(animated: false)
      }
      return .none
    }

    private func executePositioningAction(
      _ action: PositioningAction, input: TimelineCollectionInput
    ) {
      switch action {
      case .none:
        collectionView.layoutIfNeeded()

      case .scrollToTop(let animated):
        performScrollToTop(animated: animated)

      case .scrollToItem(let itemID, let alignment, let animated):
        restoreStateMachine.cancelActive()
        pendingAnimatedJumpTarget = nil
        pendingFractionalSelfSizeAnchor = nil
        collectionView.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: itemID) else { return }
        let position: UICollectionView.ScrollPosition =
          alignment == .center ? .centeredVertically : .top
        collectionView.scrollToItem(at: indexPath, at: position, animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .scrollToNormalizedOffset(let normalizedY, let animated):
        restoreStateMachine.cancelActive()
        pendingAnimatedJumpTarget = nil
        pendingFractionalSelfSizeAnchor = nil
        collectionView.layoutIfNeeded()
        let targetY = clampedContentOffsetY(forVisibleTop: normalizedY)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .preserveAnchor(let anchor, let useFraction):
        performSynchronousAnchorPreservation(anchor: anchor, useFraction: useFraction)

      case .farRestore(let anchor, let useFraction, let overrideUser):
        performSynchronousFarRestore(
          anchor: anchor, useFraction: useFraction, overrideUser: overrideUser)
      }
    }
  }
#endif

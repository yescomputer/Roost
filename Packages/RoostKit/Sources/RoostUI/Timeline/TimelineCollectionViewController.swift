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
    private var nativePostCellRegistration:
      UICollectionView.CellRegistration<TimelineNativePostCell, TimelineListItemID>!
    var supplementaryRegistration:
      UICollectionView.SupplementaryRegistration<TimelineHostedSupplementaryView>!

    var currentInput: TimelineCollectionInput?
    private var pendingInitialInput: TimelineCollectionInput?
    private var deferredLayoutInput: TimelineCollectionInput?
    var appliedItems: [TimelineListItemID] = []
    var appliedSignatures: [TimelineListItemID: TimelineListItemSignature] = [:]
    var appliedEnvironment: TimelineHostedEnvironment?
    var appliedContents: [TimelineListItemID: TimelineListItemContent] = [:]
    var appliedCellKinds: [TimelineListItemID: TimelineCellKind] = [:]
    var appliedSnapshotVersion: UInt64 = 0
    var environmentGeneration: UInt64 = 1

    var restoreStateMachine = TimelineRestoreStateMachine()
    var paginationTrigger = TimelinePaginationTrigger()
    var scrollPhase: ScrollPhase = .idle
    var shortThreadTrailingInset: CGFloat = 0
    var topStatusInsetHeight: CGFloat = 0
    var bottomStatusInsetHeight: CGFloat = 0
    var bottomFloatingInsetHeight: CGFloat = 0
    var hasRestoredInitialAnchor = false
    var hasRestoredSavedArticleAnchor = false
    /// A place was restored once: until then the page was just opened, afterwards it is a return.
    var hasOpened = false
    /// Where the focused post stood when the reader chose another reply order.
    var replyOrderAnchor: TimelineVisualAnchor?
    var hasUserInteracted = false
    var lastHandledEffectRevision: UInt64 = 0
    var pendingInitialRestore: (anchor: TimelineVisualAnchor, useFraction: Bool)?
    var lastStableVisualAnchor: TimelineVisualAnchor?
    var pendingReappearVisualAnchor: TimelineVisualAnchor?
    var environmentGenerationAtDisappear: UInt64 = 0
    var layoutKeyAtDisappear: TimelineLayoutCacheKey?
    var pendingAnimatedJumpTarget: TimelineListItemID?
    var pendingFractionalSelfSizeAnchor: TimelineVisualAnchor?
    /// Rows whose next height change the reader caused (`noteReaderRowChange`).
    var readerRowChanges: Set<TimelineRowRenderingIdentity> = []
    /// Since when the list has shown no rows (an empty state, the skeleton or nothing).
    var rowlessSince: ContinuousClock.Instant?
    var lastLayoutWidth: CGFloat = 0
    var lastLayoutHeight: CGFloat = 0
    var lastReportedContentHeight: CGFloat = 0
    var lastAdjustedTopInset: CGFloat?
    var lastReportedNormalizedOffset: CGFloat = 0
    // UIKit reports intermediate cells synchronously while applying a diff and restoring
    // its anchor. Only the final visible range may acknowledge new posts.
    var positioningSnapshot = false
    var lastReportedVisibleEntries: [EntryIdentity] = []
    var lastReportedAtTop = true
    var refreshTask: Task<Void, Never>?
    var refreshedDuringDrag = false
    var pullArmed = false
    var traitRegistration: (any UITraitChangeRegistration)?
    var chromeAdapter = TimelineChromeScrollAdapter()
    var lastHandledChromeResetSequence: UInt64 = 0
    var pendingChromeInsetTransition = false
    /// Preserves `visibleTop` across non-chrome top safe-area changes right after restoring a
    /// saved or detached reading position (e.g. navigation bar expanding on category switch) until
    /// the reader starts dragging again or begins a reading-chrome hide/show transition.
    var preservesRestoredVisibleTop = false
    var localSearchAnchorState = TimelineLocalSearchAnchorState()
    var sortAnchorState = TimelineSortAnchorState()
    var appliedSectionControlsToken: AnyHashable?
    var appliedHasStickySectionControls = false
    var lastAppliedPageVisible = true
    var lastConfiguredEmptyStateHeight: CGFloat = 0
    var pendingAnimatedScrollToTop = false
    var detachedNormalizedOffset: CGFloat?
    var detachedVisualAnchor: TimelineVisualAnchor?
    var pendingReattachNormalizedOffset: CGFloat?
    /// A page another kept page replaced stays on screen while SwiftUI fades it out
    /// (`keptPage`), then leaves the window; this is that wait.
    var pendingDetachTask: Task<Void, Never>?
    weak var homeActiveListBridge: HomeActiveListBridge?
    weak var boundRowState: TimelineRowStateStore?
    let inlinePlaybackCoordinator = TimelineInlinePlaybackCoordinator()
    let imagePrefetcher = TimelineImagePrefetcher()
    let translationPrefetcher = TimelineTranslationPrefetcher()
    let galleryZoomRegistry = TimelineGalleryZoomRegistry()
    let actionButtonPool = BoundedPostControlPool()
    var presentedGallery: PresentedGallerySession?
    var dismissedGalleryID: UUID?
    var pendingGalleryPresentationID: UUID?
    var pendingGalleryAfterTransition = false
    var lastResolvedDismissZoom: GalleryTransitionPolicy.DismissSourceResolution?
    private(set) var cellConfigurationCount = 0
    private(set) var selfSizingMeasurementCount = 0
    private(set) var applyInputCount = 0
    private(set) var applyInputShortCircuitCount = 0

    func resetScrollMetricsCounters() {
      cellConfigurationCount = 0
      selfSizingMeasurementCount = 0
      applyInputCount = 0
      applyInputShortCircuitCount = 0
    }

    func recordCellConfiguration() {
      cellConfigurationCount += 1
    }

    func recordSelfSizingMeasurement() {
      selfSizingMeasurementCount += 1
    }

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
      inlinePlaybackCoordinator.stopAll()
      imagePrefetcher.cancelAll()
      translationPrefetcher.cancel()
      galleryZoomRegistry.removeAll()
      actionButtonPool.close()
      endDisplayForAllVisibleCells()
      homeActiveListBridge?.unbindController(self)
      boundRowState?.onItemLayoutStateChanged = nil
      boundRowState?.onReaderContentChanged = nil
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
      // Selection stays off (`shouldSelectItemAt`); it is on so the list tracks presses.
      collectionView.allowsSelection = true
      collectionView.contentInsetAdjustmentBehavior = .automatic
      collectionView.selfSizingInvalidation = .enabledIncludingConstraints
      collectionView.delegate = self
      collectionView.prefetchDataSource = self
      collectionView.isPrefetchingEnabled = true
      collectionView.translatesAutoresizingMaskIntoConstraints = false
      attachCollectionViewToRootView()
      inlinePlaybackCoordinator.viewportProvider = { [weak self] in
        self?.visibleContentRect()
      }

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
      inlinePlaybackCoordinator.requestDeferredEvaluation()
      syncGalleryPresentation()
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
      if let input = currentInput {
        syncInlinePlaybackState(for: input)
      }
      inlinePlaybackCoordinator.requestDeferredEvaluation()
      syncGalleryPresentation()
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      captureDisappearState()
    }

    override func viewWillTransition(
      to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator
    ) {
      super.viewWillTransition(to: size, with: coordinator)
      coordinator.animate(alongsideTransition: nil) { [weak self] _ in
        self?.reconcileVisibleCellsAfterSizeTransition()
      }
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      inlinePlaybackCoordinator.stopAll()
      imagePrefetcher.cancelAll()
      translationPrefetcher.cancel()
      endDisplayForAllVisibleCells()
    }

    func reconfigureStaleVisibleCellsIfNeeded() {
      guard isViewLoaded, currentInput != nil else { return }
      var stale: [TimelineListItemID] = []
      var seen: Set<TimelineListItemID> = []
      for indexPath in collectionView.indexPathsForVisibleItems {
        guard
          let cell = collectionView.cellForItem(at: indexPath),
          isVisibleCellStale(cell),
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
      deferredLayoutInput = nil
      refreshTask?.cancel()
      refreshTask = nil
      pendingDetachTask?.cancel()
      pendingDetachTask = nil
      dismissPresentedGallery(animated: false)
      inlinePlaybackCoordinator.stopAll()
      imagePrefetcher.cancelAll()
      translationPrefetcher.cancel()
      galleryZoomRegistry.removeAll()
      actionButtonPool.close()
      endDisplayForAllVisibleCells()
      homeActiveListBridge?.unbindController(self)
      homeActiveListBridge = nil
      boundRowState?.onItemLayoutStateChanged = nil
      boundRowState?.onReaderContentChanged = nil
      boundRowState = nil
      settleViewportIntoModelForDetachOrTeardown()
      if currentInput?.model.viewportProvider === self {
        currentInput?.model.viewportProvider = nil
      }
      currentInput = nil
      appliedContents.removeAll()
      appliedCellKinds.removeAll()
      appliedSignatures.removeAll()
      appliedItems.removeAll()
      appliedSnapshotVersion = 0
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
    }

    private func configureDataSource() {
      cellRegistration = UICollectionView.CellRegistration<
        TimelineHostedCollectionCell, TimelineListItemID
      > { [weak self] cell, _, itemID in
        self?.configureHostedCell(cell, itemID: itemID)
      }

      nativePostCellRegistration = UICollectionView.CellRegistration<
        TimelineNativePostCell, TimelineListItemID
      > { [weak self] cell, _, itemID in
        self?.configureNativePostCell(cell, itemID: itemID)
      }

      dataSource = UICollectionViewDiffableDataSource<Int, TimelineListItemID>(
        collectionView: collectionView
      ) { [weak self] collectionView, indexPath, itemID in
        guard let self else { return UICollectionViewCell() }
        if self.appliedCellKinds[itemID] == .nativePost {
          return collectionView.dequeueConfiguredReusableCell(
            using: self.nativePostCellRegistration, for: indexPath, item: itemID)
        }
        return collectionView.dequeueConfiguredReusableCell(
          using: self.cellRegistration, for: indexPath, item: itemID)
      }
      configureSupplementaryRegistration()
    }

    func configureHostedCell(_ cell: TimelineHostedCollectionCell, itemID: TimelineListItemID) {
      guard let input = currentInput, let content = appliedContents[itemID] else { return }
      cellConfigurationCount += 1
      cell.metricsController = self

      let visibility: TimelineHostedCellVisibility
      if cell.hostedItemID == itemID, let existing = cell.hostedVisibility {
        visibility = existing
      } else {
        if let previousItemID = cell.hostedItemID {
          inlinePlaybackCoordinator.endDisplay(for: previousItemID)
        }
        cell.hostedVisibility?.endDisplay()
        let created = TimelineHostedCellVisibility()
        cell.hostedVisibility = created
        cell.hostedItemID = itemID
        visibility = created
      }
      cell.onPrepareForReuseItem = { [weak self] oldID in
        self?.inlinePlaybackCoordinator.endDisplay(for: oldID)
      }
      cell.feedbackRestoreObserver = makeHostedFeedbackRestoreObserver(
        content: content, itemID: itemID, input: input)
      if cell.feedbackRestoreObserver != nil {
        cell.setNeedsUpdateProperties()
      }

      let containerWidth = collectionView.bounds.width
      let viewportHeight = fillingViewportHeight()
      if itemID == .emptyState || itemID == .deletedPostDetail {
        lastConfiguredEmptyStateHeight = viewportHeight
      }
      let cellEnvironment = input.environment.withCellContext(
        containerWidth: containerWidth,
        visibility: visibility,
        inlinePlaybackCoordinator: inlinePlaybackCoordinator,
        galleryZoomRegistry: galleryZoomRegistry,
        actionButtonPool: actionButtonPool,
        itemID: itemID)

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
        [
          UITraitPreferredContentSizeCategory.self,
          UITraitLayoutDirection.self,
          UITraitVerticalSizeClass.self,
        ]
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
      // An offset adjustment during prefetch may synchronously flush SwiftUI updates.
      // Applying an inset or a diff here would lay out a cell UIKit hasn't received yet.
      if layout.isInvalidating {
        if deferredLayoutInput == nil {
          Task { @MainActor [weak self] in
            guard let self, let latest = self.deferredLayoutInput else { return }
            self.deferredLayoutInput = nil
            self.applyInput(latest)
          }
        }
        deferredLayoutInput = input
        return
      }
      deferredLayoutInput = nil
      applyInputCount += 1

      let previousInput = currentInput
      let pageIdentityChanged =
        previousInput.map {
          $0.query != input.query || $0.account != input.account
            || $0.renderingID != input.renderingID
        } ?? true

      if pageIdentityChanged {
        replyOrderAnchor = previousInput.flatMap { captureReplyOrderAnchor(from: $0, to: input) }
        settleViewportIntoModelForDetachOrTeardown()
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

      let becameHidden =
        previousInput != nil && !pageIdentityChanged && lastAppliedPageVisible
        && !input.isPageVisible
      let becameVisible =
        previousInput != nil && !pageIdentityChanged && !lastAppliedPageVisible
        && input.isPageVisible
      lastAppliedPageVisible = input.isPageVisible
      if becameHidden {
        handleBecameInactive()
      }

      applyAdditionalSafeAreaInsets(
        topStatus: input.topStatusInsetHeight,
        bottomStatus: input.bottomStatusInsetHeight,
        bottomFloating: input.bottomFloatingInsetHeight)

      // Check global layout cache key (width + typography + line height + density + media size + Dynamic Type).
      let currentKey = makeLayoutCacheKey(for: input)
      let layoutKeyInvalidated = layout.updateLayoutCacheKey(currentKey)

      // Determine whether non-structural environment values changed enough to reconfigure visible cells.
      let envRenderingChanged =
        appliedEnvironment.map { input.environment.renderingDiffers(from: $0) } ?? false
      let envLayoutChanged =
        appliedEnvironment.map { input.environment.layoutHeightDiffers(from: $0) } ?? false
      let envImagePrefetchChanged =
        appliedEnvironment.map { input.environment.imagePrefetchDiffers(from: $0) } ?? false
        || previousInput.map {
          $0.dependencies.mediaEnvironment != input.dependencies.mediaEnvironment
        }
          ?? false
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

      let scrollRequestPending =
        input.scrollRequest.map {
          !restoreStateMachine.hasConsumedRequest($0.sequence)
        } ?? false
      let stickyControlsUnchanged: Bool =
        if input.sectionControlsContent == nil {
          !appliedHasStickySectionControls
        } else {
          appliedHasStickySectionControls
            && input.sectionControlsToken != nil
            && input.sectionControlsToken == appliedSectionControlsToken
        }
      let needsInitialRestore =
        !hasRestoredInitialAnchor && !input.rows.isEmpty
        && (input.cacheState == .fresh || input.cacheState == .stale)
      let needsSavedArticleRestore =
        input.isDetailPage && !hasRestoredSavedArticleAnchor && !hasUserInteracted
        && !restoreStateMachine.isUserInteracting
        && input.articlePositions?.anchor(for: input.account, query: input.query) != nil
      let canShortCircuitSnapshot =
        !pageIdentityChanged
        && previousInput != nil
        && input.snapshotVersion != 0
        && appliedSnapshotVersion == input.snapshotVersion
        && !layoutKeyInvalidated
        && !envRenderingChanged
        && !envLayoutChanged
        && !envImagePrefetchChanged
        && !becameHidden
        && !becameVisible
        && !boundsChangedSinceLastLayout
        && pendingInitialRestore == nil
        && !pendingAnimatedScrollToTop
        && !scrollRequestPending
        && !needsInitialRestore
        && !needsSavedArticleRestore
        && stickyControlsUnchanged
        && input.stickyAfterItemID == layout.stickyAfterItemID
        && input.isLocalSearch == previousInput?.isLocalSearch
        && input.localSearchText == previousInput?.localSearchText
        && input.profilePostSort == previousInput?.profilePostSort
        && input.pageState?.revision == previousInput?.pageState?.revision
        && input.cacheState == previousInput?.cacheState
      if canShortCircuitSnapshot {
        applyInputShortCircuitCount += 1
        if input.environment.translationAhead != previousInput?.environment.translationAhead
          || input.isPageActive != previousInput?.isPageActive
          || input.galleryItem?.id != previousInput?.galleryItem?.id
        {
          updateVisibleCellsAndEntries()
        }
        if input.isPageActive != previousInput?.isPageActive {
          syncInlinePlaybackState(for: input)
        }
        if input.galleryItem?.id != previousInput?.galleryItem?.id
          || presentedGallery != nil || pendingGalleryPresentationID != nil
        {
          syncGalleryPresentation()
        }
        return
      }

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
      measureStickySectionControlsIfNeeded()
      if layoutKeyInvalidated || envLayoutChanged || layoutStructureChanged {
        layout.markNeedsFullRebuild()
      }

      let oldItems = appliedItems
      let oldSet = Set(oldItems)
      let newItems = input.items
      let newSet = Set(newItems)
      let structureChanged = oldItems != newItems

      // Collect items that remain in both snapshots and need reload (cell kind switch) or
      // in-place reconfiguration.
      var newCellKinds: [TimelineListItemID: TimelineCellKind] = [:]
      newCellKinds.reserveCapacity(newItems.count)
      for itemID in newItems {
        newCellKinds[itemID] = cellKind(for: itemID, input: input)
      }

      var toReload: [TimelineListItemID] = []
      var toReconfigure: [TimelineListItemID] = []
      var reconfigureSet: Set<TimelineListItemID> = []
      var interactionOnlyNativeUpdates: [TimelineListItemID] = []
      // A page fading out learns it is hidden once it has left the screen
      // (`detachHiddenCollectionView`), so switching pages reconfigures only the page shown.
      let fadingOut = becameHidden && pendingDetachTask != nil
      let visibleItemIDs: Set<TimelineListItemID> =
        (envRenderingChanged || layoutKeyInvalidated) && !fadingOut
        ? Set(
          collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        )
        : []

      for itemID in newItems where oldSet.contains(itemID) {
        let oldKind = appliedCellKinds[itemID] ?? .hosted
        let newKind = newCellKinds[itemID] ?? .hosted
        if oldKind != newKind {
          toReload.append(itemID)
          layout.invalidateItemHeight(itemID)
          continue
        }
        let signatureChanged = appliedSignatures[itemID] != input.signatures[itemID]
        let forced = itemRequiresForcedReconfigure(itemID, input: input)
        if oldKind == .nativePost, signatureChanged, !forced, !visibleItemIDs.contains(itemID),
          case .row(let oldPayload) = appliedContents[itemID],
          case .row(let newPayload) = input.contents[itemID],
          oldPayload.differsOnlyInPostInteractionState(from: newPayload)
        {
          interactionOnlyNativeUpdates.append(itemID)
          continue
        }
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
      appliedCellKinds = newCellKinds
      appliedSignatures = input.signatures
      appliedItems = newItems
      appliedSnapshotVersion = input.snapshotVersion
      layout.pruneCache(retaining: newSet, preservingOriginalRows: input.isLocalSearch)

      for itemID in interactionOnlyNativeUpdates {
        if let indexPath = dataSource.indexPath(for: itemID),
          let native = collectionView.cellForItem(at: indexPath) as? TimelineNativePostCell,
          case .row(let payload) = appliedContents[itemID]
        {
          native.applyInteractionOnlyPayloadUpdate(payload)
        }
      }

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

      positioningSnapshot = true
      defer { positioningSnapshot = false }
      crossfadeFirstRowsIfNeeded(newItems)
      var readerRemoval: ReaderRemoval?
      if structureChanged, toReload.isEmpty, !pageIdentityChanged,
        case .none = positioningAction
      {
        readerRemoval = prepareReaderRemoval(
          oldItems: oldItems, newItems: newItems, newSet: newSet)
      }
      if structureChanged || !toReload.isEmpty || !toReconfigure.isEmpty {
        var snapshot = NSDiffableDataSourceSnapshot<Int, TimelineListItemID>()
        snapshot.appendSections([0])
        snapshot.appendItems(newItems, toSection: 0)
        if !toReload.isEmpty {
          snapshot.reloadItems(toReload)
        }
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
        syncGalleryPresentation()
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
        if let readerRemoval {
          collectionView.layoutIfNeeded()
          finishReaderRemoval(readerRemoval)
        }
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
      positioningSnapshot = false
      if becameVisible {
        handleBecameActive()
      } else {
        reportViewportMetrics()
        updateVisibleCellsAndEntries()
      }
      syncInlinePlaybackState(for: input)
      reconcileImagePrefetching(
        for: input,
        validItems: newSet,
        invalidateAll: envImagePrefetchChanged || layoutKeyInvalidated)
      recordStableVisualAnchorIfReady()
      let currentContentHeight = collectionView.contentSize.height
      if abs(currentContentHeight - lastReportedContentHeight) > 0.5 {
        lastReportedContentHeight = currentContentHeight
        reportViewportMetrics()
      }
      inlinePlaybackCoordinator.requestDeferredEvaluation()
      syncGalleryPresentation()
    }
  }
#endif

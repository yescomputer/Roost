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
    var topStatusInsetHeight: CGFloat = 0
    var hasRestoredInitialAnchor = false
    var lastHandledEffectRevision: UInt64 = 0
    var pendingInitialRestore: (targetID: TimelineListItemID, intraRowOffset: CGFloat)?
    var lastLayoutWidth: CGFloat = 0
    var lastLayoutHeight: CGFloat = 0
    var lastReportedContentHeight: CGFloat = 0
    var lastAdjustedTopInset: CGFloat?
    var lastReportedNormalizedOffset: CGFloat = 0
    var lastReportedVisibleEntries: [EntryIdentity] = []
    var lastReportedAtTop = true
    var refreshTask: Task<Void, Never>?
    var traitRegistration: (any UITraitChangeRegistration)?

    /// Cell-local Article block frames cached so shifting `focalCell.frame.minY` (e.g. when
    /// ancestors arrive above the focal post) immediately re-reports updated content-space frames.
    var articleBlockFramesInCell: [ArticleBlockKey: CGRect] = [:]
    var articleBeginningInCell: (scope: ArticleScrollScope, articleID: String, y: CGFloat)?
    var lastReportedFocalOriginY: CGFloat?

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
      collectionView.accessibilityIdentifier = "timeline-page"
      collectionView.delegate = self
      collectionView.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(collectionView)
      NSLayoutConstraint.activate([
        collectionView.topAnchor.constraint(equalTo: view.topAnchor),
        collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      ])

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
      preserveVisibleTopAcrossTopInsetChangeIfNeeded()
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      let width = collectionView.bounds.width
      let height = collectionView.bounds.height
      guard width > 0, height > 0 else { return }

      preserveVisibleTopAcrossTopInsetChangeIfNeeded()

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
          targetID: pending.targetID, intraRowOffset: pending.intraRowOffset)
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: isFocalItem(pending.targetID) ? pending.intraRowOffset : nil)
        reportViewportMetrics()
        updateVisibleCellsAndEntries()
      }

      syncFocalArticleOriginIfNeeded()
      let currentContentHeight = collectionView.contentSize.height
      if abs(currentContentHeight - lastReportedContentHeight) > 0.5 {
        lastReportedContentHeight = currentContentHeight
        reportViewportMetrics()
      }
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      reconfigureStaleVisibleCellsIfNeeded()
    }

    override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      reconfigureStaleVisibleCellsIfNeeded()
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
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
      guard !valid.isEmpty else { return }
      snapshot.reconfigureItems(valid)
      dataSource.apply(snapshot, animatingDifferences: false)
      collectionView.layoutIfNeeded()
    }

    func tearDown() {
      refreshTask?.cancel()
      refreshTask = nil
      endDisplayForAllVisibleCells()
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
        guard let self else { return nil }
        switch itemID {
        case .emptyState, .deletedPostDetail:
          return max(200, self.visibleViewportHeight())
        case .inlineLoading, .publishedReplyNotice:
          return 56
        case .inlineRetry, .detailEmptyReplies:
          return 120
        case .appendContinuation, .laterWindow:
          return 64
        case .row:
          return nil
        }
      }
      layout.onDidSelfSizeItem = { [weak self] itemID, _, _ in
        self?.handleItemDidSelfSize(itemID)
      }
    }

    private func configureDataSource() {
      cellRegistration = UICollectionView.CellRegistration<
        TimelineHostedCollectionCell, TimelineListItemID
      > { [weak self] cell, _, itemID in
        guard let self, let input = self.currentInput,
          let content = self.appliedContents[itemID]
        else { return }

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

        let containerWidth = self.collectionView.bounds.width
        let cellEnvironment = input.environment.withCellContext(
          containerWidth: containerWidth, visibility: visibility)

        cell.contentConfiguration = UIHostingConfiguration {
          TimelineHostedItemRootView(
            itemID: itemID,
            content: content,
            dependencies: input.dependencies,
            environment: cellEnvironment
          )
        }
        .margins(.all, 0)
        cell.configuredEnvironmentGeneration = self.environmentGeneration
        cell.backgroundColor = .clear
      }

      dataSource = UICollectionViewDiffableDataSource<Int, TimelineListItemID>(
        collectionView: collectionView
      ) { [weak self] collectionView, indexPath, itemID in
        guard let self else { return UICollectionViewCell() }
        return collectionView.dequeueConfiguredReusableCell(
          using: self.cellRegistration, for: indexPath, item: itemID)
      }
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

      applyTopStatusInsetHeight(input.topStatusInsetHeight)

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
      let preApplyAnchor =
        pageIdentityChanged ? nil : captureCurrentVisualAnchor()

      // Sync per-row content versions so modified rows invalidate only their own cached heights.
      _ = layout.syncContentVersions(input.rowVersions)
      if layoutKeyInvalidated || envLayoutChanged {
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
        if signatureChanged || visibleItemIDs.contains(itemID) {
          if reconfigureSet.insert(itemID).inserted {
            toReconfigure.append(itemID)
          }
          if signatureChanged {
            layout.invalidateItemHeight(itemID)
          }
        }
      }

      appliedContents = input.contents
      appliedSignatures = input.signatures
      appliedItems = newItems
      layout.pruneCache(retaining: newSet)

      // Decide positioning action before applying the snapshot.
      let positioningAction = resolvePositioningAction(
        input: input,
        pageIdentityChanged: pageIdentityChanged,
        structureChanged: structureChanged,
        layoutKeyInvalidated: layoutKeyInvalidated || envLayoutChanged,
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

      guard collectionView.bounds.width > 0, collectionView.bounds.height > 0 else {
        switch positioningAction {
        case .farRestore(let targetID, let intra), .preserveAnchor(let targetID, let intra):
          pendingInitialRestore = (targetID, intra)
        default:
          break
        }
        return
      }

      if layoutKeyInvalidated || envLayoutChanged {
        layout.suppressesAboveTopCompensation = true
        defer { layout.suppressesAboveTopCompensation = false }
        executePositioningAction(positioningAction, input: input)
      } else {
        executePositioningAction(positioningAction, input: input)
      }
      updateShortThreadTrailingInsetIfNeeded(
        explicitFocalIntraRowOffset: explicitFocalOffset(from: positioningAction))
      reportViewportMetrics()
      updateVisibleCellsAndEntries()
      syncFocalArticleOriginIfNeeded()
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
      case preserveAnchor(targetID: TimelineListItemID, intraRowOffset: CGFloat)
      case farRestore(targetID: TimelineListItemID, intraRowOffset: CGFloat)
    }

    private func explicitFocalOffset(from action: PositioningAction) -> CGFloat? {
      switch action {
      case .preserveAnchor(let id, let intra), .farRestore(let id, let intra):
        return isFocalItem(id) ? intra : nil
      default:
        return nil
      }
    }

    private func resolvePositioningAction(
      input: TimelineCollectionInput,
      pageIdentityChanged: Bool,
      structureChanged: Bool,
      layoutKeyInvalidated: Bool,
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
          if let target = resolveItemID(for: anchor, input: input) {
            return .farRestore(targetID: target.id, intraRowOffset: target.offset)
          }
          return .none
        }
      }

      // 2. Defer to active mid-article paragraph restore so row preservation never fights it.
      if input.hasPendingArticleRestore() {
        return .none
      }

      // 3. First display of loaded rows: restore saved viewport anchor before first on-screen frame.
      if !hasRestoredInitialAnchor, !input.rows.isEmpty,
        input.cacheState == .fresh || input.cacheState == .stale
      {
        hasRestoredInitialAnchor = true
        if let rev = input.pageState?.revision {
          lastHandledEffectRevision = rev
        }
        if let saved = input.pageState?.viewport,
          let projected = input.model.projectedAnchor(saved)
        {
          if let target = resolveItemID(for: projected, input: input) {
            var intra = target.offset
            if let pre = preApplyAnchor, pre.itemID == target.id, abs(intra) <= 0.5,
              pre.intraRowOffset > 0.5
            {
              intra = pre.intraRowOffset
            }
            if projected.entryID == input.rows.first?.id.entryID, intra <= 0 {
              return .scrollToTop(animated: false)
            }
            if let pre = preApplyAnchor, pre.itemID == target.id {
              return .preserveAnchor(targetID: target.id, intraRowOffset: intra)
            }
            return .farRestore(targetID: target.id, intraRowOffset: intra)
          }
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
          if let target = resolveItemID(for: domainAnchor, input: input) {
            var intra = target.offset
            // Preheated focal post scrolled before authoritative thread rows arrived:
            // preserve the live intra-row pixel offset captured directly from the focal cell.
            if let pre = preApplyAnchor, pre.itemID == target.id, abs(intra) <= 0.5,
              pre.intraRowOffset > 0.5
            {
              intra = pre.intraRowOffset
            }
            return .preserveAnchor(targetID: target.id, intraRowOffset: intra)
          }
        case .fallback(let maybeAnchor):
          if let fallback = maybeAnchor, let target = resolveItemID(for: fallback, input: input) {
            return .farRestore(targetID: target.id, intraRowOffset: target.offset)
          }
          return .scrollToTop(animated: false)
        case .none:
          break
        }
      }

      // 5. Layout invalidation (rotation, typography, density, Dynamic Type) preserves reading row.
      if layoutKeyInvalidated, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor, newItems.contains(anchor.itemID)
      {
        return .preserveAnchor(targetID: anchor.itemID, intraRowOffset: anchor.intraRowOffset)
      }

      // 6. Structural insertion/removal above current anchor preserves anchor even without domain effect.
      if structureChanged, !pageIdentityChanged, !restoreStateMachine.isUserInteracting,
        let anchor = preApplyAnchor,
        let oldIndex = oldItems.firstIndex(of: anchor.itemID),
        let newIndex = newItems.firstIndex(of: anchor.itemID),
        oldIndex != newIndex
      {
        return .preserveAnchor(targetID: anchor.itemID, intraRowOffset: anchor.intraRowOffset)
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
        restoreStateMachine.cancelActive()
        collectionView.layoutIfNeeded()
        let topOffset = CGPoint(x: 0, y: -collectionView.adjustedContentInset.top)
        if abs(collectionView.contentOffset.y - topOffset.y) > 0.5 {
          collectionView.setContentOffset(topOffset, animated: animated)
          if !animated { collectionView.layoutIfNeeded() }
        }

      case .scrollToItem(let itemID, let alignment, let animated):
        restoreStateMachine.cancelActive()
        collectionView.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: itemID) else { return }
        let position: UICollectionView.ScrollPosition =
          alignment == .center ? .centeredVertically : .top
        collectionView.scrollToItem(at: indexPath, at: position, animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .scrollToNormalizedOffset(let normalizedY, let animated):
        restoreStateMachine.cancelActive()
        collectionView.layoutIfNeeded()
        let targetY = clampedContentOffsetY(forVisibleTop: normalizedY)
        collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: animated)
        if !animated { collectionView.layoutIfNeeded() }

      case .preserveAnchor(let targetID, let intraRowOffset):
        performSynchronousAnchorPreservation(targetID: targetID, intraRowOffset: intraRowOffset)

      case .farRestore(let targetID, let intraRowOffset):
        performSynchronousFarRestore(targetID: targetID, intraRowOffset: intraRowOffset)
      }
    }

    /// Synchronous same-turn anchor preservation (apply -> layout -> trailing inset -> offset -> converge).
    func performSynchronousAnchorPreservation(
      targetID: TimelineListItemID, intraRowOffset: CGFloat
    ) {
      guard
        let token = restoreStateMachine.beginRestore(
          targetID: targetID, intraRowOffset: intraRowOffset)
      else {
        collectionView.layoutIfNeeded()
        return
      }
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      collectionView.layoutIfNeeded()
      for _ in 0..<4 {
        guard restoreStateMachine.canApply(token: token) else { return }
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: isFocalItem(targetID) ? intraRowOffset : nil)
        guard let frame = layout.frame(for: targetID) else {
          restoreStateMachine.markCompleted(token: token)
          return
        }
        let targetY = clampedContentOffsetY(forVisibleTop: frame.minY + intraRowOffset)
        let error = abs(collectionView.contentOffset.y - targetY)
        switch restoreStateMachine.evaluatePass(token: token, error: error) {
        case .reached, .stop:
          return
        case .apply:
          collectionView.setContentOffset(CGPoint(x: 0, y: targetY), animated: false)
          collectionView.layoutIfNeeded()
        }
      }
      restoreStateMachine.markCompleted(token: token)
    }

    /// Synchronous far-anchor restore (scrollToItem -> layout -> bounded offset convergence)
    /// used on initial display or gallery/fallback restore so no top-frame flash occurs.
    func performSynchronousFarRestore(
      targetID: TimelineListItemID, intraRowOffset: CGFloat
    ) {
      guard let indexPath = dataSource.indexPath(for: targetID) else {
        collectionView.layoutIfNeeded()
        return
      }
      guard
        let token = restoreStateMachine.beginRestore(
          targetID: targetID, intraRowOffset: intraRowOffset)
      else {
        collectionView.layoutIfNeeded()
        return
      }
      layout.suppressesAboveTopCompensation = true
      defer { layout.suppressesAboveTopCompensation = false }

      collectionView.layoutIfNeeded()
      collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
      collectionView.layoutIfNeeded()

      for _ in 0..<TimelineRestoreStateMachine.defaultMaxPasses {
        guard restoreStateMachine.canApply(token: token) else { return }
        updateShortThreadTrailingInsetIfNeeded(
          explicitFocalIntraRowOffset: isFocalItem(targetID) ? intraRowOffset : nil)
        guard let frame = layout.frame(for: targetID) else {
          restoreStateMachine.markCompleted(token: token)
          return
        }
        let targetY = clampedContentOffsetY(forVisibleTop: frame.minY + intraRowOffset)
        let error = abs(collectionView.contentOffset.y - targetY)
        switch restoreStateMachine.evaluatePass(token: token, error: error) {
        case .reached:
          // One verification layout pass in case newly materialized cells shifted height.
          collectionView.layoutIfNeeded()
          if let verified = layout.frame(for: targetID) {
            let verifiedY = clampedContentOffsetY(forVisibleTop: verified.minY + intraRowOffset)
            if abs(collectionView.contentOffset.y - verifiedY) > 0.5 {
              collectionView.setContentOffset(CGPoint(x: 0, y: verifiedY), animated: false)
              collectionView.layoutIfNeeded()
            }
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

    // MARK: - Helpers

    func resetStateForNewPage() {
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
      lastHandledEffectRevision = 0
      pendingInitialRestore = nil
      appliedItems = []
      appliedSignatures = [:]
      appliedContents = [:]
      lastReportedVisibleEntries = []
      articleBlockFramesInCell = [:]
      articleBeginningInCell = nil
      lastReportedFocalOriginY = nil
      lastReportedContentHeight = 0
      lastAdjustedTopInset = nil
      lastReportedNormalizedOffset = 0
    }

    func resolveItemID(
      for anchor: ViewportAnchor, input: TimelineCollectionInput
    ) -> (id: TimelineListItemID, offset: CGFloat)? {
      let projected = input.model.projectedAnchor(anchor) ?? anchor
      let entry = EntryIdentity(query: input.query, entryID: projected.entryID)
      let renderID = input.model.renderingIdentity(for: entry)
      let itemID = TimelineListItemID.row(renderID)
      guard appliedItems.contains(itemID) || input.items.contains(itemID) else { return nil }
      let offset = projected.offset.isFinite ? CGFloat(projected.offset) : 0
      return (itemID, offset)
    }

    func isFocalItem(_ itemID: TimelineListItemID) -> Bool {
      guard let input = currentInput, input.isDetailPage else { return false }
      return itemID == .row(.focal(input.query, input.account))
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
        dynamicType: dynamicType)
    }

    func visibleViewportHeight() -> CGFloat {
      let baseBottom = max(0, collectionView.adjustedContentInset.bottom - shortThreadTrailingInset)
      return max(
        0, collectionView.bounds.height - collectionView.adjustedContentInset.top - baseBottom)
    }

    func clampedContentOffsetY(forVisibleTop visibleTop: CGFloat) -> CGFloat {
      TimelineAnchorCalculator.targetContentOffsetY(
        itemMinY: visibleTop,
        intraRowOffset: 0,
        adjustedTopInset: collectionView.adjustedContentInset.top,
        adjustedBottomInset: collectionView.adjustedContentInset.bottom,
        contentHeight: collectionView.contentSize.height,
        boundsHeight: collectionView.bounds.height)
    }

    func captureCurrentVisualAnchor() -> TimelineVisualAnchor? {
      guard !appliedItems.isEmpty, layout.engine.count == appliedItems.count else { return nil }
      let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      return TimelineAnchorCalculator.captureAnchor(
        items: appliedItems,
        frames: layout.engine.frames,
        visibleTop: visibleTop,
        preferRowsOnly: true)
    }

    func currentViewportAnchor(for renderingID: UUID) -> ViewportAnchor? {
      guard let input = currentInput, input.renderingID == renderingID else { return nil }
      guard let visual = captureCurrentVisualAnchor(),
        let renderID = visual.itemID.renderingIdentity,
        let entry = input.model.entryIdentity(for: renderID)
      else { return nil }
      return ViewportAnchor(entryID: entry.entryID, offset: Double(visual.intraRowOffset))
    }
  }
#endif

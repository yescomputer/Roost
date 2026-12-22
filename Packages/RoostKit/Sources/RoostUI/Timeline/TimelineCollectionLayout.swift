#if canImport(UIKit)
  import CoreGraphics
  import UIKit

  final class TimelineCollectionInvalidationContext: UICollectionViewLayoutInvalidationContext {
    var incrementalSelfSizingUpdate = false
    var stickyPositionUpdateOnly = false
  }

  /// Mixed full-width + 3-column media grid custom `UICollectionViewLayout` with per-item
  /// identity height caching, single sticky section-controls supplementary view, incremental
  /// suffix frame updates on self-sizing, binary-searched element queries, and above-top
  /// `contentOffsetAdjustment` compensation so visible rows stay stationary.
  @MainActor
  final class TimelineCollectionLayout: UICollectionViewLayout {
    static let sectionControlsElementKind = "timeline-section-controls"
    static let sectionControlsIndexPath = IndexPath(item: 0, section: 0)

    var itemIDForIndexPath: ((IndexPath) -> TimelineListItemID?)?
    var estimatedHeightOverride: ((TimelineListItemID) -> CGFloat?)?
    var onDidSelfSizeItem: ((TimelineListItemID, CGRect, CGRect) -> Void)?
    var onStickyPinnedChanged: ((Bool) -> Void)?

    /// Set true while the controller is applying an explicit synchronous anchor restore so
    /// above-top self-sizing does not fight the explicit offset calculation.
    var suppressesAboveTopCompensation = false

    private(set) var heightCache = TimelineHeightCache(defaultEstimatedHeight: 140)
    private(set) var engine = TimelineColumnLayoutEngine()
    private var needsFullRebuild = true

    private(set) var itemModes: [TimelineListItemID: TimelineListItemLayoutMode] = [:]
    private(set) var hasStickySectionControls = false
    private(set) var stickyAfterItemID: TimelineListItemID?
    private(set) var stickyMeasuredHeight: CGFloat?
    private(set) var lastAppliedStickyTopInset: CGFloat = 0

    override class var invalidationContextClass: AnyClass {
      TimelineCollectionInvalidationContext.self
    }

    override var collectionViewContentSize: CGSize {
      guard let cv = collectionView else { return .zero }
      return CGSize(width: max(0, cv.bounds.width), height: engine.contentHeight)
    }

    @discardableResult
    func updateLayoutCacheKey(_ key: TimelineLayoutCacheKey) -> Bool {
      let invalidated = heightCache.updateLayoutKey(key)
      if invalidated {
        stickyMeasuredHeight = nil
        needsFullRebuild = true
      }
      return invalidated
    }

    @discardableResult
    func updateStructureConfiguration(
      modes: [TimelineListItemID: TimelineListItemLayoutMode],
      hasStickySectionControls: Bool,
      stickyAfterItemID: TimelineListItemID?
    ) -> Bool {
      let changed =
        self.itemModes != modes
        || self.hasStickySectionControls != hasStickySectionControls
        || self.stickyAfterItemID != stickyAfterItemID
      if changed {
        self.itemModes = modes
        self.hasStickySectionControls = hasStickySectionControls
        self.stickyAfterItemID = stickyAfterItemID
        if !hasStickySectionControls {
          stickyMeasuredHeight = nil
        }
        needsFullRebuild = true
      }
      return changed
    }

    /// The section controls' height as the next rebuild places them. Item estimates are resolved
    /// before that rebuild, while `engine.stickyHeight` still holds the previous value.
    var plannedStickyHeight: CGFloat { stickyMeasuredHeight ?? 56 }

    func invalidateStickyMeasuredHeight() {
      stickyMeasuredHeight = nil
    }

    /// The height measured before the rows are laid out; the coming rebuild places them by it.
    func seedStickyHeight(_ height: CGFloat) {
      guard hasStickySectionControls, height.isFinite, height > 0 else { return }
      stickyMeasuredHeight = ceil(height)
      needsFullRebuild = true
    }

    @discardableResult
    func applyMeasuredStickyHeight(_ height: CGFloat) -> CGFloat {
      guard hasStickySectionControls, height.isFinite, height > 0 else { return 0 }
      let ceiled = ceil(height)
      stickyMeasuredHeight = ceiled
      let delta = engine.updateStickyHeight(ceiled)
      if abs(delta) > 0.5 {
        let context = TimelineCollectionInvalidationContext()
        context.incrementalSelfSizingUpdate = true
        context.contentSizeAdjustment = CGSize(width: 0, height: delta)
        invalidateLayout(with: context)
      }
      return delta
    }

    func invalidateStickySupplementaryPosition() {
      guard hasStickySectionControls, let cv = collectionView, cv.numberOfSections > 0 else {
        return
      }
      lastAppliedStickyTopInset = cv.adjustedContentInset.top
      let context = TimelineCollectionInvalidationContext()
      context.stickyPositionUpdateOnly = true
      context.invalidateSupplementaryElements(
        ofKind: Self.sectionControlsElementKind, at: [Self.sectionControlsIndexPath])
      invalidateLayout(with: context)
    }

    @discardableResult
    func syncContentVersions(_ versions: [TimelineListItemID: UUID]) -> Set<TimelineListItemID> {
      heightCache.syncContentVersions(versions)
    }

    func invalidateItemHeight(_ id: TimelineListItemID) {
      _ = heightCache.invalidateItem(id)
    }

    @discardableResult
    func recordDirectlyMeasuredHeight(
      _ height: CGFloat, for itemID: TimelineListItemID, at indexPath: IndexPath
    ) -> Bool {
      guard height.isFinite, height > 0 else { return false }
      let ceiled = max(1, ceil(height))
      let result = heightCache.recordMeasured(ceiled, for: itemID)
      guard indexPath.item < engine.count else { return false }
      let oldFrame = engine.frame(at: indexPath.item)
      let delta = engine.updateHeight(at: indexPath.item, height: ceiled)
      return result.changed || abs(delta) > 0.5
        || (oldFrame.map { abs($0.height - ceiled) > 0.5 } ?? false)
    }

    func pruneCache(
      retaining ids: Set<TimelineListItemID>, preservingOriginalRows: Bool = false
    ) {
      heightCache.prune(retaining: ids, preservingOriginalRows: preservingOriginalRows)
    }

    func resetCache() {
      heightCache.resetAll()
      itemModes = [:]
      hasStickySectionControls = false
      stickyAfterItemID = nil
      stickyMeasuredHeight = nil
      lastAppliedStickyTopInset = 0
      needsFullRebuild = true
    }

    func frame(for id: TimelineListItemID) -> CGRect? {
      engine.frame(for: id)
    }

    func stickyDisplayFrame() -> CGRect? {
      guard hasStickySectionControls, engine.hasStickySectionControls, let cv = collectionView
      else {
        return nil
      }
      let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
      let displayY = TimelineStickySectionPolicy.displayY(
        naturalY: engine.stickyNaturalY, visibleTop: visibleTop)
      return CGRect(x: 0, y: displayY, width: engine.width, height: engine.stickyHeight)
    }

    func isStickyPinned() -> Bool {
      guard hasStickySectionControls, engine.hasStickySectionControls, let cv = collectionView
      else {
        return false
      }
      let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
      return TimelineStickySectionPolicy.isPinned(
        naturalY: engine.stickyNaturalY, visibleTop: visibleTop)
    }

    func stickyPinnedOverlayHeight() -> CGFloat {
      guard hasStickySectionControls, engine.hasStickySectionControls, let cv = collectionView
      else {
        return 0
      }
      let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
      return TimelineStickySectionPolicy.pinnedOverlayHeight(
        naturalY: engine.stickyNaturalY, stickyHeight: engine.stickyHeight, visibleTop: visibleTop)
    }

    func markNeedsFullRebuild() {
      needsFullRebuild = true
    }

    private(set) var isInvalidating = false

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
      let nested = isInvalidating
      isInvalidating = true
      defer { isInvalidating = nested }
      super.invalidateLayout(with: context)
      if let custom = context as? TimelineCollectionInvalidationContext,
        custom.incrementalSelfSizingUpdate || custom.stickyPositionUpdateOnly,
        !context.invalidateEverything,
        !context.invalidateDataSourceCounts
      {
        return
      }
      needsFullRebuild = true
    }

    override func prepare() {
      super.prepare()
      guard let cv = collectionView, cv.numberOfSections > 0 else {
        engine.rebuild(items: [], width: 1) { _ in 140 }
        needsFullRebuild = false
        return
      }
      let width = max(1, cv.bounds.width)
      let count = cv.numberOfItems(inSection: 0)
      if !needsFullRebuild, abs(engine.width - width) <= 0.5, engine.count == count {
        return
      }
      var ids: [TimelineListItemID] = []
      var resolvedModes: [TimelineListItemLayoutMode] = []
      ids.reserveCapacity(count)
      resolvedModes.reserveCapacity(count)
      var stickyAnchorIndex: Int?
      for item in 0..<count {
        let indexPath = IndexPath(item: item, section: 0)
        guard let id = itemIDForIndexPath?(indexPath) else { continue }
        if hasStickySectionControls, id == stickyAfterItemID {
          stickyAnchorIndex = ids.count
        }
        ids.append(id)
        resolvedModes.append(itemModes[id] ?? .fullWidth)
      }

      let placement: TimelineStickyPlacement
      if !hasStickySectionControls {
        placement = .none
      } else if let stickyAnchorIndex {
        placement = .afterItem(stickyAnchorIndex)
      } else {
        placement = .atTop
      }

      // Estimates come from the controller, which reads this layout; resolve them before the
      // mutating rebuild so no callback runs while `engine` is being written.
      var heights: [TimelineListItemID: CGFloat] = [:]
      heights.reserveCapacity(ids.count)
      for id in ids {
        heights[id] = heightCache.height(for: id, overrideEstimate: estimatedHeightOverride?(id))
      }
      engine.rebuild(
        items: ids,
        modes: resolvedModes,
        width: width,
        gridMetrics: .mediaGrid,
        stickyPlacement: placement,
        stickyHeight: plannedStickyHeight
      ) { [defaultHeight = heightCache.defaultEstimatedHeight] id in
        heights[id] ?? defaultHeight
      }
      lastAppliedStickyTopInset = cv.adjustedContentInset.top
      needsFullRebuild = false
    }

    override func layoutAttributesForElements(in rect: CGRect)
      -> [UICollectionViewLayoutAttributes]?
    {
      let range = engine.visibleIndexRange(in: rect)
      var attributes: [UICollectionViewLayoutAttributes] = []
      attributes.reserveCapacity(range.count + (hasStickySectionControls ? 1 : 0))
      for index in range {
        guard let frame = engine.frame(at: index) else { continue }
        let attrs = UICollectionViewLayoutAttributes(
          forCellWith: IndexPath(item: index, section: 0))
        attrs.frame = frame
        attrs.zIndex = 0
        attributes.append(attrs)
      }
      if let sticky = layoutAttributesForSupplementaryView(
        ofKind: Self.sectionControlsElementKind, at: Self.sectionControlsIndexPath),
        sticky.frame.intersects(rect)
      {
        attributes.append(sticky)
      }
      return attributes
    }

    override func layoutAttributesForItem(at indexPath: IndexPath)
      -> UICollectionViewLayoutAttributes?
    {
      guard indexPath.section == 0, let frame = engine.frame(at: indexPath.item) else {
        return nil
      }
      let attrs = UICollectionViewLayoutAttributes(forCellWith: indexPath)
      attrs.frame = frame
      attrs.zIndex = 0
      return attrs
    }

    override func layoutAttributesForSupplementaryView(
      ofKind elementKind: String, at indexPath: IndexPath
    ) -> UICollectionViewLayoutAttributes? {
      guard elementKind == Self.sectionControlsElementKind,
        indexPath == Self.sectionControlsIndexPath,
        hasStickySectionControls,
        engine.hasStickySectionControls,
        let cv = collectionView,
        cv.numberOfSections > 0
      else { return nil }
      let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
      lastAppliedStickyTopInset = cv.adjustedContentInset.top
      let displayY = TimelineStickySectionPolicy.displayY(
        naturalY: engine.stickyNaturalY, visibleTop: visibleTop)
      let pinned = TimelineStickySectionPolicy.isPinned(
        naturalY: engine.stickyNaturalY, visibleTop: visibleTop)
      onStickyPinnedChanged?(pinned)

      let attrs = UICollectionViewLayoutAttributes(
        forSupplementaryViewOfKind: elementKind, with: indexPath)
      attrs.frame = CGRect(x: 0, y: displayY, width: engine.width, height: engine.stickyHeight)
      attrs.zIndex = 20
      return attrs
    }

    override func shouldInvalidateLayout(
      forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
      withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
      guard preferredAttributes.size.height.isFinite, preferredAttributes.size.height > 0 else {
        return false
      }
      if originalAttributes.representedElementCategory == .supplementaryView {
        guard originalAttributes.representedElementKind == Self.sectionControlsElementKind else {
          return false
        }
        return abs(preferredAttributes.size.height - originalAttributes.size.height) > 0.5
      }
      if engine.mode(at: originalAttributes.indexPath.item) == .gridTile {
        return false
      }
      let changed = abs(preferredAttributes.size.height - originalAttributes.size.height) > 0.5
      if !changed,
        let itemID = itemIDForIndexPath?(originalAttributes.indexPath),
        !heightCache.isMeasured(itemID)
      {
        _ = heightCache.recordMeasured(max(1, ceil(preferredAttributes.size.height)), for: itemID)
      }
      return changed
    }

    override func invalidationContext(
      forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
      withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
      let context = super.invalidationContext(
        forPreferredLayoutAttributes: preferredAttributes,
        withOriginalAttributes: originalAttributes)
      let newHeight = max(1, ceil(preferredAttributes.size.height))

      if originalAttributes.representedElementCategory == .supplementaryView,
        originalAttributes.representedElementKind == Self.sectionControlsElementKind
      {
        stickyMeasuredHeight = newHeight
        let delta = engine.updateStickyHeight(newHeight)
        context.contentSizeAdjustment = CGSize(width: 0, height: delta)
        if let custom = context as? TimelineCollectionInvalidationContext {
          custom.incrementalSelfSizingUpdate = true
        }
        return context
      }

      let indexPath = originalAttributes.indexPath
      let itemID = itemIDForIndexPath?(indexPath)
      let wasPreviouslyMeasured = itemID.map { heightCache.isMeasured($0) } ?? false
      fillHeightChange(
        context, height: newHeight, itemID: itemID, at: indexPath,
        fallbackFrame: originalAttributes.frame, wasPreviouslyMeasured: wasPreviouslyMeasured)
      return context
    }

    /// A visible row whose height changed in place, measured by the controller rather than by a
    /// self-sizing pass: recorded and shifted exactly as self-sizing does. The returned context
    /// is not applied yet, so the caller can apply it inside an animation; `nil` when nothing
    /// moved.
    func heightChangeContext(
      _ height: CGFloat, for itemID: TimelineListItemID, at indexPath: IndexPath
    ) -> (context: TimelineCollectionInvalidationContext, compensatesOffset: Bool)? {
      guard height.isFinite, height > 0, indexPath.item < engine.count,
        let oldFrame = engine.frame(at: indexPath.item),
        abs(max(1, ceil(height)) - oldFrame.height) > 0.5
      else { return nil }
      let context = TimelineCollectionInvalidationContext()
      fillHeightChange(
        context, height: max(1, ceil(height)), itemID: itemID, at: indexPath,
        fallbackFrame: oldFrame, wasPreviouslyMeasured: true)
      return (context, abs(context.contentOffsetAdjustment.y) > 0.5)
    }

    /// Records `height`, shifts only frames strictly below `indexPath.item` (`O(n - item)`) and,
    /// for a row above the visible top, adjusts the offset so what is on screen stays put.
    private func fillHeightChange(
      _ context: UICollectionViewLayoutInvalidationContext,
      height newHeight: CGFloat,
      itemID: TimelineListItemID?,
      at indexPath: IndexPath,
      fallbackFrame: CGRect,
      wasPreviouslyMeasured: Bool
    ) {
      let oldFrame = engine.frame(at: indexPath.item) ?? fallbackFrame
      if let itemID {
        _ = heightCache.recordMeasured(newHeight, for: itemID)
      }

      let delta = engine.updateHeight(at: indexPath.item, height: newHeight)
      context.contentSizeAdjustment = CGSize(width: 0, height: delta)

      if let custom = context as? TimelineCollectionInvalidationContext {
        custom.incrementalSelfSizingUpdate = true
      }

      if !suppressesAboveTopCompensation, abs(delta) > 0.5, let cv = collectionView {
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let viewportHeight = max(
          0, cv.bounds.height - cv.adjustedContentInset.top - cv.adjustedContentInset.bottom)
        if TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
          originalFrame: oldFrame,
          visibleTop: visibleTop,
          wasPreviouslyMeasured: wasPreviouslyMeasured,
          viewportHeight: viewportHeight > 0 ? viewportHeight : nil)
        {
          context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
        }
      }

      if let itemID, let newFrame = engine.frame(at: indexPath.item) {
        onDidSelfSizeItem?(itemID, oldFrame, newFrame)
      }
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
      guard let cv = collectionView else { return false }
      if abs(cv.bounds.width - newBounds.width) > 0.5 { return true }
      if hasStickySectionControls, cv.numberOfSections > 0 {
        if abs(cv.bounds.origin.y - newBounds.origin.y) > 0.001 { return true }
        if abs(cv.adjustedContentInset.top - lastAppliedStickyTopInset) > 0.001 { return true }
      }
      return false
    }

    override func invalidationContext(forBoundsChange newBounds: CGRect)
      -> UICollectionViewLayoutInvalidationContext
    {
      let context = super.invalidationContext(forBoundsChange: newBounds)
      guard let cv = collectionView, abs(cv.bounds.width - newBounds.width) <= 0.5,
        hasStickySectionControls, cv.numberOfSections > 0
      else {
        return context
      }
      if let custom = context as? TimelineCollectionInvalidationContext {
        custom.stickyPositionUpdateOnly = true
      }
      context.invalidateSupplementaryElements(
        ofKind: Self.sectionControlsElementKind, at: [Self.sectionControlsIndexPath])
      return context
    }
  }
#endif

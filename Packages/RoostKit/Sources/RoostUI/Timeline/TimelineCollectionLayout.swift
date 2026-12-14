#if canImport(UIKit)
  import CoreGraphics
  import UIKit

  final class TimelineCollectionInvalidationContext: UICollectionViewLayoutInvalidationContext {
    var incrementalSelfSizingUpdate = false
  }

  /// Single-column custom `UICollectionViewLayout` with per-item identity height caching,
  /// incremental suffix frame updates on self-sizing, binary-searched element queries, and
  /// above-top `contentOffsetAdjustment` compensation so visible rows stay stationary.
  @MainActor
  final class TimelineCollectionLayout: UICollectionViewLayout {
    var itemIDForIndexPath: ((IndexPath) -> TimelineListItemID?)?
    var estimatedHeightOverride: ((TimelineListItemID) -> CGFloat?)?
    var onDidSelfSizeItem: ((TimelineListItemID, CGRect, CGRect) -> Void)?

    /// Set true while the controller is applying an explicit synchronous anchor restore so
    /// above-top self-sizing does not fight the explicit offset calculation.
    var suppressesAboveTopCompensation = false

    private(set) var heightCache = TimelineHeightCache(defaultEstimatedHeight: 140)
    private(set) var engine = TimelineColumnLayoutEngine()
    private var needsFullRebuild = true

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
        needsFullRebuild = true
      }
      return invalidated
    }

    @discardableResult
    func syncContentVersions(_ versions: [TimelineListItemID: UUID]) -> Set<TimelineListItemID> {
      heightCache.syncContentVersions(versions)
    }

    func invalidateItemHeight(_ id: TimelineListItemID) {
      _ = heightCache.invalidateItem(id)
    }

    func pruneCache(
      retaining ids: Set<TimelineListItemID>, preservingOriginalRows: Bool = false
    ) {
      heightCache.prune(retaining: ids, preservingOriginalRows: preservingOriginalRows)
    }

    func resetCache() {
      heightCache.resetAll()
      needsFullRebuild = true
    }

    func frame(for id: TimelineListItemID) -> CGRect? {
      engine.frame(for: id)
    }

    func markNeedsFullRebuild() {
      needsFullRebuild = true
    }

    override func invalidateLayout(with context: UICollectionViewLayoutInvalidationContext) {
      super.invalidateLayout(with: context)
      if let custom = context as? TimelineCollectionInvalidationContext,
        custom.incrementalSelfSizingUpdate,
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
      ids.reserveCapacity(count)
      for item in 0..<count {
        let indexPath = IndexPath(item: item, section: 0)
        guard let id = itemIDForIndexPath?(indexPath) else { continue }
        ids.append(id)
      }
      engine.rebuild(items: ids, width: width) { [heightCache, estimatedHeightOverride] id in
        heightCache.height(for: id, overrideEstimate: estimatedHeightOverride?(id))
      }
      needsFullRebuild = false
    }

    override func layoutAttributesForElements(in rect: CGRect)
      -> [UICollectionViewLayoutAttributes]?
    {
      let range = engine.visibleIndexRange(in: rect)
      guard !range.isEmpty else { return [] }
      var attributes: [UICollectionViewLayoutAttributes] = []
      attributes.reserveCapacity(range.count)
      for index in range {
        guard let frame = engine.frame(at: index) else { continue }
        let attrs = UICollectionViewLayoutAttributes(
          forCellWith: IndexPath(item: index, section: 0))
        attrs.frame = frame
        attributes.append(attrs)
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
      return attrs
    }

    override func shouldInvalidateLayout(
      forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
      withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> Bool {
      guard preferredAttributes.size.height.isFinite, preferredAttributes.size.height > 0 else {
        return false
      }
      return abs(preferredAttributes.size.height - originalAttributes.size.height) > 0.5
    }

    override func invalidationContext(
      forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
      withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
      let context = super.invalidationContext(
        forPreferredLayoutAttributes: preferredAttributes,
        withOriginalAttributes: originalAttributes)
      let indexPath = originalAttributes.indexPath
      let newHeight = max(1, preferredAttributes.size.height)
      let oldFrame = engine.frame(at: indexPath.item) ?? originalAttributes.frame

      let itemID = itemIDForIndexPath?(indexPath)
      let wasPreviouslyMeasured = itemID.map { heightCache.isMeasured($0) } ?? false
      if let itemID {
        _ = heightCache.recordMeasured(newHeight, for: itemID)
      }

      // Incrementally shift only frames strictly below `indexPath.item` (`O(n - item)`).
      let delta = engine.updateHeight(at: indexPath.item, height: newHeight)
      context.contentSizeAdjustment = CGSize(width: 0, height: delta)

      if let custom = context as? TimelineCollectionInvalidationContext {
        custom.incrementalSelfSizingUpdate = true
      }

      if !suppressesAboveTopCompensation, abs(delta) > 0.5, let cv = collectionView {
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        if TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
          originalFrame: oldFrame,
          visibleTop: visibleTop,
          wasPreviouslyMeasured: wasPreviouslyMeasured)
        {
          context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
        }
      }

      if let itemID, let newFrame = engine.frame(at: indexPath.item) {
        onDidSelfSizeItem?(itemID, oldFrame, newFrame)
      }
      return context
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
      guard let cv = collectionView else { return false }
      return abs(cv.bounds.width - newBounds.width) > 0.5
    }
  }
#endif

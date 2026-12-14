import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI

/// Stable diffable item identity for every cell participating in the single reading list layout.
/// Both the preheated focal post and the authoritative focal post share `.row(.focal(...))` and
/// identical `.articleBlock` / `.articleTail` identities when splitting an expanded Article,
/// preserving cell identity, height cache entries, and visual anchor across the switch.
nonisolated enum TimelineListItemID: Hashable, Sendable {
  case ownerHeader
  case sectionControls
  case localSearchHeader
  case earlierWindowFallback
  case row(TimelineRowRenderingIdentity)
  case localSearchRow(TimelineRowRenderingIdentity)
  case articleBlock(row: TimelineRowRenderingIdentity, articleID: String, blockID: String)
  case articleTail(row: TimelineRowRenderingIdentity, articleID: String)
  case deletedPostDetail
  case publishedReplyNotice(PostIdentity)
  case inlineLoading
  case inlineRetry
  case detailEmptyReplies
  case emptyState
  case appendContinuation
  case laterWindow
  case postInteractionVisibility

  var renderingIdentity: TimelineRowRenderingIdentity? {
    switch self {
    case .row(let identity), .localSearchRow(let identity),
      .articleBlock(let identity, _, _), .articleTail(let identity, _):
      identity
    default:
      nil
    }
  }

  var isRowHeader: Bool {
    switch self {
    case .row, .localSearchRow: true
    default: false
    }
  }

  var isLocalSearchItem: Bool {
    switch self {
    case .localSearchRow, .localSearchHeader: true
    default: false
    }
  }

  var isOriginalContentItem: Bool {
    switch self {
    case .row, .articleBlock, .articleTail, .ownerHeader, .sectionControls: true
    default: false
    }
  }

  var isDecorativeOnly: Bool {
    switch self {
    case .row, .localSearchRow, .articleBlock, .articleTail: false
    default: true
    }
  }
}

/// Global layout inputs that invalidate cached item heights when any value changes meaningfully.
nonisolated struct TimelineLayoutCacheKey: Equatable, Sendable {
  let width: CGFloat
  let bodySize: CGFloat
  let detailSize: CGFloat
  let lineHeight: ReadingLineHeight
  let density: ReadingDensity
  let mediaSize: MediaSize
  let dynamicType: DynamicTypeSize

  func invalidatesHeights(relativeTo other: Self) -> Bool {
    abs(width - other.width) > 0.5
      || abs(bodySize - other.bodySize) > 0.25
      || abs(detailSize - other.detailSize) > 0.25
      || lineHeight != other.lineHeight
      || density != other.density
      || mediaSize != other.mediaSize
      || dynamicType != other.dynamicType
  }
}

/// Per-item measured height cache keyed by stable `TimelineListItemID`.
///
/// Global layout changes (width, typography, line height, density, media size, Dynamic Type) clear
/// every cached height. Single-item content version changes invalidate only that item's measured
/// status while retaining its last measured height as a non-jumping fallback estimate for the same
/// global layout key until self-sizing confirms or adjusts the new height.
nonisolated struct TimelineHeightCache: Equatable, Sendable {
  let defaultEstimatedHeight: CGFloat
  private(set) var layoutKey: TimelineLayoutCacheKey?
  private var measured: [TimelineListItemID: CGFloat] = [:]
  private var fallbackEstimates: [TimelineListItemID: CGFloat] = [:]
  private var contentVersions: [TimelineListItemID: UUID] = [:]

  init(defaultEstimatedHeight: CGFloat = 140) {
    self.defaultEstimatedHeight = max(1, defaultEstimatedHeight)
  }

  var measuredCount: Int { measured.count }

  func isMeasured(_ id: TimelineListItemID) -> Bool {
    measured[id] != nil
  }

  func cachedHeight(for id: TimelineListItemID) -> CGFloat? {
    measured[id]
  }

  func height(for id: TimelineListItemID, overrideEstimate: CGFloat? = nil) -> CGFloat {
    if let exact = measured[id] { return exact }
    if let overrideEstimate, overrideEstimate.isFinite, overrideEstimate > 0 {
      return overrideEstimate
    }
    if let previous = fallbackEstimates[id] { return previous }
    return defaultEstimatedHeight
  }

  /// Updates the global layout key. Clears all exact measurements (`isMeasured` becomes `false`)
  /// while retaining `fallbackEstimates` so tall cells (e.g. expanded Articles) do not collapse to
  /// `defaultEstimatedHeight` and unmount from the viewport mid-rotation before self-sizing runs.
  @discardableResult
  mutating func updateLayoutKey(_ next: TimelineLayoutCacheKey) -> Bool {
    guard let current = layoutKey else {
      layoutKey = next
      return false
    }
    guard next.invalidatesHeights(relativeTo: current) else { return false }
    layoutKey = next
    for (id, height) in measured {
      fallbackEstimates[id] = height
    }
    measured.removeAll(keepingCapacity: true)
    return true
  }

  /// Records a measured self-sized height for `id`. Returns `(changed, delta, wasPreviouslyMeasured)`.
  @discardableResult
  mutating func recordMeasured(_ height: CGFloat, for id: TimelineListItemID) -> (
    changed: Bool, delta: CGFloat, wasMeasured: Bool
  ) {
    guard height.isFinite, height > 0 else { return (false, 0, measured[id] != nil) }
    let wasMeasured = measured[id] != nil
    let previous = measured[id] ?? fallbackEstimates[id] ?? defaultEstimatedHeight
    let delta = height - previous
    measured[id] = height
    fallbackEstimates[id] = height
    return (abs(delta) > 0.5, delta, wasMeasured)
  }

  /// Invalidates one item's measured height (for example when its content version changes).
  /// Keeps `fallbackEstimates[id]` under the same `layoutKey` so unchanged-height reconfigures
  /// (such as toggling a like count) never snap back to `defaultEstimatedHeight`.
  @discardableResult
  mutating func invalidateItem(_ id: TimelineListItemID) -> Bool {
    let removed = measured.removeValue(forKey: id)
    if let removed { fallbackEstimates[id] = removed }
    return removed != nil
  }

  /// Reconciles per-item content versions and invalidates only items whose version changed.
  /// Returns the set of item IDs whose measured height was invalidated.
  @discardableResult
  mutating func syncContentVersions(_ next: [TimelineListItemID: UUID]) -> Set<TimelineListItemID> {
    var invalidated: Set<TimelineListItemID> = []
    for (id, version) in next {
      if let previous = contentVersions[id], previous != version {
        if invalidateItem(id) { invalidated.insert(id) }
      }
    }
    contentVersions = next
    return invalidated
  }

  /// Drops entries for items no longer present in the list.
  /// While a local-search snapshot is active (`preservingOriginalRows == true`), original content
  /// measurements stay cached so clearing local search restores the prior list without re-measuring.
  mutating func prune(
    retaining activeIDs: Set<TimelineListItemID>, preservingOriginalRows: Bool = false
  ) {
    func keep(_ id: TimelineListItemID) -> Bool {
      activeIDs.contains(id) || (preservingOriginalRows && id.isOriginalContentItem)
    }
    measured = measured.filter { keep($0.key) }
    fallbackEstimates = fallbackEstimates.filter { keep($0.key) }
    contentVersions = contentVersions.filter { keep($0.key) }
  }

  mutating func resetAll() {
    measured.removeAll()
    fallbackEstimates.removeAll()
    contentVersions.removeAll()
    layoutKey = nil
  }
}

/// Incremental single-column vertical frame layout engine.
///
/// Rebuilds frames only from the earliest modified index onward instead of recomputing all frames
/// on every single-row self-sizing update, and answers rect intersection queries in O(log n + k).
nonisolated struct TimelineColumnLayoutEngine: Equatable, Sendable {
  private(set) var items: [TimelineListItemID] = []
  private(set) var frames: [CGRect] = []
  private(set) var width: CGFloat = 0
  private(set) var contentHeight: CGFloat = 0
  private var indexByID: [TimelineListItemID: Int] = [:]
  private(set) var lastRecomputedRange: Range<Int> = 0..<0

  var count: Int { frames.count }

  func index(of id: TimelineListItemID) -> Int? {
    indexByID[id]
  }

  func frame(for id: TimelineListItemID) -> CGRect? {
    guard let idx = indexByID[id], frames.indices.contains(idx) else { return nil }
    return frames[idx]
  }

  func frame(at index: Int) -> CGRect? {
    frames.indices.contains(index) ? frames[index] : nil
  }

  /// Rebuilds frames for `items` at `width` using `heightProvider`.
  mutating func rebuild(
    items: [TimelineListItemID],
    width: CGFloat,
    heightProvider: (TimelineListItemID) -> CGFloat
  ) {
    let resolvedWidth = max(1, width.isFinite ? width : 1)
    self.items = items
    self.width = resolvedWidth
    frames.removeAll(keepingCapacity: true)
    frames.reserveCapacity(items.count)
    indexByID.removeAll(keepingCapacity: true)
    indexByID.reserveCapacity(items.count)

    var y: CGFloat = 0
    for (idx, id) in items.enumerated() {
      let h = max(1, heightProvider(id))
      frames.append(CGRect(x: 0, y: y, width: resolvedWidth, height: h))
      indexByID[id] = idx
      y += h
    }
    contentHeight = y
    lastRecomputedRange = 0..<items.count
  }

  /// Updates a single item's height and shifts only frames strictly below it (`O(n - index)`).
  /// Returns the height delta (`newHeight - oldHeight`).
  @discardableResult
  mutating func updateHeight(at index: Int, height: CGFloat) -> CGFloat {
    guard frames.indices.contains(index), height.isFinite, height > 0 else { return 0 }
    let oldHeight = frames[index].size.height
    let delta = height - oldHeight
    guard abs(delta) > 0.001 else {
      lastRecomputedRange = index..<index
      return 0
    }
    frames[index].size.height = height
    if index + 1 < frames.count {
      for j in (index + 1)..<frames.count {
        frames[j].origin.y += delta
      }
    }
    contentHeight = max(0, contentHeight + delta)
    lastRecomputedRange = index..<frames.count
    return delta
  }

  /// Returns the contiguous range of item indices whose frames intersect `rect` via binary search.
  func visibleIndexRange(in rect: CGRect) -> Range<Int> {
    guard !frames.isEmpty, rect.height > 0 else { return 0..<0 }
    let minY = rect.minY
    let maxY = rect.maxY

    // First index where frame.maxY > minY.
    var low = 0
    var high = frames.count
    while low < high {
      let mid = low + (high - low) / 2
      if frames[mid].maxY <= minY {
        low = mid + 1
      } else {
        high = mid
      }
    }
    let start = low
    guard start < frames.count else { return frames.count..<frames.count }

    // First index >= start where frame.minY >= maxY.
    low = start
    high = frames.count
    while low < high {
      let mid = low + (high - low) / 2
      if frames[mid].minY < maxY {
        low = mid + 1
      } else {
        high = mid
      }
    }
    return start..<low
  }
}

/// Visual reading anchor captured synchronously before a layout or snapshot mutation.
nonisolated struct TimelineVisualAnchor: Equatable, Sendable {
  let itemID: TimelineListItemID
  /// `visibleTop - itemFrame.minY`, where `visibleTop = contentOffsetY + adjustedTopInset`.
  let intraRowOffset: CGFloat
  /// Clamped `0...1` fraction scrolled through `itemFrame.height` when captured.
  let intraRowFraction: CGFloat

  init(itemID: TimelineListItemID, intraRowOffset: CGFloat, intraRowFraction: CGFloat = 0) {
    self.itemID = itemID
    self.intraRowOffset = intraRowOffset.isFinite ? max(0, intraRowOffset) : 0
    self.intraRowFraction = intraRowFraction.isFinite ? min(1, max(0, intraRowFraction)) : 0
  }

  /// Resolves the intra-item pixel offset for `itemHeight`, scaling proportionally when
  /// typography, line height, Dynamic Type, or container width changed (`useFraction == true`).
  func resolvedOffset(forItemHeight itemHeight: CGFloat, useFraction: Bool) -> CGFloat {
    let height = itemHeight.isFinite ? max(0, itemHeight) : 0
    if useFraction {
      return intraRowFraction * height
    }
    return height > 0 ? min(intraRowOffset, height) : intraRowOffset
  }
}

/// Pure calculations for anchor capture, offset compensation, short-thread trailing space, and
/// above-top self-sizing compensation.
nonisolated enum TimelineAnchorCalculator {
  /// Captures the topmost row crossing `visibleTop` (or first row when resting at/above top).
  static func captureAnchor(
    items: [TimelineListItemID],
    frames: [CGRect],
    visibleTop: CGFloat,
    preferRowsOnly: Bool = true
  ) -> TimelineVisualAnchor? {
    guard !items.isEmpty, items.count == frames.count, visibleTop.isFinite else { return nil }
    let effectiveVisibleTop = max(0, visibleTop)
    for idx in items.indices {
      let item = items[idx]
      if preferRowsOnly, item.isDecorativeOnly { continue }
      let frame = frames[idx]
      if frame.maxY > effectiveVisibleTop + 0.5 {
        let intra = max(0, effectiveVisibleTop - frame.minY)
        let fraction = frame.height > 0 ? min(1, max(0, intra / frame.height)) : 0
        return TimelineVisualAnchor(
          itemID: item, intraRowOffset: intra, intraRowFraction: fraction)
      }
    }
    // Fallback to the last eligible item if scrolled past the end.
    for idx in items.indices.reversed() {
      let item = items[idx]
      if preferRowsOnly, item.isDecorativeOnly { continue }
      let frame = frames[idx]
      let intra = max(0, effectiveVisibleTop - frame.minY)
      let fraction = frame.height > 0 ? min(1, max(0, intra / frame.height)) : 0
      return TimelineVisualAnchor(
        itemID: item, intraRowOffset: intra, intraRowFraction: fraction)
    }
    return nil
  }

  /// Target raw `contentOffset.y` to place `itemMinY + intraRowOffset` at the visible top,
  /// clamped to the reachable scroll range.
  static func targetContentOffsetY(
    itemMinY: CGFloat,
    intraRowOffset: CGFloat,
    adjustedTopInset: CGFloat,
    adjustedBottomInset: CGFloat,
    contentHeight: CGFloat,
    boundsHeight: CGFloat
  ) -> CGFloat {
    let minOffsetY = -adjustedTopInset
    let maxOffsetY = max(
      minOffsetY, contentHeight - boundsHeight + adjustedBottomInset)
    let rawTarget = itemMinY + intraRowOffset - adjustedTopInset
    return min(max(rawTarget, minOffsetY), maxOffsetY)
  }

  /// Computes additional bottom content inset so a short detail thread keeps `focalMinY +
  /// focalIntraRowOffset` reachable at the top of the viewport.
  ///
  /// `baseBottomInset` MUST exclude any previously applied short-thread trailing inset so repeated
  /// evaluations never feed on themselves.
  static func shortThreadTrailingInset(
    focalMinY: CGFloat,
    focalIntraRowOffset: CGFloat,
    contentHeight: CGFloat,
    boundsHeight: CGFloat,
    adjustedTopInset: CGFloat,
    baseBottomInset: CGFloat
  ) -> CGFloat {
    guard focalMinY.isFinite, focalIntraRowOffset.isFinite,
      contentHeight.isFinite, boundsHeight.isFinite,
      adjustedTopInset.isFinite, baseBottomInset.isFinite
    else { return 0 }
    let desiredVisibleTop = focalMinY + max(0, focalIntraRowOffset)
    // If the desired visible top is already at the top of the list, minOffsetY reaches it without
    // needing any extra space below the thread.
    guard desiredVisibleTop > 0.5 else { return 0 }
    let visibleHeight = max(0, boundsHeight - adjustedTopInset - baseBottomInset)
    guard visibleHeight > 0, contentHeight > 0 else { return 0 }
    let distanceToEnd = max(0, contentHeight - desiredVisibleTop)
    let needed = visibleHeight - distanceToEnd
    guard needed > 0.5 else { return 0 }
    return ceil(needed)
  }

  /// Decides whether a self-sizing height change should adjust `contentOffset.y` so visible rows
  /// below stay stationary.
  ///
  /// - Fully above `visibleTop`: always compensate.
  /// - Crossing `visibleTop`: compensate only when the row was previously unmeasured (e.g.
  ///   scrolling upward through unmeasured rows from a far anchor); already-measured rows that
  ///   expand below the reading line grow downward instead of shifting the top text off screen.
  static func shouldCompensateAboveTopSelfSizing(
    originalFrame: CGRect,
    visibleTop: CGFloat,
    wasPreviouslyMeasured: Bool
  ) -> Bool {
    if originalFrame.maxY <= visibleTop + 0.5 { return true }
    if !wasPreviouslyMeasured, originalFrame.minY < visibleTop - 0.5 { return true }
    return false
  }
}

/// Pure visible-fraction calculation matching SwiftUI's threshold semantics even for tall cells
/// (such as an expanded Article) whose height exceeds the viewport height.
nonisolated enum TimelineVisibilityCalculator {
  static func visibleFraction(itemFrame: CGRect, visibleRect: CGRect) -> Double {
    guard itemFrame.height > 0, visibleRect.height > 0 else { return 0 }
    let overlapTop = max(itemFrame.minY, visibleRect.minY)
    let overlapBottom = min(itemFrame.maxY, visibleRect.maxY)
    let overlapHeight = max(0, overlapBottom - overlapTop)
    guard overlapHeight > 0 else { return 0 }
    let denominator = min(itemFrame.height, visibleRect.height)
    guard denominator > 0 else { return 0 }
    return min(1.0, Double(overlapHeight / denominator))
  }

  static func isVisibleForList(fraction: Double) -> Bool { fraction > 0.01 }
  static func isVisibleForTranslation(fraction: Double) -> Bool { fraction >= 0.1 }
  static func isVisibleForExposureAndMedia(fraction: Double) -> Bool { fraction >= 0.5 }

  static func isNearBottom(
    visibleMaxY: CGFloat, contentHeight: CGFloat, threshold: CGFloat = 300
  ) -> Bool {
    guard visibleMaxY.isFinite, contentHeight.isFinite, contentHeight > 0 else { return false }
    return visibleMaxY >= contentHeight - threshold
  }
}

/// Sequenced one-shot scroll command delivered from SwiftUI to the UIKit collection controller.
nonisolated struct TimelineListScrollRequest: Equatable, Sendable {
  nonisolated enum Alignment: Equatable, Sendable {
    case top
    case center
  }

  nonisolated enum Kind: Equatable, Sendable {
    case top(animated: Bool)
    case item(TimelineListItemID, alignment: Alignment, animated: Bool)
    case anchor(ViewportAnchor)
    case normalizedOffset(CGFloat, animated: Bool)
  }

  let sequence: UInt64
  let kind: Kind
}

/// Bounded restore request state machine with user-interruption cancellation and one-shot sequence
/// consumption so repeated `updateUIViewController` calls never replay stale scroll commands and
/// late layout callbacks never pull the user back after they start scrolling.
nonisolated struct TimelineRestoreStateMachine: Equatable, Sendable {
  nonisolated struct ActiveRestore: Equatable, Sendable {
    let token: UInt64
    let targetID: TimelineListItemID
    let intraRowOffset: CGFloat
    let intraRowFraction: CGFloat
    let useFraction: Bool
    var remainingPasses: Int
    var previousError: CGFloat?
    var visitedTargetYs: [CGFloat] = []
  }

  nonisolated enum State: Equatable, Sendable {
    case idle
    case restoring(ActiveRestore)
    case cancelledByUser(UInt64)
    case completed(UInt64)
  }

  nonisolated enum ConvergenceStep: Equatable, Sendable {
    case apply
    case reached
    case stop
  }

  static let defaultMaxPasses = 8
  static let defaultTolerance: CGFloat = 0.5

  private(set) var state: State = .idle
  private(set) var nextToken: UInt64 = 1
  private(set) var lastConsumedRequestSequence: UInt64 = 0
  private(set) var isUserInteracting = false

  var activeRestore: ActiveRestore? {
    if case .restoring(let active) = state { return active }
    return nil
  }

  /// Marks a one-shot request sequence consumed. Returns `false` if already consumed.
  mutating func consumeRequestIfNew(_ sequence: UInt64) -> Bool {
    guard sequence > lastConsumedRequestSequence else { return false }
    lastConsumedRequestSequence = sequence
    return true
  }

  /// Begins a new restore unless the user is actively interacting (or unless `overrideUser` is
  /// explicitly set for a deliberate user-triggered command like keyboard navigation or outline jump).
  @discardableResult
  mutating func beginRestore(
    targetID: TimelineListItemID,
    intraRowOffset: CGFloat,
    intraRowFraction: CGFloat = 0,
    useFraction: Bool = false,
    maxPasses: Int = defaultMaxPasses,
    overrideUser: Bool = false
  ) -> UInt64? {
    if isUserInteracting && !overrideUser { return nil }
    let token = nextToken
    nextToken &+= 1
    state = .restoring(
      ActiveRestore(
        token: token,
        targetID: targetID,
        intraRowOffset: intraRowOffset,
        intraRowFraction: intraRowFraction.isFinite ? min(1, max(0, intraRowFraction)) : 0,
        useFraction: useFraction,
        remainingPasses: max(1, maxPasses),
        previousError: nil))
    return token
  }

  /// Called when the user begins dragging or decelerating. Permanently invalidates any active
  /// restore so late callbacks cannot pull the page back even after the finger lifts.
  mutating func userDidBeginInteracting() {
    isUserInteracting = true
    if case .restoring(let active) = state {
      state = .cancelledByUser(active.token)
    }
  }

  mutating func userDidEndInteracting() {
    isUserInteracting = false
  }

  func canApply(token: UInt64) -> Bool {
    guard !isUserInteracting else { return false }
    guard case .restoring(let active) = state, active.token == token else { return false }
    return active.remainingPasses > 0
  }

  /// Evaluates a layout convergence pass for `token` given the current absolute offset error.
  ///
  /// When `targetY` is provided and moves to a previously unvisited coordinate (for example,
  /// after newly materialized cells self-size on the first pass), the pass is allowed to apply
  /// even if the error against the new frame is temporarily larger than the prior estimated error.
  /// Revisiting a prior `targetY` or failing to shrink error against a stationary target stops
  /// immediately to prevent oscillation.
  mutating func evaluatePass(
    token: UInt64,
    error: CGFloat,
    tolerance: CGFloat = defaultTolerance,
    targetY: CGFloat? = nil
  ) -> ConvergenceStep {
    guard !isUserInteracting else {
      if case .restoring(let active) = state, active.token == token {
        state = .cancelledByUser(token)
      }
      return .stop
    }
    guard case .restoring(var active) = state, active.token == token else { return .stop }
    guard error.isFinite else {
      state = .completed(token)
      return .stop
    }
    if error <= tolerance {
      state = .completed(token)
      return .reached
    }
    let movedToNewTarget: Bool
    if let targetY, targetY.isFinite {
      let alreadyVisited = active.visitedTargetYs.contains { abs($0 - targetY) <= 0.5 }
      movedToNewTarget = !alreadyVisited && !active.visitedTargetYs.isEmpty
      if !alreadyVisited {
        active.visitedTargetYs.append(targetY)
      }
    } else {
      movedToNewTarget = false
    }
    if !movedToNewTarget, let prev = active.previousError, error >= prev - 0.25 {
      // Error stopped shrinking on a stationary or oscillating target; stop instead of looping.
      state = .completed(token)
      return .stop
    }
    guard active.remainingPasses > 0 else {
      state = .completed(token)
      return .stop
    }
    active.remainingPasses -= 1
    active.previousError = error
    state = .restoring(active)
    return .apply
  }

  mutating func markCompleted(token: UInt64) {
    guard case .restoring(let active) = state, active.token == token else { return }
    state = .completed(token)
  }

  mutating func cancelActive() {
    state = .idle
  }

  mutating func resetForNewPage() {
    state = .idle
    isUserInteracting = false
  }
}

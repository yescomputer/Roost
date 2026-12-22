import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity

/// Pure decision logic for initial viewport restoration when a timeline opens with cached content.
///
/// Guarantees:
/// - A page left at its top (first row with `offset <= 0`) opens at the very top (`stayAtTop`)
///   so top status banners or owner headers are never scrolled past.
/// - A page with a saved mid-feed anchor restores that exact anchor synchronously before first
///   display without misclassifying cache replay as a new-post insertion.
/// - A page with no saved anchor or uncached state leaves positioning untouched (`none`).
nonisolated enum TimelineInitialRestorePolicy {
  enum Decision: Equatable, Sendable {
    case none
    case stayAtTop
    case preserve(TimelineVisualAnchor)
    case farRestore(TimelineVisualAnchor)
  }

  /// Whether a page just opened starts at its top whatever place an earlier visit left. A
  /// profile leads with who it is, and an own post or like just made is at the top of its list;
  /// a feed, a bookmark list or a list is read on from where the reader stopped.
  static func opensAtTop(_ query: QueryIdentity) -> Bool {
    switch query.timeline {
    case .user, .userName, .likes: true
    default: false
    }
  }

  static func resolve(
    projected: ViewportAnchor?,
    firstRowEntryID: String?,
    target: TimelineVisualAnchor?,
    preApplyAnchor: TimelineVisualAnchor?,
    newItems: [TimelineListItemID]
  ) -> Decision {
    guard let projected, let target else { return .none }
    if let pre = preApplyAnchor,
      pre.itemID.renderingIdentity == target.itemID.renderingIdentity,
      newItems.contains(pre.itemID),
      !pre.itemID.isRowHeader || (abs(target.intraRowOffset) <= 0.5 && pre.intraRowOffset > 0.5)
    {
      return .preserve(pre)
    }
    if projected.entryID == firstRowEntryID, target.itemID.isRowHeader,
      target.intraRowOffset <= 0.5
    {
      return .stayAtTop
    }
    if let pre = preApplyAnchor, pre.itemID == target.itemID {
      return .preserve(target)
    }
    return .farRestore(target)
  }
}

/// Pure UIKit-free adapter translating `UIScrollViewDelegate` metrics into `ReadingChromeState`.
///
/// Tracks the previous `(topInset, bottomInset, boundsHeight)` tuple so inset or bounds changes
/// caused by bar hiding/showing or status bars appearing are marked `layoutChanged: true` and
/// never mistaken for a reverse user scroll gesture.
nonisolated struct TimelineChromeScrollAdapter: Equatable, Sendable {
  struct Metrics: Equatable, Sendable {
    let topInset: Double
    let bottomInset: Double
    let boundsHeight: Double

    func differs(from other: Self) -> Bool {
      abs(topInset - other.topInset) > 0.5
        || abs(bottomInset - other.bottomInset) > 0.5
        || abs(boundsHeight - other.boundsHeight) > 0.5
    }
  }

  private(set) var chrome = ReadingChromeState()
  private var lastMetrics: Metrics?
  private var pendingDecelerationVelocity: Double?

  var hidden: Bool { chrome.hidden }

  mutating func reset() {
    chrome.reset()
    lastMetrics = nil
    pendingDecelerationVelocity = nil
  }

  mutating func willBeginDragging() {
    pendingDecelerationVelocity = nil
    chrome.scrollPhaseChanged(coasting: false)
  }

  /// Stores release velocity from `scrollViewWillEndDragging` (UIKit points/ms -> points/sec).
  mutating func willEndDragging(velocityPointsPerMillisecond: Double) {
    if velocityPointsPerMillisecond.isFinite, velocityPointsPerMillisecond != 0 {
      pendingDecelerationVelocity = velocityPointsPerMillisecond * 1_000
    } else {
      pendingDecelerationVelocity = nil
    }
  }

  mutating func didEndDragging(willDecelerate decelerate: Bool) {
    if decelerate {
      chrome.scrollPhaseChanged(coasting: true, velocity: pendingDecelerationVelocity)
    } else {
      chrome.scrollPhaseChanged(coasting: false)
    }
    pendingDecelerationVelocity = nil
  }

  mutating func didEndDecelerating() {
    pendingDecelerationVelocity = nil
    chrome.scrollPhaseChanged(coasting: false)
  }

  /// Records a safe-area / bounds change occurring outside a scroll callback so the next scroll
  /// sample does not interpret the shifted inset as user travel.
  mutating func observeMetricsChange(
    rawOffsetY: Double,
    topInset: Double,
    bottomInset: Double,
    boundsHeight: Double,
    contentHeight: Double,
    userScrolling: Bool,
    coasting: Bool,
    mode: HomeChrome,
    enabled: Bool
  ) -> Bool {
    observe(
      rawOffsetY: rawOffsetY,
      topInset: topInset,
      bottomInset: bottomInset,
      boundsHeight: boundsHeight,
      contentHeight: contentHeight,
      userScrolling: userScrolling,
      coasting: coasting,
      mode: mode,
      enabled: enabled,
      forceLayoutChanged: true)
  }

  /// Observes a scroll sample and returns `true` if `hidden` toggled.
  @discardableResult
  mutating func observe(
    rawOffsetY: Double,
    topInset: Double,
    bottomInset: Double,
    boundsHeight: Double,
    contentHeight: Double,
    userScrolling: Bool,
    coasting: Bool,
    mode: HomeChrome,
    enabled: Bool,
    forceLayoutChanged: Bool = false
  ) -> Bool {
    let previousHidden = chrome.hidden
    let nextMetrics = Metrics(
      topInset: topInset, bottomInset: bottomInset, boundsHeight: boundsHeight)
    let layoutChanged =
      forceLayoutChanged || (lastMetrics.map { nextMetrics.differs(from: $0) } ?? false)
    lastMetrics = nextMetrics

    let normalizedOffset = rawOffsetY + topInset
    let visibleHeight = max(0, boundsHeight - topInset - bottomInset)
    let scrollableDistance = max(0, contentHeight - visibleHeight)

    chrome.observe(
      offset: normalizedOffset,
      userScrolling: userScrolling,
      mode: mode,
      enabled: enabled,
      scrollableDistance: scrollableDistance,
      layoutChanged: layoutChanged,
      coasting: coasting)

    return chrome.hidden != previousHidden
  }
}

/// Decides whether a top safe-area inset delta should shift `contentOffset.y` to keep `visibleTop`
/// constant or leave `contentOffset.y` fixed so the reading row moves with hiding/showing bars.
///
/// Per `uikit-reading-plan.md`:
/// - When bars hide or show while reading, UIKit keeps content coordinates invariant and the
///   reading row moves into the freed space.
/// - When the reader is resting at the very top (`<= 2 pt`), or when a SwiftUI top status bar
///   (offline/cached/cooldown/filter notice) appears or disappears, or when the page does not
///   support reading chrome, `visibleTop` is preserved so top content is never covered or jumped.
nonisolated enum TimelineTopInsetPreservationPolicy {
  static func shouldPreserveVisibleTop(
    supportsReadingChrome: Bool,
    isUserInteracting: Bool,
    atTop: Bool,
    statusBarInsetChanged: Bool,
    readingChromeTransitioning: Bool
  ) -> Bool {
    if isUserInteracting { return false }
    if statusBarInsetChanged { return true }
    if atTop { return true }
    if supportsReadingChrome && readingChromeTransitioning { return false }
    return !supportsReadingChrome
  }
}

/// Manages original-list anchor preservation across local-search snapshot switches inside one
/// `TimelineCollectionViewController`.
nonisolated struct TimelineLocalSearchAnchorState: Equatable, Sendable {
  enum Transition: Equatable, Sendable {
    case none
    case enteredSearch
    case searchQueryChanged
    case exitedSearch(anchor: TimelineVisualAnchor?, useFraction: Bool)
  }

  private(set) var isSearching = false
  private(set) var lastSearchText = ""
  private(set) var savedAnchor: TimelineVisualAnchor?
  private(set) var savedLayoutKey: TimelineLayoutCacheKey?

  mutating func transition(
    isSearching nextSearching: Bool,
    searchText: String,
    currentOriginalAnchor: () -> TimelineVisualAnchor?,
    currentLayoutKey: TimelineLayoutCacheKey?
  ) -> Transition {
    if nextSearching {
      if !isSearching {
        savedAnchor = currentOriginalAnchor()
        savedLayoutKey = currentLayoutKey
        isSearching = true
        lastSearchText = searchText
        return .enteredSearch
      }
      if searchText != lastSearchText {
        lastSearchText = searchText
        return .searchQueryChanged
      }
      return .none
    } else if isSearching {
      let anchor = savedAnchor
      let useFraction: Bool
      if let savedLayoutKey, let currentLayoutKey {
        useFraction = currentLayoutKey.invalidatesHeights(relativeTo: savedLayoutKey)
      } else {
        useFraction = false
      }
      isSearching = false
      lastSearchText = ""
      savedAnchor = nil
      savedLayoutKey = nil
      return .exitedSearch(anchor: anchor, useFraction: useFraction)
    }
    return .none
  }

  mutating func reset() {
    self = Self()
  }
}

/// Pure UIKit-free geometry policy for the single sticky section-controls supplementary view.
///
/// The supplementary view scrolls with content at `naturalY` until `visibleTop` passes it, then
/// stays pinned at `visibleTop` (directly underneath the navigation bar / hidden-chrome safe area
/// and any top status bars) without duplicating the view in the hierarchy.
nonisolated enum TimelineStickySectionPolicy {
  static func isPinned(naturalY: CGFloat, visibleTop: CGFloat) -> Bool {
    guard naturalY.isFinite, visibleTop.isFinite else { return false }
    return visibleTop > naturalY + 0.5
  }

  static func displayY(naturalY: CGFloat, visibleTop: CGFloat) -> CGFloat {
    let base = naturalY.isFinite ? max(0, naturalY) : 0
    guard visibleTop.isFinite else { return base }
    return max(base, visibleTop)
  }

  enum FallbackPlacement: Equatable, Sendable {
    case top
    case anchor(TimelineVisualAnchor)
  }

  /// Where a row that replaces a lost anchor goes. It carries no offset, and placed at the
  /// visible top it would sit under the pinned section controls.
  static func placement(
    of target: TimelineVisualAnchor, stickyHeight: CGFloat, isFirstRow: Bool
  ) -> FallbackPlacement {
    guard stickyHeight > 0, abs(target.intraRowOffset) <= 0.5 else { return .anchor(target) }
    if isFirstRow { return .top }
    return .anchor(
      TimelineVisualAnchor(itemID: target.itemID, intraRowOffset: -stickyHeight))
  }

  /// Portion of the visible top occupied by the pinned section controls (0 when unpinned).
  static func pinnedOverlayHeight(
    naturalY: CGFloat, stickyHeight: CGFloat, visibleTop: CGFloat
  ) -> CGFloat {
    guard stickyHeight.isFinite, stickyHeight > 0,
      isPinned(naturalY: naturalY, visibleTop: visibleTop)
    else { return 0 }
    return stickyHeight
  }
}

/// Pure UIKit-free policy mapping entity header visibility to navigation bar entity title display.
/// Replaces the fixed 180 pt scroll threshold with actual header frame visibility.
nonisolated enum TimelineEntityHeaderTitlePolicy {
  static func isHeaderScrolledOut(
    namesEntity: Bool,
    headerFrame: CGRect?,
    visibleTop: CGFloat
  ) -> Bool {
    guard namesEntity, let headerFrame, headerFrame.height > 0.5, visibleTop.isFinite else {
      return false
    }
    return headerFrame.maxY <= visibleTop + 0.5
  }
}

/// Manages `.latest` anchor preservation across `.latest <-> .popular` sort switches inside one
/// `TimelineCollectionViewController` without rebuilding the page.
nonisolated struct TimelineSortAnchorState: Equatable, Sendable {
  enum Transition: Equatable, Sendable {
    case none
    case enteredPopular(wasPinned: Bool)
    case returnedToLatest(anchor: TimelineVisualAnchor?, wasAtTop: Bool, useFraction: Bool)
  }

  private(set) var currentSort: ProfileTimelineSort = .latest
  private(set) var savedLatestAnchor: TimelineVisualAnchor?
  private(set) var savedLatestWasAtTop = true
  private(set) var savedLayoutKey: TimelineLayoutCacheKey?

  mutating func transition(
    to nextSort: ProfileTimelineSort,
    currentLatestAnchor: () -> TimelineVisualAnchor?,
    isAtTop: Bool,
    isPinned: Bool,
    currentLayoutKey: TimelineLayoutCacheKey?
  ) -> Transition {
    guard nextSort != currentSort else { return .none }
    switch nextSort {
    case .popular:
      savedLatestAnchor = currentLatestAnchor()
      savedLatestWasAtTop = isAtTop
      savedLayoutKey = currentLayoutKey
      currentSort = .popular
      return .enteredPopular(wasPinned: isPinned)

    case .latest:
      let anchor = savedLatestAnchor
      let wasAtTop = savedLatestWasAtTop
      let useFraction: Bool
      if let savedLayoutKey, let currentLayoutKey {
        useFraction = currentLayoutKey.invalidatesHeights(relativeTo: savedLayoutKey)
      } else {
        useFraction = false
      }
      currentSort = .latest
      savedLatestAnchor = nil
      savedLatestWasAtTop = true
      savedLayoutKey = nil
      return .returnedToLatest(anchor: anchor, wasAtTop: wasAtTop, useFraction: useFraction)
    }
  }

  mutating func reset() {
    self = Self()
  }
}

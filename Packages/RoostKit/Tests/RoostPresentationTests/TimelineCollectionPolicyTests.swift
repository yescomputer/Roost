import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import SwiftUI
import Testing

@testable import RoostUI

@Suite struct TimelineCollectionPolicyTests {
  private let account = AccountID(userID: "policy-reader")

  private func rowID(_ entry: String, timeline: TimelineKind = .bookmarks) -> TimelineListItemID {
    let query = QueryIdentity(account: account, timeline: timeline)
    return .row(.entry(EntryIdentity(query: query, entryID: entry)))
  }

  private func searchRowID(_ entry: String) -> TimelineListItemID {
    let query = QueryIdentity(account: account, timeline: .bookmarks)
    return .localSearchRow(.entry(EntryIdentity(query: query, entryID: entry)))
  }

  @Test func initialRestorePolicyKeepsTopAtTopAndRestoresMidFeedAnchor() {
    let first = rowID("e0")
    let fifth = rowID("e5")
    let items = [TimelineListItemID.ownerHeader, first, fifth]

    // Left at top (first row, offset <= 0) stays at top so status bars / owner header are not skipped.
    let topDecision = TimelineInitialRestorePolicy.resolve(
      projected: ViewportAnchor(entryID: "e0", offset: 0),
      firstRowEntryID: "e0",
      target: TimelineVisualAnchor(itemID: first, intraRowOffset: 0),
      preApplyAnchor: nil,
      newItems: items)
    #expect(topDecision == .stayAtTop)

    // Left scrolled into first row (> 0.5pt) restores that offset instead of snapping to top.
    let partialFirst = TimelineInitialRestorePolicy.resolve(
      projected: ViewportAnchor(entryID: "e0", offset: 48),
      firstRowEntryID: "e0",
      target: TimelineVisualAnchor(itemID: first, intraRowOffset: 48),
      preApplyAnchor: nil,
      newItems: items)
    #expect(partialFirst == .farRestore(TimelineVisualAnchor(itemID: first, intraRowOffset: 48)))

    // Mid-feed anchor triggers synchronous far restore before first frame.
    let midFeed = TimelineInitialRestorePolicy.resolve(
      projected: ViewportAnchor(entryID: "e5", offset: 22),
      firstRowEntryID: "e0",
      target: TimelineVisualAnchor(itemID: fifth, intraRowOffset: 22),
      preApplyAnchor: nil,
      newItems: items)
    #expect(midFeed == .farRestore(TimelineVisualAnchor(itemID: fifth, intraRowOffset: 22)))

    // Nil saved anchor performs no restore.
    let none = TimelineInitialRestorePolicy.resolve(
      projected: nil,
      firstRowEntryID: "e0",
      target: nil,
      preApplyAnchor: nil,
      newItems: items)
    #expect(none == .none)
  }

  @Test func chromeScrollAdapterHidesShowsIgnoresInsetJitterAndRespectsShortFeeds() {
    var adapter = TimelineChromeScrollAdapter()

    // Short list (contentHeight <= visibleHeight + 64) never hides chrome.
    adapter.willBeginDragging()
    let shortChanged = adapter.observe(
      rawOffsetY: 120, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 700,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(!shortChanged)
    #expect(!adapter.hidden)

    // Tall list: drag down past 64pt threshold hides chrome.
    adapter.reset()
    adapter.willBeginDragging()
    _ = adapter.observe(
      rawOffsetY: 0, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(!adapter.hidden)

    let hid = adapter.observe(
      rawOffsetY: 70, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(hid)
    #expect(adapter.hidden)

    // Nav bar + tab bar hide -> topInset drops 98 -> 54, bottomInset drops 83 -> 34.
    // Raw contentOffset.y stays 70, so normalizedOffset drops by 44pt (168 -> 124).
    // Adapter marks layoutChanged=true so this is NOT treated as an upward reverse gesture.
    let insetShift = adapter.observe(
      rawOffsetY: 70, topInset: 54, bottomInset: 34, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(!insetShift)
    #expect(adapter.hidden)

    // Continuing downward stays hidden.
    let continued = adapter.observe(
      rawOffsetY: 110, topInset: 54, bottomInset: 34, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(!continued)
    #expect(adapter.hidden)

    // Reversing upward past 24pt threshold shows chrome again.
    let showed = adapter.observe(
      rawOffsetY: 80, topInset: 54, bottomInset: 34, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(showed)
    #expect(!adapter.hidden)

    // Bars reappearing increase topInset 54 -> 98; must not immediately re-hide chrome.
    let showInsetShift = adapter.observe(
      rawOffsetY: 80, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: false, mode: .titleAndTabs, enabled: true)
    #expect(!showInsetShift)
    #expect(!adapter.hidden)

    // Flick velocity conversion (points/ms -> points/s) drives coasting direction.
    adapter.willEndDragging(velocityPointsPerMillisecond: 1.5)
    adapter.didEndDragging(willDecelerate: true)
    _ = adapter.observe(
      rawOffsetY: 160, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: true, mode: .titleAndTabs, enabled: true)
    #expect(adapter.hidden)
    // Elastic reversal during same downward coast does not show bars.
    _ = adapter.observe(
      rawOffsetY: 120, topInset: 98, bottomInset: 83, boundsHeight: 844, contentHeight: 3_000,
      userScrolling: true, coasting: true, mode: .titleAndTabs, enabled: true)
    #expect(adapter.hidden)
    adapter.didEndDecelerating()
  }

  @Test func topInsetPreservationPolicyFollowsPlanRulesForChromeVsStatusBars() {
    // Active user drag never shifts contentOffset on inset change.
    #expect(
      !TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
        supportsReadingChrome: true, isUserInteracting: true, atTop: false,
        statusBarInsetChanged: true, readingChromeTransitioning: false))
    // Status bar appearing/disappearing preserves visibleTop so rows are not covered.
    #expect(
      TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
        supportsReadingChrome: true, isUserInteracting: false, atTop: false,
        statusBarInsetChanged: true, readingChromeTransitioning: false))
    // Resting at top preserves top=0 across bar changes.
    #expect(
      TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
        supportsReadingChrome: true, isUserInteracting: false, atTop: true,
        statusBarInsetChanged: false, readingChromeTransitioning: true))
    // Reading chrome hiding/showing mid-feed leaves contentOffset invariant so reading row moves.
    #expect(
      !TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
        supportsReadingChrome: true, isUserInteracting: false, atTop: false,
        statusBarInsetChanged: false, readingChromeTransitioning: true))
    // Non-chrome pages (e.g. post detail) preserve visibleTop across safe-area updates.
    #expect(
      TimelineTopInsetPreservationPolicy.shouldPreserveVisibleTop(
        supportsReadingChrome: false, isUserInteracting: false, atTop: false,
        statusBarInsetChanged: false, readingChromeTransitioning: false))
  }

  @Test func localSearchAnchorStatePreservesOriginalAnchorAndDetectsLayoutKeyChanges() {
    var state = TimelineLocalSearchAnchorState()
    let keyA = TimelineLayoutCacheKey(
      width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    let keyB = TimelineLayoutCacheKey(
      width: 430, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    let originalAnchor = TimelineVisualAnchor(
      itemID: rowID("bm-25"), intraRowOffset: 42, intraRowFraction: 0.35)

    // Idle -> Idle: no-op.
    #expect(
      state.transition(
        isSearching: false, searchText: "", currentOriginalAnchor: { originalAnchor },
        currentLayoutKey: keyA) == .none)

    // Entering search saves original anchor and layout key.
    #expect(
      state.transition(
        isSearching: true, searchText: "sw", currentOriginalAnchor: { originalAnchor },
        currentLayoutKey: keyA) == .enteredSearch)
    #expect(state.savedAnchor == originalAnchor)

    // Refining query keeps original anchor (never overwrites with search result anchor).
    let searchAnchor = TimelineVisualAnchor(itemID: searchRowID("bm-1"), intraRowOffset: 10)
    #expect(
      state.transition(
        isSearching: true, searchText: "swift", currentOriginalAnchor: { searchAnchor },
        currentLayoutKey: keyA) == .searchQueryChanged)
    #expect(state.savedAnchor == originalAnchor)

    // Exiting search with unchanged layout key restores exact pixel offset (useFraction: false).
    #expect(
      state.transition(
        isSearching: false, searchText: "", currentOriginalAnchor: { searchAnchor },
        currentLayoutKey: keyA)
        == .exitedSearch(anchor: originalAnchor, useFraction: false))
    #expect(state.savedAnchor == nil)

    // Entering search, rotating during search (keyA -> keyB), then exiting uses fractional restore.
    _ = state.transition(
      isSearching: true, searchText: "roost", currentOriginalAnchor: { originalAnchor },
      currentLayoutKey: keyA)
    #expect(
      state.transition(
        isSearching: false, searchText: "", currentOriginalAnchor: { searchAnchor },
        currentLayoutKey: keyB)
        == .exitedSearch(anchor: originalAnchor, useFraction: true))
  }

  @Test func heightCachePreservesOriginalRowHeightsDuringLocalSearch() {
    var cache = TimelineHeightCache(defaultEstimatedHeight: 140)
    let orig1 = rowID("bm-1")
    let orig2 = rowID("bm-2")
    let search1 = searchRowID("bm-1")

    cache.recordMeasured(280, for: orig1)
    cache.recordMeasured(340, for: orig2)
    cache.recordMeasured(190, for: search1)

    // Pruning while in local search keeps original .row measurements alongside active search items.
    cache.prune(retaining: [search1], preservingOriginalRows: true)
    #expect(cache.cachedHeight(for: orig1) == 280)
    #expect(cache.cachedHeight(for: orig2) == 340)
    #expect(cache.cachedHeight(for: search1) == 190)

    // Exiting local search prunes stale search-row heights while retaining active original rows.
    cache.prune(retaining: [orig1, orig2], preservingOriginalRows: false)
    #expect(cache.cachedHeight(for: orig1) == 280)
    #expect(cache.cachedHeight(for: orig2) == 340)
    #expect(cache.cachedHeight(for: search1) == nil)
  }

  @Test func containerPolicyUsesUIKitCollectionContainerForAllReadingTimelines() {
    let migrated: Set<TimelineKind> = [
      .home, .post, .notifications, .bookmarks, .search, .topic, .custom, .likes,
      .user, .userName, .userPosts, .list, .community, .communityMedia,
      .explore, .exploreSegment, .newsStory, .connectPeople,
      .userDirectory, .relationshipDirectory, .postInteractions,
      .lists, .listDiscovery, .listFollowers, .listMembers, .listSuggestions, .userLists,
      .communities, .communitiesFeed, .communitiesExplore,
      .communityDiscovery, .communityMembers, .communitySearch,
      .editHistory, .hiddenReplies,
    ]
    for kind in TimelineKind.allCases {
      let query = QueryIdentity(account: account, timeline: kind)
      #if canImport(UIKit)
        #expect(
          TimelinePageView.usesUIKitCollectionContainer(for: query) == migrated.contains(kind))
      #else
        #expect(TimelinePageView.usesUIKitCollectionContainer(for: query) == false)
      #endif
    }
  }

  @Test func stickySectionPolicyPinsOnlyPastNaturalTopAndTracksVisibleTop() {
    let naturalY: CGFloat = 240
    let stickyHeight: CGFloat = 56

    // Overscroll & at-top stay at naturalY (unpinned).
    #expect(!TimelineStickySectionPolicy.isPinned(naturalY: naturalY, visibleTop: -40))
    #expect(TimelineStickySectionPolicy.displayY(naturalY: naturalY, visibleTop: -40) == 240)
    #expect(
      TimelineStickySectionPolicy.pinnedOverlayHeight(
        naturalY: naturalY, stickyHeight: stickyHeight, visibleTop: 0) == 0)

    // Scrolling partway down the header keeps it at naturalY.
    #expect(!TimelineStickySectionPolicy.isPinned(naturalY: naturalY, visibleTop: 240))
    #expect(TimelineStickySectionPolicy.displayY(naturalY: naturalY, visibleTop: 240) == 240)

    // Past naturalY pins at visibleTop and reports overlay height.
    #expect(TimelineStickySectionPolicy.isPinned(naturalY: naturalY, visibleTop: 310))
    #expect(TimelineStickySectionPolicy.displayY(naturalY: naturalY, visibleTop: 310) == 310)
    #expect(
      TimelineStickySectionPolicy.pinnedOverlayHeight(
        naturalY: naturalY, stickyHeight: stickyHeight, visibleTop: 310) == 56)
  }

  @Test func entityHeaderTitlePolicyDrivesTitleFromActualHeaderVisibility() {
    let shortHeader = CGRect(x: 0, y: 0, width: 390, height: 110)
    let tallHeader = CGRect(x: 0, y: 0, width: 390, height: 420)

    // Short header scrolls out at 110 pt (not 180 pt).
    #expect(
      !TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: true, headerFrame: shortHeader, visibleTop: 80))
    #expect(
      TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: true, headerFrame: shortHeader, visibleTop: 110))

    // Tall header stays visible at 220 pt (past old 180 pt threshold) and scrolls out at 420 pt.
    #expect(
      !TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: true, headerFrame: tallHeader, visibleTop: 220))
    #expect(
      TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: true, headerFrame: tallHeader, visibleTop: 420))

    // Non-entity pages or missing header never claim header scrolled out.
    #expect(
      !TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: false, headerFrame: shortHeader, visibleTop: 300))
    #expect(
      !TimelineEntityHeaderTitlePolicy.isHeaderScrolledOut(
        namesEntity: true, headerFrame: nil, visibleTop: 300))
  }

  @Test func sortAnchorStatePreservesLatestPositionAcrossPopularSwitch() {
    var state = TimelineSortAnchorState()
    let baseKey = TimelineLayoutCacheKey(
      width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    let rotatedKey = TimelineLayoutCacheKey(
      width: 844, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    let anchor = TimelineVisualAnchor(
      itemID: rowID("p8", timeline: .user), intraRowOffset: 34, intraRowFraction: 0.25)

    // Switching .latest -> .popular captures anchor and reports whether controls were pinned.
    let entered = state.transition(
      to: .popular, currentLatestAnchor: { anchor }, isAtTop: false, isPinned: true,
      currentLayoutKey: baseKey)
    #expect(entered == .enteredPopular(wasPinned: true))
    #expect(state.currentSort == .popular)
    #expect(state.savedLatestAnchor == anchor)

    // Repeated .popular update is a no-op.
    #expect(
      state.transition(
        to: .popular, currentLatestAnchor: { nil }, isAtTop: true, isPinned: false,
        currentLayoutKey: baseKey) == .none)

    // Switching back after rotation sets useFraction = true and clears saved state.
    let returned = state.transition(
      to: .latest, currentLatestAnchor: { nil }, isAtTop: false, isPinned: true,
      currentLayoutKey: rotatedKey)
    #expect(returned == .returnedToLatest(anchor: anchor, wasAtTop: false, useFraction: true))
    #expect(state.savedLatestAnchor == nil)
    #expect(state.currentSort == .latest)

    // Entering popular while at top remembers wasAtTop = true so returning lands at top.
    _ = state.transition(
      to: .popular, currentLatestAnchor: { anchor }, isAtTop: true, isPinned: false,
      currentLayoutKey: baseKey)
    let returnedTop = state.transition(
      to: .latest, currentLatestAnchor: { nil }, isAtTop: false, isPinned: true,
      currentLayoutKey: baseKey)
    #expect(returnedTop == .returnedToLatest(anchor: anchor, wasAtTop: true, useFraction: false))
  }

  @Test func missingRowVersionFallbackIsStableAcrossEvaluations() {
    let first = TimelinePageView.missingRowVersion
    let second = TimelinePageView.missingRowVersion
    #expect(first == second)
  }

  @Test @MainActor func hostedCellVisibilityEndDisplayIsIdempotentBetweenDisplayCycles() {
    let visibility = TimelineHostedCellVisibility()
    let id = UUID()
    var cleanupCount = 0
    visibility.registerOffscreenCleanup(id: id) { cleanupCount += 1 }

    // Calling endDisplay before the cell was ever displayed does not spuriously invoke cleanups.
    visibility.endDisplay()
    #expect(cleanupCount == 0)

    // Showing the cell and ending display invokes cleanups once, not on repeated inactive updates.
    visibility.update(displayed: true, fraction: 0.8)
    visibility.endDisplay()
    #expect(cleanupCount == 1)
    visibility.endDisplay()
    visibility.endDisplay()
    #expect(cleanupCount == 1)

    // Displaying again arms the next offscreen cleanup cycle.
    visibility.update(displayed: true, fraction: 0.6)
    visibility.endDisplay()
    #expect(cleanupCount == 2)
  }
}

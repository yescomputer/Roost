import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct HomeTimelinePolicyTests {
  private let accountA = AccountRef(id: AccountID(userID: "home-a"), sessionGeneration: 1)
  private let accountA2 = AccountRef(id: AccountID(userID: "home-a"), sessionGeneration: 2)
  private let accountB = AccountRef(id: AccountID(userID: "home-b"), sessionGeneration: 1)

  @Test func retentionKeepsBoundedLRUAndEvictsOldestWhileKeepingSavedAnchor() {
    var policy = HomeSegmentRetentionPolicy(limit: 4)
    let pins: Set<String> = ["pin-1", "pin-2", "pin-3"]

    _ = policy.synchronize(
      account: accountA, selected: .home(.ranked), availablePinIDs: pins, hidesForYou: false)
    let rankedAnchor = ViewportAnchor(entryID: "ranked-row-9", offset: 42)
    policy.recordAnchor(rankedAnchor, for: .home(.ranked), account: accountA)

    _ = policy.synchronize(
      account: accountA, selected: .home(.latest), availablePinIDs: pins, hidesForYou: false)
    _ = policy.synchronize(
      account: accountA, selected: .pinned("pin-1"), availablePinIDs: pins, hidesForYou: false)
    _ = policy.synchronize(
      account: accountA, selected: .pinned("pin-2"), availablePinIDs: pins, hidesForYou: false)
    #expect(
      policy.retainedOrder == [
        .home(.ranked), .home(.latest), .pinned("pin-1"), .pinned("pin-2"),
      ])

    // Visiting a 5th segment evicts least-recently-used `.home(.ranked)`, while its saved anchor
    // remains available for restoration on return.
    let overflow = policy.synchronize(
      account: accountA, selected: .pinned("pin-3"), availablePinIDs: pins, hidesForYou: false)
    #expect(!overflow.accountChanged)
    #expect(overflow.evicted == [.home(.ranked)])
    #expect(
      policy.retainedOrder == [
        .home(.latest), .pinned("pin-1"), .pinned("pin-2"), .pinned("pin-3"),
      ])
    #expect(policy.savedAnchor(for: .home(.ranked), account: accountA) == rankedAnchor)

    // Re-visiting `.home(.latest)` refreshes its recency without changing stable `ForEach` order.
    let beforeStable = policy.stableOrderedInstances(
      for: accountA, including: .pinned("pin-3"), availablePinIDs: pins, hidesForYou: false)
    _ = policy.synchronize(
      account: accountA, selected: .home(.latest), availablePinIDs: pins, hidesForYou: false)
    let afterStable = policy.stableOrderedInstances(
      for: accountA, including: .home(.latest), availablePinIDs: pins, hidesForYou: false)
    #expect(beforeStable == afterStable)
    #expect(policy.retainedOrder.last == .home(.latest))
  }

  @Test func retentionPrunesUnpinnedSegmentsAndHiddenForYou() {
    var policy = HomeSegmentRetentionPolicy(limit: 4)
    _ = policy.synchronize(
      account: accountA, selected: .home(.ranked), availablePinIDs: ["pin-1", "pin-2"],
      hidesForYou: false)
    policy.recordAnchor(
      ViewportAnchor(entryID: "p1", offset: 10), for: .pinned("pin-1"), account: accountA)
    _ = policy.synchronize(
      account: accountA, selected: .pinned("pin-1"), availablePinIDs: ["pin-1", "pin-2"],
      hidesForYou: false)

    // Removing pin-1 and hiding For You immediately evicts both and drops their saved anchors.
    let result = policy.synchronize(
      account: accountA, selected: .home(.latest), availablePinIDs: ["pin-2"], hidesForYou: true)
    #expect(Set(result.evicted) == [.home(.ranked), .pinned("pin-1")])
    #expect(policy.retainedOrder == [.home(.latest)])
    #expect(policy.savedAnchor(for: .pinned("pin-1"), account: accountA) == nil)
  }

  @Test func switchingAccountOrSessionGenerationClearsAllRetainedSegmentsAndAnchors() {
    var policy = HomeSegmentRetentionPolicy(limit: 4)
    _ = policy.synchronize(
      account: accountA, selected: .home(.ranked), availablePinIDs: ["pin-1"], hidesForYou: false)
    policy.recordAnchor(
      ViewportAnchor(entryID: "a-row", offset: 24), for: .home(.ranked), account: accountA)
    _ = policy.synchronize(
      account: accountA, selected: .pinned("pin-1"), availablePinIDs: ["pin-1"], hidesForYou: false)

    // Even before synchronize runs, stableOrderedInstances for accountB never leaks accountA feeds.
    let immediateB = policy.stableOrderedInstances(
      for: accountB, including: .home(.ranked), availablePinIDs: [], hidesForYou: false)
    #expect(immediateB == [HomeSegmentInstanceID(account: accountB, feed: .home(.ranked))])
    #expect(policy.savedAnchor(for: .home(.ranked), account: accountB) == nil)

    // Synchronizing accountB resets retained order and drops accountA anchors.
    let switchB = policy.synchronize(
      account: accountB, selected: .home(.ranked), availablePinIDs: [], hidesForYou: false)
    #expect(switchB.accountChanged)
    #expect(policy.retainedOrder == [.home(.ranked)])
    #expect(policy.savedAnchor(for: .home(.ranked), account: accountA) == nil)

    // A new session generation for the same account ID also resets state cleanly.
    policy.recordAnchor(
      ViewportAnchor(entryID: "b-row", offset: 12), for: .home(.ranked), account: accountB)
    let switchGen = policy.synchronize(
      account: accountA2, selected: .home(.latest), availablePinIDs: [], hidesForYou: false)
    #expect(switchGen.accountChanged)
    #expect(policy.retainedOrder == [.home(.latest)])
    #expect(policy.savedAnchor(for: .home(.ranked), account: accountB) == nil)
  }

  @Test func queryResolutionCoversBuiltInHomeFallbackAndAllPinnedTypes() {
    let customID = UUID()
    let pinned: [PinnedTimelineItem] = [
      PinnedTimelineItem(id: "p-list", title: "List", route: .list("list-42")),
      PinnedTimelineItem(id: "p-comm", title: "Community", route: .community("comm-9")),
      PinnedTimelineItem(id: "p-topic", title: "Topic", route: .topic("topic-7")),
      PinnedTimelineItem(id: "p-custom", title: "Custom", route: .customTimeline(customID)),
    ]

    let rankedQuery = QueryIdentity(
      account: accountA.id, timeline: .home, sort: "ranked", excludedTopicIDs: ["t1"])
    let fallbackQuery = QueryIdentity(
      account: accountA.id, timeline: .home, sort: "ranked", excludedTopicIDs: [])
    let latestQuery = QueryIdentity(account: accountA.id, timeline: .home, sort: "latest")

    // Normal For You + Following resolve independently by sort.
    let normalRanked = HomeSegmentQueryResolution.resolve(
      feed: .home(.ranked), account: accountA, pinned: pinned, preferencesReady: true,
      communitySort: .top,
      homeQuery: { $0 == .ranked ? rankedQuery : latestQuery },
      homeFallbackQuery: { _ in nil })
    #expect(
      normalRanked == HomeSegmentQueryResolution(query: rankedQuery, usesTopicFallback: false))

    // Unreadable topic exclusions fall back with notice flag set.
    let fallbackRanked = HomeSegmentQueryResolution.resolve(
      feed: .home(.ranked), account: accountA, pinned: pinned, preferencesReady: true,
      communitySort: .top,
      homeQuery: { _ in nil },
      homeFallbackQuery: { $0 == .ranked ? fallbackQuery : latestQuery })
    #expect(
      fallbackRanked == HomeSegmentQueryResolution(query: fallbackQuery, usesTopicFallback: true))

    // Pinned community waits until preferences are ready.
    let waitingComm = HomeSegmentQueryResolution.resolve(
      feed: .pinned("p-comm"), account: accountA, pinned: pinned, preferencesReady: false,
      communitySort: .top,
      homeQuery: { _ in nil }, homeFallbackQuery: { _ in nil })
    #expect(waitingComm.query == nil && !waitingComm.usesTopicFallback)

    let readyComm = HomeSegmentQueryResolution.resolve(
      feed: .pinned("p-comm"), account: accountA, pinned: pinned, preferencesReady: true,
      communitySort: .top,
      homeQuery: { _ in nil }, homeFallbackQuery: { _ in nil })
    #expect(
      readyComm.query
        == QueryIdentity(account: accountA.id, timeline: .community, owner: "comm-9", sort: "top"))

    // Pinned list, topic, and custom timeline resolve to their canonical queries.
    let listRes = HomeSegmentQueryResolution.resolve(
      feed: .pinned("p-list"), account: accountA, pinned: pinned, preferencesReady: false,
      communitySort: .latest, homeQuery: { _ in nil }, homeFallbackQuery: { _ in nil })
    #expect(
      listRes.query
        == QueryIdentity(account: accountA.id, timeline: .list, owner: "list-42", sort: "latest"))

    let topicRes = HomeSegmentQueryResolution.resolve(
      feed: .pinned("p-topic"), account: accountA, pinned: pinned, preferencesReady: false,
      communitySort: .latest, homeQuery: { _ in nil }, homeFallbackQuery: { _ in nil })
    #expect(
      topicRes.query == QueryIdentity(account: accountA.id, timeline: .topic, owner: "topic-7"))

    let customRes = HomeSegmentQueryResolution.resolve(
      feed: .pinned("p-custom"), account: accountA, pinned: pinned, preferencesReady: false,
      communitySort: .latest, homeQuery: { _ in nil }, homeFallbackQuery: { _ in nil })
    #expect(
      customRes.query
        == QueryIdentity(
          account: accountA.id, timeline: .custom, owner: customID.uuidString))
  }

  @Test func reselectionCommandTranslatesAllModesAnimationAndNonHomeRoot() {
    let midAnchor = ViewportAnchor(entryID: "row-12", offset: 36)
    var state = HomeReselectionState()

    // Non-Home root always scrolls to top without clearing Home new-post notice or refreshing.
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topAndRefresh, isHomeRoot: false, atTop: true, animating: false,
        anchor: midAnchor, reduceMotion: false)
        == .scrollToTop(animated: true, clearNewPosts: false, refreshLatest: false))
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topAndRefresh, isHomeRoot: false, atTop: false, animating: false,
        anchor: midAnchor, reduceMotion: true)
        == .scrollToTop(animated: false, clearNewPosts: false, refreshLatest: false))

    // Home root: topThenRefresh
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topThenRefresh, isHomeRoot: true, atTop: false, animating: false,
        anchor: midAnchor, reduceMotion: false)
        == .scrollToTop(animated: true, clearNewPosts: true, refreshLatest: false))
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topThenRefresh, isHomeRoot: true, atTop: true, animating: false,
        anchor: nil, reduceMotion: true)
        == .scrollToTop(animated: false, clearNewPosts: true, refreshLatest: true))

    // Home root: topAndRefresh ignored while programmatic scroll is animating
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topAndRefresh, isHomeRoot: true, atTop: false, animating: true,
        anchor: midAnchor, reduceMotion: false) == .none)
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topAndRefresh, isHomeRoot: true, atTop: false, animating: false,
        anchor: midAnchor, reduceMotion: false)
        == .scrollToTop(animated: true, clearNewPosts: true, refreshLatest: true))

    // Home root: topThenReturn saves anchor on top move and restores it on next tap at top once.
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topThenReturn, isHomeRoot: true, atTop: false, animating: false,
        anchor: midAnchor, reduceMotion: false)
        == .scrollToTop(animated: true, clearNewPosts: true, refreshLatest: false))
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topThenReturn, isHomeRoot: true, atTop: true, animating: false,
        anchor: nil, reduceMotion: false)
        == .restoreAnchor(midAnchor))
    #expect(
      HomeReselectionCommand.resolve(
        state: &state, mode: .topThenReturn, isHomeRoot: true, atTop: true, animating: false,
        anchor: nil, reduceMotion: false) == .none)
  }

  @Test func scrollControllerMetricsSanitizeInsetsAndTopThreshold() {
    #expect(HomeScrollControllerMetrics.isAtTop(contentOffsetY: -150, adjustedTopInset: 150))
    #expect(HomeScrollControllerMetrics.isAtTop(contentOffsetY: -148.5, adjustedTopInset: 150))
    #expect(!HomeScrollControllerMetrics.isAtTop(contentOffsetY: -145, adjustedTopInset: 150))
    #expect(HomeScrollControllerMetrics.isAtTop(contentOffsetY: .nan, adjustedTopInset: 150))

    #expect(HomeScrollControllerMetrics.sanitizedInsetHeight(.nan) == 0)
    #expect(HomeScrollControllerMetrics.sanitizedInsetHeight(0.3) == 0)
    #expect(HomeScrollControllerMetrics.sanitizedInsetHeight(48) == 48)
    #expect(
      HomeScrollControllerMetrics.combinedTopAdditionalInset(
        extraTop: 48, statusBars: 32, typeControls: 0.2) == 80)
  }
}

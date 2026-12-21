import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// Choosing Following's order: the request each order sends, the Home page each order keeps,
/// and the account the choice belongs to.
@MainActor
struct FollowingOrderTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-reader"), sessionGeneration: 1)
  private let other = AccountRef(id: AccountID(userID: "fixture-other"), sessionGeneration: 1)
  private var latest: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }
  private var popular: QueryIdentity { TimelineQuery.followingPopular(account: owner.id).cacheKey }

  @Test func followingShowsThePageOfTheChosenOrder() {
    #expect(HomeFeed.home(.latest, following: .latest) == .home(.latest))
    #expect(HomeFeed.home(.latest, following: .popular) == .followingPopular)
    #expect(HomeFeed.home(.ranked, following: .popular) == .home(.ranked))
    var queried: [(HomeTimelineSort, FollowingTimelineOrder)] = []
    let resolved = HomeSegmentQueryResolution.resolve(
      feed: .followingPopular, account: owner, pinned: [], preferencesReady: true,
      communitySort: .latest,
      homeQuery: { sort, order in
        queried.append((sort, order))
        return sort == .latest && order == .popular ? popular : latest
      },
      homeFallbackQuery: { _, _ in nil })
    #expect(resolved.query == popular && !resolved.usesTopicFallback)
    #expect(queried.count == 1 && queried[0] == (.latest, .popular))
  }

  @Test func switchingKeepsLatestAndReadsPopularAfreshEachTime() {
    var policy = HomeSegmentRetentionPolicy()
    // Opening Home on Popular restores what was saved; it does not read just because it opened.
    #expect(!policy.readsOnOpen(.followingPopular, account: owner))
    policy.synchronize(
      account: owner, selected: .followingPopular, availablePinIDs: [], hidesForYou: false,
      followingOrder: .popular)
    #expect(!policy.readsOnOpen(.followingPopular, account: owner))
    // Choosing Latest drops Popular's page and its position.
    policy.recordAnchor(
      ViewportAnchor(entryID: "p2", offset: 10), for: .followingPopular, account: owner)
    let toLatest = policy.synchronize(
      account: owner, selected: .home(.latest), availablePinIDs: [], hidesForYou: false,
      followingOrder: .latest)
    #expect(toLatest.evicted == [.followingPopular])
    #expect(policy.savedAnchor(for: .followingPopular, account: owner) == nil)
    let latestAnchor = ViewportAnchor(entryID: "l9", offset: 24)
    policy.recordAnchor(latestAnchor, for: .home(.latest), account: owner)
    // Choosing Popular again reads it afresh, from the top; Latest stays kept with its position.
    #expect(policy.readsOnOpen(.followingPopular, account: owner))
    let toPopular = policy.synchronize(
      account: owner, selected: .followingPopular, availablePinIDs: [], hidesForYou: false,
      followingOrder: .popular)
    #expect(toPopular.evicted.isEmpty)
    #expect(policy.retainedOrder == [.home(.latest), .followingPopular])
    #expect(policy.savedAnchor(for: .home(.latest), account: owner) == latestAnchor)
    #expect(policy.readsOnOpen(.followingPopular, account: owner))
    let instances = policy.stableOrderedInstances(
      for: owner, including: .followingPopular, availablePinIDs: [], hidesForYou: false,
      followingOrder: .popular)
    #expect(instances.map(\.feed) == [.home(.latest), .followingPopular])
    // Back on Latest, only Latest's own position comes back.
    policy.synchronize(
      account: owner, selected: .home(.latest), availablePinIDs: [], hidesForYou: false,
      followingOrder: .latest)
    #expect(policy.savedAnchor(for: .home(.latest), account: owner) == latestAnchor)
    #expect(policy.retainedOrder == [.home(.latest)])
    // Another account starts over: nothing kept, and its opening page restores as usual.
    #expect(policy.savedAnchor(for: .home(.latest), account: other) == nil)
    #expect(!policy.readsOnOpen(.followingPopular, account: other))
    let switched = policy.synchronize(
      account: other, selected: .followingPopular, availablePinIDs: [], hidesForYou: false,
      followingOrder: .popular)
    #expect(switched.accountChanged && policy.retainedOrder == [.followingPopular])
    #expect(!policy.readsOnOpen(.followingPopular, account: other))
  }

  @Test func popularOpensAtItsTopAndNeverRefreshesByItself() {
    #expect(TimelinePageModel.opensAtLatest(popular))
    #expect(!TimelinePageModel.opensAtLatest(latest))
  }

  @Test func theChoiceBelongsToEachAccount() async throws {
    let prefs = PreferencesModel(store: PrivacyPreferencesStore())
    prefs.select(owner)
    try await waitFor { prefs.accountState == .ready }
    #expect(prefs.followingOrder(for: owner) == .latest)
    #expect(prefs.homeQuery(for: owner, sort: .latest, order: .latest) == latest)
    prefs.set(.followingOrder, value: "popular", owner: owner)
    #expect(prefs.followingOrder(for: owner) == .popular)
    #expect(prefs.homeQuery(for: owner, sort: .latest, order: .popular) == popular)
    // Latest's own query does not depend on the choice.
    #expect(prefs.homeQuery(for: owner, sort: .latest) == latest)
    await prefs.flush()
    prefs.select(other)
    try await waitFor { prefs.accountState == .ready }
    #expect(prefs.followingOrder(for: other) == .latest)
    #expect(prefs.followingOrder(for: owner) == .latest)
    #expect(prefs.homeQuery(for: owner, sort: .latest, order: .popular) == nil)
    #expect(
      prefs.homeQuery(for: other, sort: .latest, order: .popular)
        == TimelineQuery.followingPopular(account: other.id).cacheKey)
    prefs.select(owner)
    try await waitFor { prefs.accountState == .ready }
    #expect(prefs.followingOrder(for: owner) == .popular)
  }

  private func waitFor(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    try #require(condition())
  }
}

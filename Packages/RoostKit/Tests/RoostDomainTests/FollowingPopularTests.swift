import Foundation
import RoostIdentity
import Testing

@testable import RoostDomain

/// Following in X's popular order: its own query beside Following newest first, kept in the
/// order X returns, replaced on every refresh and extended only by its own further pages.
struct FollowingPopularTests {
  private let account = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private var latest: QueryIdentity {
    TimelineQuery.home(account: account.id, sort: .latest).cacheKey
  }
  private var popular: QueryIdentity {
    TimelineQuery.followingPopular(account: account.id).cacheKey
  }

  @Test func eachOrderHasItsOwnQueryAndLatestKeepsItsIdentity() {
    // The identity Following newest first always had: same cache key, cursors and position.
    #expect(latest == QueryIdentity(account: account.id, timeline: .home, sort: "latest"))
    #expect(popular == QueryIdentity(account: account.id, timeline: .home, sort: "popular"))
    #expect(popular != latest)
    #expect(TimelineQuery(popular) == .followingPopular(account: account.id))
    #expect(TimelineQuery(latest) == .home(account: account.id, sort: .latest))
    #expect(popular.isFollowingPopular && !latest.isFollowingPopular)
    let ranked = TimelineQuery.home(account: account.id, sort: .ranked).cacheKey
    #expect(!ranked.isFollowingPopular && ranked != popular)
    // Popular never takes topic choices, an owner or a filter.
    #expect(
      TimelineQuery(
        QueryIdentity(
          account: account.id, timeline: .home, sort: "popular", excludedTopicIDs: ["t"])
      ) == nil)
    #expect(
      TimelineQuery(
        QueryIdentity(account: account.id, timeline: .home, sort: "popular", filter: "x"))
        == nil)
    // The preference is per account and starts at Latest.
    #expect(PreferenceKey.followingOrder.descriptor.defaultValue == "latest")
    #expect(!PreferenceKey.followingOrder.isDevice)
    #expect(PreferenceKey.followingOrder.descriptor.accepts("popular"))
    #expect(!PreferenceKey.followingOrder.descriptor.accepts("ranked"))
    #expect(PreferenceGroup.portableKeys.contains(.followingOrder))
  }

  @Test func hiddenPostTypesApplyToFollowingInBothOrders() throws {
    let filters = try #require(TimelineContentFilters().setting([.replies], for: latest))
    #expect(filters.hidden(in: popular) == [.replies])
    let ranked = TimelineQuery.home(account: account.id, sort: .ranked).cacheKey
    #expect(filters.hidden(in: ranked).isEmpty)
  }

  @Test func furtherPagesKeepTheRankingAndDropRepeatsWithoutSortingByTime() throws {
    var state = TimelineState(query: popular)
    // X ranks an older post first; Roost never reorders by time or sort index.
    state.entries = [
      entry("b", query: popular, sort: "1"), entry("a", query: popular, sort: "9"),
      entry("c", query: popular, sort: "5"),
    ]
    let page = [
      entry("a", query: popular, sort: "updated"), entry("d", query: popular, sort: "0"),
      entry("e", query: popular, sort: "99"),
    ]
    let next = try TimelineReducer.apply(
      TimelinePatch(query: popular, direction: .append, instructions: [.add(page)], cursors: [:]),
      to: state)
    #expect(next.entries.map(\.id.entryID) == ["b", "a", "c", "d", "e"])
    #expect(next.entries[1].sortIndex == "updated")
    // Newest first keeps its old behaviour: a repeated entry moves to the page it came with.
    var newest = TimelineState(query: latest)
    newest.entries = ["b", "a", "c"].map { entry($0, query: latest) }
    let older = try TimelineReducer.apply(
      TimelinePatch(
        query: latest, direction: .append,
        instructions: [.add(["a", "d"].map { entry($0, query: latest) })], cursors: [:]),
      to: newest)
    #expect(older.entries.map(\.id.entryID) == ["b", "c", "a", "d"])
  }

  @Test func appendedEntriesDropOnlyWhenEveryPostIsAlreadyShownWithoutMovingEarlierRows() throws {
    for target in [popular, latest] {
      var state = TimelineState(query: target)
      state.entries = [
        entry("tweet-a", query: target, post: "a"),
        entry("tweet-b", query: target, post: "b"),
      ]
      state.viewport = ViewportAnchor(entryID: "tweet-a", offset: 18)

      let duplicateSingle = entry("alt-tweet-a", query: target, post: "a")
      let duplicateModuleSingle = module("conv-a-only", query: target, posts: ["a"])
      let duplicateModulePair = module("conv-ab", query: target, posts: ["a", "b"])
      let partialConversation = module("conv-a-reply", query: target, posts: ["a", "reply-1"])
      let moduleWithShowMore = TimelineEntry(
        id: EntryIdentity(query: target, entryID: "conv-a-more"), sortIndex: "opaque",
        content: .module([
          TimelineModuleItem(
            id: "a", content: .post(.present(PostIdentity(postID: "a")), repost: nil)),
          TimelineModuleItem(
            id: "more",
            content: .cursor(.showMore("conv-a-more"), TimelineCursor(token: "more-1"))),
        ]))

      let first = try TimelineReducer.apply(
        TimelinePatch(
          query: target, direction: .append,
          instructions: [
            .add([
              duplicateSingle, duplicateModuleSingle, duplicateModulePair, partialConversation,
              moduleWithShowMore,
            ])
          ], cursors: [:]),
        to: state)

      // Fully shown entries under new identities are dropped; partially new conversations and
      // modules with non-post controls stay intact without moving or removing earlier rows.
      #expect(
        first.entries.map(\.id.entryID) == [
          "tweet-a", "tweet-b", "conv-a-reply", "conv-a-more",
        ])
      #expect(first.entries[2] == partialConversation)
      #expect(first.viewport == ViewportAnchor(entryID: "tweet-a", offset: 18))
      #expect(first.effect == .none)

      // A later single entry repeating a post already shown inside a conversation module is
      // dropped, while same-identity entries keep their existing update behaviour.
      let second = try TimelineReducer.apply(
        TimelinePatch(
          query: target, direction: .append,
          instructions: [
            .add([
              entry("tweet-reply-1", query: target, post: "reply-1"),
              entry("tweet-b", query: target, sort: "updated", post: "b"),
              entry("tweet-c", query: target, post: "c"),
            ])
          ], cursors: [:]),
        to: first)

      if target.isFollowingPopular {
        #expect(
          second.entries.map(\.id.entryID) == [
            "tweet-a", "tweet-b", "conv-a-reply", "conv-a-more", "tweet-c",
          ])
        #expect(second.entries[1].sortIndex == "updated")
      } else {
        #expect(
          second.entries.map(\.id.entryID) == [
            "tweet-a", "conv-a-reply", "conv-a-more", "tweet-b", "tweet-c",
          ])
      }
    }
  }

  @Test func appendedEntryDeduplicationRespectsRepostsAndUnavailablePlaceholders() throws {
    var state = TimelineState(query: popular)
    let repost = RepostContext(
      outerPost: PostIdentity(postID: "repost-1"), actor: nil,
      original: .present(PostIdentity(postID: "orig-1")))
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: popular, entryID: "entry-repost-1"), sortIndex: "2",
        content: .item(.post(.present(PostIdentity(postID: "repost-1")), repost: repost))),
      TimelineEntry(
        id: EntryIdentity(query: popular, entryID: "entry-tombstone"), sortIndex: "1",
        content: .item(
          .post(.tombstone(PostIdentity(postID: "orig-2"), text: nil), repost: nil))),
    ]

    let sameRepostNewEntry = TimelineEntry(
      id: EntryIdentity(query: popular, entryID: "entry-repost-dup"), sortIndex: "0",
      content: .item(.post(.present(PostIdentity(postID: "repost-1")), repost: repost)))
    let directOriginal = entry("entry-orig-1", query: popular, post: "orig-1")
    let presentAfterTombstone = entry("entry-orig-2", query: popular, post: "orig-2")

    let next = try TimelineReducer.apply(
      TimelinePatch(
        query: popular, direction: .append,
        instructions: [.add([sameRepostNewEntry, directOriginal, presentAfterTombstone])],
        cursors: [:]),
      to: state)

    // Exact same repost under a new entry ID is dropped; direct original stays so hiding reposts
    // in projection never hides the post, and a present post is not dropped for a tombstone.
    #expect(
      next.entries.map(\.id.entryID) == [
        "entry-repost-1", "entry-tombstone", "entry-orig-1", "entry-orig-2",
      ])
  }

  @Test func refreshReplacesTheListAndReturnsToTheTopWhateverAskedForIt() async throws {
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: popular, account: account)
    let first = try await store.begin(.refresh, binding: page)
    #expect(first.showLatest && first.cursor == nil)
    try await commit(
      store, first, [.add(["a", "b"].map { entry($0, query: popular) })],
      cursors: [.top: .value(TimelineCursor(token: "top-1")), .bottom: .value(cursor("bottom-1"))])
    try await store.setViewport(ViewportAnchor(entryID: "b", offset: 40), binding: page)
    // An automatic or explicit refresh alike: the new ranking replaces the old one.
    let refresh = try await store.begin(.refresh, binding: page, showLatest: false)
    #expect(refresh.showLatest && refresh.cursor == nil)
    try await commit(
      store, refresh, [.add(["b", "x", "a"].map { entry($0, query: popular) })],
      cursors: [.bottom: .value(cursor("bottom-2"))])
    let state = try await store.snapshot(page).state
    #expect(state.entries.map(\.id.entryID) == ["b", "x", "a"])
    #expect(state.viewport == nil && state.effect == .fallback(nil))
    #expect(state.lastRefresh?.showLatest == true)
    #expect(state.cursors[.bottom] == cursor("bottom-2"))
  }

  @Test func aFailedRefreshKeepsTheListAndOffersItAgain() async throws {
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: popular, account: account)
    let first = try await store.begin(.refresh, binding: page)
    try await commit(
      store, first, [.add(["a", "b"].map { entry($0, query: popular) })],
      cursors: [.bottom: .value(cursor("bottom-1"))])
    let before = try await store.snapshot(page).state
    let refresh = try await store.begin(.refresh, binding: page)
    await store.fail(refresh, reason: .transport)
    let failed = try await store.snapshot(page).state
    #expect(failed.entries == before.entries && failed.cursors == before.cursors)
    #expect(failed.loads[.refresh] == .failed(.transport))
    #expect(failed.lastRefresh?.startedAt == before.lastRefresh?.startedAt)
    // Retrying is a new refresh of its own.
    let retry = try await store.begin(.refresh, binding: page)
    try await commit(store, retry, [.add([entry("c", query: popular)])])
    #expect(try await store.snapshot(page).state.entries.map(\.id.entryID) == ["c"])
  }

  @Test func aFurtherPageArrivingDuringARefreshIsNotTakenAsItsResult() async throws {
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: popular, account: account)
    let first = try await store.begin(.refresh, binding: page)
    try await commit(
      store, first, [.add(["a", "b"].map { entry($0, query: popular) })],
      cursors: [.bottom: .value(cursor("bottom-1"))])
    // Started before the refresh: the refresh's new generation supersedes it.
    let early = try await store.begin(.append, binding: page)
    let refresh = try await store.begin(.refresh, binding: page)
    await #expect(throws: OwnershipError.self) {
      try await commit(store, early, [.add([entry("old-page", query: popular)])])
    }
    // Started while the refresh runs, from the old ranking's cursor, and arriving after it.
    let late = try await store.begin(.append, binding: page)
    #expect(late.cursor == cursor("bottom-1"))
    try await commit(
      store, refresh, [.add(["x", "y"].map { entry($0, query: popular) })],
      cursors: [.bottom: .value(cursor("bottom-2"))])
    await #expect(throws: OwnershipError.self) {
      try await commit(store, late, [.add([entry("old-page", query: popular)])])
    }
    let state = try await store.snapshot(page).state
    #expect(state.entries.map(\.id.entryID) == ["x", "y"])
    #expect(state.lastRefresh?.showLatest == true)
    // A page from the new ranking's own cursor extends it.
    let next = try await store.begin(.append, binding: page)
    try await commit(store, next, [.add([entry("x", query: popular), entry("z", query: popular)])])
    #expect(try await store.snapshot(page).state.entries.map(\.id.entryID) == ["x", "y", "z"])
  }

  @Test func ordersSharingAFirstPostStaySeparateWhenLatestAnswersLate() async throws {
    let store = TimelineStore()
    let newest = try await store.bind(slotID: UUID(), query: latest, account: account)
    let ranked = try await store.bind(slotID: UUID(), query: popular, account: account)
    let latestFirst = try await store.begin(.refresh, binding: newest)
    try await commit(
      store, latestFirst, [.add(["same", "l2"].map { entry($0, query: latest) })],
      cursors: [.bottom: .value(cursor("latest-bottom"))])
    try await store.setViewport(ViewportAnchor(entryID: "l2", offset: 12), binding: newest)
    let olderLatest = try await store.begin(.append, binding: newest)
    let popularFirst = try await store.begin(.refresh, binding: ranked)
    try await commit(
      store, popularFirst, [.add(["same", "p2", "p3"].map { entry($0, query: popular) })],
      cursors: [.bottom: .value(cursor("popular-bottom"))])
    // Latest's further page answers after Popular's first page: it stays in Latest.
    try await commit(store, olderLatest, [.add(["l3"].map { entry($0, query: latest) })])
    let popularState = try await store.snapshot(ranked).state
    #expect(popularState.entries.map(\.id.entryID) == ["same", "p2", "p3"])
    #expect(popularState.cursors[.bottom] == cursor("popular-bottom"))
    let latestState = try await store.snapshot(newest).state
    #expect(latestState.entries.map(\.id.entryID) == ["same", "l2", "l3"])
    // Latest's own reading position is untouched by Popular.
    #expect(latestState.viewport == ViewportAnchor(entryID: "l2", offset: 12))
    // An entry of one order is refused by the other.
    await #expect(throws: TimelineError.self) {
      let append = try await store.begin(.append, binding: ranked)
      try await commit(store, append, [.add([entry("l4", query: latest)])])
    }
  }

  @Test func eachAccountKeepsItsOwnPopularTimeline() async throws {
    let other = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    let mine = TimelineQuery.followingPopular(account: account.id).cacheKey
    let theirs = TimelineQuery.followingPopular(account: other.id).cacheKey
    #expect(mine != theirs)
    let store = TimelineStore()
    let page = try await store.bind(slotID: UUID(), query: mine, account: account)
    let otherPage = try await store.bind(slotID: UUID(), query: theirs, account: other)
    let first = try await store.begin(.refresh, binding: page)
    try await commit(store, first, [.add([entry("a", query: mine)])])
    #expect(try await store.snapshot(otherPage).state.entries.isEmpty)
    // A page of one account is never committed to the other's timeline.
    let theirsFirst = try await store.begin(.refresh, binding: otherPage)
    await #expect(throws: TimelineError.self) {
      try await commit(store, theirsFirst, [.add([entry("b", query: mine)])])
    }
    #expect(try await store.snapshot(page).state.entries.map(\.id.entryID) == ["a"])
  }

  private func cursor(_ token: String) -> TimelineCursor { TimelineCursor(token: token) }

  private func entry(
    _ id: String, query: QueryIdentity, sort: String = "opaque", post: String? = nil
  ) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: id), sortIndex: sort,
      content: .item(.post(.present(PostIdentity(postID: post ?? id)), repost: nil)))
  }

  private func module(_ id: String, query: QueryIdentity, posts: [String]) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: id), sortIndex: "opaque",
      content: .module(
        posts.map { postID in
          TimelineModuleItem(
            id: "\(id)-\(postID)",
            content: .post(.present(PostIdentity(postID: postID)), repost: nil))
        }))
  }

  private func commit(
    _ store: TimelineStore, _ ticket: TimelineLoadTicket, _ instructions: [TimelineInstruction],
    cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
  ) async throws {
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction, instructions: instructions,
          cursors: cursors), issues: []), ticket: ticket, lease: lease)
  }
}

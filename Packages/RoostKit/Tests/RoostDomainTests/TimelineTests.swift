import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct TimelineTests {
  @Test func homeWindowBoundsRefreshAndPaginationWithoutReusingDiscardedCursors() throws {
    var state = TimelineState(query: query)
    state.entries = (0..<500).map { entry("entry-\($0)") }
    state.cursors = [.top: TimelineCursor(token: "top"), .bottom: TimelineCursor(token: "bottom")]
    state.viewport = ViewportAnchor(entryID: "entry-490", offset: 17)
    var newest = state
    TimelineWindow.trim(&newest)
    #expect(newest.entries.count == 300 && newest.entries.first?.id.entryID == "entry-0")
    #expect(newest.cursors[.bottom] == nil)
    TimelineWindow.trim(&state, direction: .append)
    #expect(state.entries.count == 300 && state.entries.first?.id.entryID == "entry-200")
    #expect(state.entries.contains { $0.id.entryID == "entry-490" })
    #expect(state.cursors[.top] == nil && state.cursors[.bottom]?.token == "bottom")
  }
  @Test func appendingOldPostsDoesNotRenewFirstPageFreshness() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    let first = try await store.begin(.refresh, binding: page)
    let stale = Date().addingTimeInterval(-601)
    try await commit(
      store, first, [.add([entry("head")])],
      cursors: [.bottom: .value(TimelineCursor(token: "older"))], now: stale)
    let append = try await store.begin(.append, binding: page)
    try await commit(store, append, [.add([entry("older")])])
    let state = try await store.snapshot(page).state
    #expect(state.entries.count == 2)
    #expect(state.fetchedAt == stale)
    #expect(try await store.archive(page).fetchedAt == stale)
    let refresh = try await store.begin(.refresh, binding: page)
    try await commit(store, refresh, [.add([entry("new")])])
    #expect(try await store.snapshot(page).state.fetchedAt != stale)
  }
  @Test func recommendationRefreshKeepsExistingOrderAndUpdatesOverlappingEntries() throws {
    let feed = QueryIdentity(account: account.id, timeline: .home, sort: "ranked")
    var state = TimelineState(query: feed)
    state.entries = ["first", "second"].map { entry($0, query: feed) }
    state.viewport = ViewportAnchor(entryID: "second", offset: 30)
    let incoming = ["second", "third", "first"].map { entry($0, query: feed, sort: "updated") }
    let refreshed = try TimelineReducer.apply(
      TimelinePatch(query: feed, direction: .refresh, instructions: [.add(incoming)], cursors: [:]),
      to: state)
    #expect(refreshed.entries.map(\.id.entryID) == ["third", "first", "second"])
    #expect(refreshed.entries.allSatisfy { $0.sortIndex == "updated" })
    #expect(refreshed.viewport == state.viewport)
    let replaced = try TimelineReducer.apply(
      TimelinePatch(
        query: feed, direction: .refresh, instructions: [.clear, .add(incoming)], cursors: [:]),
      to: state)
    #expect(replaced.entries.map(\.id) == incoming.map(\.id))
  }

  @Test func automaticHomeRefreshPreservesTheCurrentWindowAndBottom() throws {
    var state = TimelineState(query: query)
    state.entries = [entry("old")]
    state.viewport = ViewportAnchor(entryID: "old", offset: 12)
    state.cursors[.bottom] = TimelineCursor(token: "old-bottom")
    let result = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .refresh,
        instructions: [.add([entry("new")])],
        cursors: [.bottom: .value(TimelineCursor(token: "new-bottom"))]), to: state)
    #expect(result.entries.map(\.id.entryID) == ["new", "old"])
    #expect(result.cursors[.bottom]?.token == "old-bottom")
    #expect(result.effect == .preserve(ViewportAnchor(entryID: "old", offset: 12)))
  }
  @Test func oldHomeArchiveAndOtherTimelinesUseTheSameBudgetBeforeReplay() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    var state = TimelineState(query: query)
    state.entries = (0..<2682).map { entry("entry-\($0)") }
    state.fetchedAt = Date()
    state.viewport = ViewportAnchor(entryID: "entry-2600", offset: 50)
    state.cursors[.bottom] = TimelineCursor(token: "old-bottom")
    let archive = TimelineArchive(
      snapshot: TimelineSnapshot(binding: page, state: state, posts: [:], users: [:]))
    let bounded = archive.boundedWindow()
    #expect(bounded.entries.count == 300 && bounded.viewport == nil)
    #expect(bounded.fetchedAt == nil && bounded.cursors[.bottom] == nil)
    let replay = try await store.beginReplay(page)
    try await store.replay(archive, ticket: replay)
    #expect(try await store.snapshot(page).state.entries.count == 300)
    let bookmarks = QueryIdentity(account: account.id, timeline: .bookmarks)
    var other = TimelineState(query: bookmarks)
    other.entries = (0..<500).map { entry("bookmark-\($0)", query: bookmarks) }
    TimelineWindow.trim(&other)
    #expect(other.entries.count == 300 && other.cursors[.bottom] == nil)
  }
  @Test func explicitLatestRefreshResetsAnchorOnlyAfterOwnedResponse() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    let first = try await store.begin(.refresh, binding: page)
    try await commit(
      store, first, [.add([entry("old")])],
      cursors: [.top: .value(TimelineCursor(token: "top-1"))])
    try await store.setViewport(ViewportAnchor(entryID: "old", offset: 25), binding: page)
    let refresh = try await store.begin(.refresh, binding: page, showLatest: true)
    #expect(refresh.cursor == nil && refresh.showLatest)
    #expect(try await store.snapshot(page).state.viewport?.offset == 25)
    let lease = RequestLease(
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: refresh.generation)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.add([entry("new"), entry("old")])], cursors: [:]), issues: []),
      ticket: refresh, lease: lease)
    let updated = try await store.snapshot(page).state
    #expect(updated.viewport == nil && updated.effect == .fallback(nil))
    #expect(updated.lastRefresh?.showLatest == true)
  }

  @Test
  func showLatestRefreshOmitsTopCursorPreservesPostsOnCursorOnlyDeltaAndReplacesOnFullPage()
    async throws
  {
    let store = TimelineStore()
    let page = try await binding(store)
    let initial = try await store.begin(.refresh, binding: page)
    try await commit(
      store, initial, [.add([entry("old-1"), entry("old-2")])],
      cursors: [
        .top: .value(TimelineCursor(token: "top-1")),
        .bottom: .value(TimelineCursor(token: "bottom-1")),
      ])
    try await store.setViewport(ViewportAnchor(entryID: "old-2", offset: 25), binding: page)

    // Non-refresh directions reject showLatest.
    await #expect(throws: TimelineError.wrongQuery) {
      _ = try await store.begin(.append, binding: page, showLatest: true)
    }

    // Normal refresh still attaches the Top cursor.
    let normal = try await store.begin(.refresh, binding: page)
    #expect(normal.cursor == TimelineCursor(token: "top-1") && !normal.showLatest)

    // showLatest refresh omits the Top cursor to ask for a full first page.
    let cursorOnlyAdd = try await store.begin(.refresh, binding: page, showLatest: true)
    #expect(cursorOnlyAdd.cursor == nil && cursorOnlyAdd.showLatest)
    let topCursorEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "cursor-top-2"), sortIndex: "999",
      content: .item(.cursor(.top, TimelineCursor(token: "top-2"))))
    let bottomCursorEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "cursor-bottom-empty"), sortIndex: "0",
      content: .item(.cursor(.bottom, TimelineCursor(token: "bottom-empty"))))
    try await commit(
      store, cursorOnlyAdd, [.add([topCursorEntry, bottomCursorEntry])],
      cursors: [
        .top: .value(TimelineCursor(token: "top-2")),
        .bottom: .value(TimelineCursor(token: "bottom-empty")),
      ])
    let afterCursorOnlyAdd = try await store.snapshot(page).state
    #expect(afterCursorOnlyAdd.entries.map(\.id.entryID) == ["old-1", "old-2"])
    #expect(afterCursorOnlyAdd.viewport == nil && afterCursorOnlyAdd.effect == .fallback(nil))
    #expect(afterCursorOnlyAdd.lastRefresh?.showLatest == true)
    #expect(afterCursorOnlyAdd.cursors[.top] == TimelineCursor(token: "top-2"))
    #expect(afterCursorOnlyAdd.cursors[.bottom] == TimelineCursor(token: "bottom-1"))

    // Cursor-only TimelineReplaceEntry deltas also preserve existing posts.
    try await store.setViewport(ViewportAnchor(entryID: "old-1", offset: 12), binding: page)
    let cursorOnlyReplace = try await store.begin(.refresh, binding: page, showLatest: true)
    #expect(cursorOnlyReplace.cursor == nil && cursorOnlyReplace.showLatest)
    try await commit(
      store, cursorOnlyReplace,
      [
        .replace(
          "cursor-top-2",
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "cursor-top-3"), sortIndex: "999",
            content: .item(.cursor(.top, TimelineCursor(token: "top-3"))))),
        .replace(
          "cursor-bottom-empty",
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "cursor-bottom-empty-2"), sortIndex: "0",
            content: .item(.cursor(.bottom, TimelineCursor(token: "bottom-empty-2"))))),
      ],
      cursors: [
        .top: .value(TimelineCursor(token: "top-3")),
        .bottom: .value(TimelineCursor(token: "bottom-empty-2")),
      ])
    let afterCursorOnlyReplace = try await store.snapshot(page).state
    #expect(afterCursorOnlyReplace.entries.map(\.id.entryID) == ["old-1", "old-2"])
    #expect(
      afterCursorOnlyReplace.viewport == nil && afterCursorOnlyReplace.effect == .fallback(nil))
    #expect(afterCursorOnlyReplace.cursors[.top] == TimelineCursor(token: "top-3"))
    #expect(afterCursorOnlyReplace.cursors[.bottom] == TimelineCursor(token: "bottom-1"))

    // Subsequent showLatest refresh still omits the Top cursor and replaces cleanly on a full page.
    let fullPage = try await store.begin(.refresh, binding: page, showLatest: true)
    #expect(fullPage.cursor == nil && fullPage.showLatest)
    try await commit(
      store, fullPage, [.add([entry("new-1"), entry("new-2")])],
      cursors: [
        .top: .value(TimelineCursor(token: "top-4")),
        .bottom: .value(TimelineCursor(token: "bottom-4")),
      ])
    let replaced = try await store.snapshot(page).state
    #expect(replaced.entries.map(\.id.entryID) == ["new-1", "new-2"])
    #expect(replaced.viewport == nil && replaced.effect == .fallback(nil))
    #expect(replaced.lastRefresh?.showLatest == true)
    #expect(replaced.cursors[.top] == TimelineCursor(token: "top-4"))
    #expect(replaced.cursors[.bottom] == TimelineCursor(token: "bottom-4"))
  }

  @Test func snapshotEmptyResponseWithExplicitClearStillClearsExistingEntries() async throws {
    let store = TimelineStore()
    let bookmarksQuery = QueryIdentity(account: account.id, timeline: .bookmarks)
    let page = try await binding(store, query: bookmarksQuery)
    let initial = try await store.begin(.refresh, binding: page)
    try await commit(
      store, initial, [.clear, .add([entry("saved-1", query: bookmarksQuery)])],
      cursors: [.bottom: .value(TimelineCursor(token: "b-1"))])
    #expect(try await store.snapshot(page).state.entries.map(\.id.entryID) == ["saved-1"])

    let emptyCursor = TimelineEntry(
      id: EntryIdentity(query: bookmarksQuery, entryID: "cursor-bottom-empty"), sortIndex: "0",
      content: .item(.cursor(.bottom, TimelineCursor(token: "b-empty"))))
    let showLatestRefresh = try await store.begin(.refresh, binding: page, showLatest: true)
    #expect(showLatestRefresh.cursor == nil && showLatestRefresh.showLatest)
    try await commit(
      store, showLatestRefresh, [.clear, .add([emptyCursor])],
      cursors: [.bottom: .value(TimelineCursor(token: "b-empty"))])
    let emptied = try await store.snapshot(page).state
    #expect(emptied.entries.isEmpty)
    #expect(emptied.viewport == nil && emptied.effect == .fallback(nil))
    #expect(emptied.cursors[.bottom] == TimelineCursor(token: "b-empty"))
  }

  @Test func confirmedOwnProfileRejectsOlderReadsAndSupersededOwners() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    let pending = try await store.begin(.refresh, binding: page)
    var fresh = UserPatch(id: UserIdentity(userID: account.id.userID), fetchedAt: Date())
    fresh.name = .value("Confirmed")
    fresh.username = .value("owner")
    _ = try await store.applyOwnProfile(fresh, account: account)
    var old = fresh
    old.name = .value("Old")
    var entities = EntityDelta()
    entities.users = [old]
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "own-user"), sortIndex: "1",
                content: .item(.user(fresh.id)))
            ])
          ], cursors: [:]),
        issues: []), ticket: pending,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: pending.generation))
    #expect(try await store.snapshot(page).users[fresh.id]?.name == "Confirmed")
    let other = UserPatch(id: UserIdentity(userID: "another"), fetchedAt: Date())
    await #expect(throws: OwnershipError.superseded) {
      try await store.applyOwnProfile(other, account: account)
    }
    await store.synchronizeAccount(
      AccountRef(id: account.id, sessionGeneration: account.sessionGeneration + 1))
    await #expect(throws: OwnershipError.superseded) {
      try await store.applyOwnProfile(fresh, account: account)
    }
  }
  @Test func terminatedDirectoryDoesNotReopenWhenCursorsAreAddedLater() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    let first = try await store.begin(.refresh, binding: page)
    try await commit(
      store, first, [.clear, .terminate(.prepend), .terminate(.append), .add([entry("cursor")])],
      cursors: [.bottom: .value(TimelineCursor(token: "opaque"))])
    #expect(try await store.snapshot(page).state.loads[.append] == .exhausted)
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: page) }
  }
  @Test func remoteReadReceiptTracksStartAndLatestIssuesButIsNeverReplayed() async throws {
    let store = TimelineStore()
    let page = try await binding(store)
    let first = try await store.begin(.refresh, binding: page)
    let issue = DecodeIssue(path: ["pinned"], reason: .unknownType)
    try await commit(store, first, [.add([entry("a")])], issues: [issue])
    #expect(
      try await store.snapshot(page).state.lastRead
        == TimelineReadReceipt(startedAt: first.startedAt, issues: [issue]))
    let second = try await store.begin(.refresh, binding: page)
    try await commit(
      store, second, [.clear, .add([entry("b"), entry("a")])],
      cursors: [.bottom: .value(TimelineCursor(token: "older"))])
    let state = try await store.snapshot(page).state
    #expect(state.issues == [issue] && state.lastRead?.issues == [])
    #expect(state.lastRead?.startedAt == second.startedAt)
    let older = try await store.begin(.append, binding: page)
    try await commit(store, older, [])
    let paged = try await store.snapshot(page).state
    #expect(paged.lastRead?.startedAt == older.startedAt)
    #expect(paged.lastRefresh?.startedAt == second.startedAt)
    let archive = try await store.archive(page)
    let decoded = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONEncoder().encode(archive))
    let restored = TimelineStore()
    let newPage = try await binding(restored)
    let replay = try await restored.beginReplay(newPage)
    try await restored.replay(decoded, ticket: replay)
    let replayed = try await restored.snapshot(newPage).state
    #expect(replayed.lastRead == nil && replayed.lastRefresh == nil)
    #expect(replayed.entries.map(\.id.entryID) == ["b", "a"])
  }

  @Test func changingTopicExclusionsRejectsOldPagesCursorsAndCacheReplay() async throws {
    let store = TimelineStore()
    let slot = UUID()
    let original = try await store.bind(slotID: slot, query: query, account: account)
    let replay = try await store.beginReplay(original)
    try await seed(store, original)
    let oldArchive = try await store.archive(original)
    let append = try await store.begin(.append, binding: original)
    let excluded = QueryIdentity(
      account: account.id, timeline: .home, excludedTopicIDs: ["SYNTHETIC-TOPIC"])
    let filtered = try await store.bind(slotID: slot, query: excluded, account: account)
    let initial = try await store.snapshot(filtered)
    #expect(initial.state.entries.isEmpty && initial.state.cursors.isEmpty)
    await #expect(throws: OwnershipError.self) {
      try await commit(store, append, [.add([entry("late-unfiltered")])])
    }
    await #expect(throws: OwnershipError.self) {
      try await store.replay(oldArchive, ticket: replay)
    }
    let filteredReplay = try await store.beginReplay(filtered)
    await #expect(throws: OwnershipError.self) {
      try await store.replay(oldArchive, ticket: filteredReplay)
    }
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: filtered) }
    let load = try await store.begin(.refresh, binding: filtered)
    try await commit(
      store, load, [.add([entry("filtered", query: excluded)])],
      cursors: [.bottom: .value(TimelineCursor(token: "filtered-bottom"))])
    let filteredAppend = try await store.begin(.append, binding: filtered)
    #expect(filteredAppend.cursor?.token == "filtered-bottom")
    let reset = try await store.bind(slotID: slot, query: query, account: account)
    await #expect(throws: OwnershipError.self) {
      try await commit(store, filteredAppend, [.add([entry("late-filtered", query: excluded)])])
    }
    #expect(try await store.snapshot(reset).state.entries.isEmpty)
    let resetReplay = try await store.beginReplay(reset)
    try await store.replay(oldArchive, ticket: resetReplay)
    #expect(try await store.snapshot(reset).state.cursors[.bottom]?.token == "bottom")
  }

  @Test func cachedTerminatedTimelineDoesNotOfferAnotherPageAndLegacyCachesStillDecode()
    async throws
  {
    let source = TimelineStore()
    let original = try await binding(source)
    let load = try await source.begin(.refresh, binding: original)
    let label = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "label"), sortIndex: "1",
      content: .item(.label("Cached")))
    try await commit(
      source, load, [.add([label]), .terminate(.append)],
      cursors: [.bottom: .value(TimelineCursor(token: "opaque"))])
    let archive = try await source.archive(original)
    #expect(archive.exhaustedDirections == [.append])
    let encoded = try JSONEncoder().encode(archive)
    let decoded = try JSONDecoder().decode(TimelineArchive.self, from: encoded)
    let restored = TimelineStore()
    let page = try await binding(restored)
    let replay = try await restored.beginReplay(page)
    try await restored.replay(decoded, ticket: replay)
    await #expect(throws: TimelineError.self) { try await restored.begin(.append, binding: page) }
    #expect(try await restored.snapshot(page).state.loads[.append] == .exhausted)
    // The new optional field must not invalidate previously saved archives.
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "exhaustedDirections")
    let old = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(old.exhaustedDirections == nil)
  }
  private let account = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: account.id, timeline: .home) }

  private func entry(
    _ id: String, query: QueryIdentity? = nil, sort: String = "opaque", post: String? = nil
  ) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query ?? self.query, entryID: id), sortIndex: sort,
      content: .item(.post(.present(PostIdentity(postID: post ?? id)), repost: nil)))
  }
  private func gap(_ id: String, token: String = "gap-token") -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: id), sortIndex: "gap-sort",
      content: .item(.cursor(.gap(id), TimelineCursor(token: token))))
  }
  private func binding(_ store: TimelineStore, query: QueryIdentity? = nil) async throws
    -> TimelineBinding
  {
    try await store.bind(slotID: UUID(), query: query ?? self.query, account: account)
  }
  private func commit(
    _ store: TimelineStore, _ ticket: TimelineLoadTicket, _ instructions: [TimelineInstruction],
    cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:],
    entities: EntityDelta = EntityDelta(), issues: [DecodeIssue] = [], now: Date = Date()
  ) async throws {
    let lease = RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: ticket.binding.query, direction: ticket.direction, instructions: instructions,
          cursors: cursors), issues: issues), ticket: ticket, lease: lease, now: now)
  }
  private func seed(_ store: TimelineStore, _ binding: TimelineBinding) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    try await commit(
      store, ticket, [.add([entry("a"), gap("gap-1"), entry("b"), gap("gap-2"), entry("c")])],
      cursors: [
        .top: .value(TimelineCursor(token: "top")),
        .bottom: .value(TimelineCursor(token: "bottom")),
        .gap("gap-1"): .value(TimelineCursor(token: "gap-token")),
        .gap("gap-2"): .value(TimelineCursor(token: "gap-token")),
      ])
  }

  @Test func test_TIMELINE_01_10_directionFailurePreservesContentAndOtherLoads() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    let before = try await store.snapshot(view)
    let append = try await store.begin(.append, binding: view)
    let firstGap = try await store.begin(.middle("gap-1"), binding: view)
    let secondGap = try await store.begin(.middle("gap-2"), binding: view)
    await store.fail(append, reason: .transport)
    await store.fail(firstGap, reason: .decoding)
    let failed = try await store.snapshot(view)
    #expect(failed.state.entries == before.state.entries)
    #expect(failed.state.cursors == before.state.cursors)
    #expect(failed.state.loads[.append] == .failed(.transport))
    #expect(failed.state.loads[.middle("gap-1")] == .failed(.decoding))
    #expect(failed.state.loads[.middle("gap-2")] == .loading(secondGap.requestID))
    let retry = try await store.begin(.middle("gap-1"), binding: view)
    try await commit(store, retry, [.add([entry("filled")])])
    let after = try await store.snapshot(view)
    #expect(after.state.entries.map(\.id.entryID) == ["a", "filled", "b", "gap-2", "c"])
    #expect(after.state.cursors[.gap("gap-1")] == nil)
    #expect(after.state.cursors[.gap("gap-2")] != nil)
    try await commit(store, secondGap, [.add([entry("second-fill")])])
    #expect(
      try await store.snapshot(view).state.entries.map(\.id.entryID) == [
        "a", "filled", "b", "second-fill", "c",
      ])
  }

  @Test func test_TIMELINE_02_anEmptyPageWithTheSameBottomEndsTheFirstAppend() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    // X's empty last page: no entries, and the Bottom cursor it was asked with.
    let append = try await store.begin(.append, binding: view)
    try await commit(
      store, append, [], cursors: [.bottom: .value(TimelineCursor(token: "bottom"))])
    let ended = try await store.snapshot(view).state
    #expect(ended.loads[.append] == .exhausted)
    #expect(ended.entries.count == 5)
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: view) }
    // A refresh offers the next page again.
    _ = try await store.begin(.refresh, binding: view)
    #expect(try await store.snapshot(view).state.loads[.append] == nil)
  }

  @Test func test_TIMELINE_02_repeatedCursorStopsOnlyWhenItsContextStops() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    let first = try await store.begin(.append, binding: view)
    try await commit(
      store, first, [.add([entry("d")])],
      cursors: [.bottom: .value(TimelineCursor(token: "bottom"))])
    #expect(try await store.snapshot(view).state.loads[.append] == .idle)
    // Unrelated top changes cannot disguise a stuck bottom page.
    let top = try await store.begin(.prepend, binding: view)
    try await commit(store, top, [.add([entry("new")])])
    let second = try await store.begin(.append, binding: view)
    try await commit(
      store, second, [.add([entry("d")])],
      cursors: [.bottom: .value(TimelineCursor(token: "bottom"))])
    #expect(try await store.snapshot(view).state.loads[.append] == .exhausted)
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: view) }
    _ = try await store.begin(.prepend, binding: view)
  }

  @Test func noContentAppendCountTracksEmptyPagesResetsOnContentOrRefreshAndKeepsStoreBudget()
    async throws
  {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    #expect(try await store.snapshot(view).state.noContentPages[.append] == nil)

    // Cursor-only page with a new bottom cursor advances noContentPages without exhausting.
    let empty1 = try await store.begin(.append, binding: view)
    try await commit(
      store, empty1, [], cursors: [.bottom: .value(TimelineCursor(token: "bottom-2"))])
    let after1 = try await store.snapshot(view).state
    #expect(after1.loads[.append] == .idle)
    #expect(after1.noContentPages[.append] == 1)

    // An append page whose only entry is dropped as already shown also counts as no content.
    let duplicate = try await store.begin(.append, binding: view)
    try await commit(
      store, duplicate, [.add([entry("dup-a", post: "a")])],
      cursors: [.bottom: .value(TimelineCursor(token: "bottom-3"))])
    let after2 = try await store.snapshot(view).state
    #expect(after2.loads[.append] == .idle)
    #expect(after2.noContentPages[.append] == 2)

    // New content resets the counter back to zero.
    let withContent = try await store.begin(.append, binding: view)
    try await commit(
      store, withContent, [.add([entry("d")])],
      cursors: [.bottom: .value(TimelineCursor(token: "bottom-4"))])
    let afterContent = try await store.snapshot(view).state
    #expect(afterContent.loads[.append] == .idle)
    #expect(afterContent.noContentPages[.append] == 0)

    // Refresh clears the append counter as well.
    let emptyAgain = try await store.begin(.append, binding: view)
    try await commit(
      store, emptyAgain, [], cursors: [.bottom: .value(TimelineCursor(token: "bottom-5"))])
    #expect(try await store.snapshot(view).state.noContentPages[.append] == 1)
    let refresh = try await store.begin(.refresh, binding: view)
    try await commit(
      store, refresh, [.clear, .add([entry("fresh")])],
      cursors: [.bottom: .value(TimelineCursor(token: "fresh-bottom"))])
    #expect(try await store.snapshot(view).state.noContentPages[.append] == nil)

    // Store's 32-page budget remains the backstop when unique cursors repeat manually.
    for index in 1...32 {
      let ticket = try await store.begin(.append, binding: view)
      try await commit(
        store, ticket, [], cursors: [.bottom: .value(TimelineCursor(token: "budget-\(index)"))])
      let state = try await store.snapshot(view).state
      #expect(state.noContentPages[.append] == index)
      #expect(state.loads[.append] == (index == 32 ? .exhausted : .idle))
    }
    await #expect(throws: TimelineError.self) { try await store.begin(.append, binding: view) }
  }

  @Test func test_TIMELINE_03_prependKeepsHistoricalBottomButClearCanResetIt() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    let top = try await store.begin(.prepend, binding: view)
    try await commit(
      store, top, [.add([entry("new")])],
      cursors: [
        .top: .value(TimelineCursor(token: "new-top")), .bottom: .null,
      ])
    let state = try await store.snapshot(view).state
    #expect(state.cursors[.top]?.token == "new-top")
    #expect(state.cursors[.bottom]?.token == "bottom")
    #expect(state.entries.last?.id.entryID == "c")
    let oldAppend = try await store.begin(.append, binding: view)
    let reset = try await store.begin(.prepend, binding: view)
    try await commit(
      store, reset, [.clear, .add([entry("reset")])],
      cursors: [.bottom: .value(TimelineCursor(token: "reset-bottom"))])
    #expect(try await store.snapshot(view).state.cursors[.bottom]?.token == "reset-bottom")
    await #expect(throws: OwnershipError.self) {
      try await commit(store, oldAppend, [.add([entry("stale")])])
    }
  }

  @Test func test_TIMELINE_04_oldGenerationCannotChangeEntriesOrEntities() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    let old = try await store.begin(.refresh, binding: view)
    let current = try await store.begin(.refresh, binding: view)
    var post = PostPatch(id: PostIdentity(postID: "same"))
    post.counts[.likes] = .value(8)
    var delta = EntityDelta()
    delta.posts = [post]
    try await commit(store, current, [.add([entry("current", post: "same")])], entities: delta)
    post.counts[.likes] = .value(1)
    delta.posts = [post]
    await #expect(throws: OwnershipError.self) {
      try await commit(store, old, [.add([entry("old")])], entities: delta)
    }
    let state = try await store.snapshot(view)
    #expect(state.state.entries.map(\.id.entryID) == ["current"])
    #expect(state.posts[post.id]?.post.counts[.likes] == 8)
    await store.synchronizeAccount(AccountRef(id: account.id, sessionGeneration: 2))
    await #expect(throws: OwnershipError.self) { try await store.snapshot(view) }
  }

  @Test func test_TIMELINE_05_moduleReloadCannotCommitAfterSameSlotChangesContent() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    let module = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "module"), sortIndex: "x",
      content: .module([TimelineModuleItem(id: "old-child", content: .label("old"))]))
    let initial = try await store.begin(.refresh, binding: view)
    try await commit(
      store, initial, [.add([module])],
      cursors: [.showMore("module"): .value(TimelineCursor(token: "same-token"))])
    let reload = try await store.begin(.module("module"), binding: view)
    var replacement = module
    replacement.content = .module([TimelineModuleItem(id: "new-child", content: .label("new"))])
    let top = try await store.begin(.prepend, binding: view)
    try await commit(store, top, [.replace("module", replacement)])
    await #expect(throws: OwnershipError.self) {
      try await commit(
        store, reload,
        [
          .addToModule(
            "module", [TimelineModuleItem(id: "stale", content: .label("stale"))], prepend: false)
        ])
    }
    #expect(try await store.snapshot(view).state.entries == [replacement])
    await store.fail(reload, reason: .superseded)
    #expect(try await store.snapshot(view).state.loads[.module("module")] == .idle)
  }

  @Test func test_TIMELINE_06_STORAGE_04_queryAndWindowBindingsStaySeparate() async throws {
    let store = TimelineStore()
    let queries = [
      query, QueryIdentity(account: account.id, timeline: .home, sort: "hot"),
      QueryIdentity(account: account.id, timeline: .home, child: "media", topic: "different"),
      QueryIdentity(account: account.id, timeline: .community, owner: "one", sort: "hot"),
    ]
    var views: [TimelineBinding] = []
    for (index, query) in queries.enumerated() {
      let view = try await binding(store, query: query)
      views.append(view)
      let ticket = try await store.begin(.refresh, binding: view)
      try await commit(
        store, ticket, [.add([entry(String(index), query: query)])],
        cursors: [.bottom: .value(TimelineCursor(token: String(index)))])
    }
    for (index, view) in views.enumerated() {
      #expect(try await store.snapshot(view).state.cursors[.bottom]?.token == String(index))
    }
    let otherWindow = try await binding(store)
    #expect(try await store.snapshot(otherWindow).state.entries.isEmpty)
    let old = views[0]
    let pending = try await store.begin(.append, binding: old)
    _ = try await store.bind(slotID: old.slotID, query: queries[1], account: account)
    await #expect(throws: OwnershipError.self) { try await commit(store, pending, []) }
  }

  @Test func test_TIMELINE_11_replayAndInsertionHaveDifferentViewportEffects() throws {
    var state = TimelineState(query: query)
    state.entries = [entry("a"), entry("b"), entry("c")]
    let anchor = ViewportAnchor(entryID: "b", offset: 24)
    state.viewport = anchor
    let patch = TimelinePatch(
      query: query, direction: .prepend, instructions: [.add([entry("new")])])
    let replay = try TimelineReducer.apply(patch, to: state, source: .cache)
    #expect(replay.effect == .none)
    #expect(replay.viewport == anchor)
    let inserted = try TimelineReducer.apply(patch, to: state)
    #expect(inserted.effect == .preserve(anchor))
    let removed = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .prepend, instructions: [.remove(["b"])]), to: inserted
    )
    #expect(removed.effect == .fallback(ViewportAnchor(entryID: "c", offset: 0)))
    #expect(removed.viewport?.entryID == "c")
    let cacheRemoval = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .prepend, instructions: [.remove(["b"])]),
      to: state, source: .cache)
    #expect(cacheRemoval.viewport?.entryID == "c")
    #expect(cacheRemoval.effect == .none)
    // Older posts added below the anchor leave the reading position alone.
    let older = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .append, instructions: [.add([entry("d")])]),
      to: state)
    #expect(older.entries.map(\.id.entryID) == ["a", "b", "c", "d"])
    #expect(older.effect == .none)
    // A removal above it still moves it.
    let removedAbove = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .prepend, instructions: [.remove(["a"])]), to: state)
    #expect(removedAbove.effect == .preserve(anchor))
    // A page at its top shows a header pinned above it; away from the top it keeps its place.
    var header = entry("header")
    header.pinned = true
    var top = state
    top.viewport = ViewportAnchor(entryID: "a", offset: 0)
    let shown = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .refresh, instructions: [.pin(header)]), to: top)
    #expect(shown.entries.map(\.id.entryID) == ["header", "a", "b", "c"])
    #expect(shown.effect == .none)
    let newPost = try TimelineReducer.apply(patch, to: top)
    #expect(newPost.effect == .preserve(ViewportAnchor(entryID: "a", offset: 0)))
    let scrolled = try TimelineReducer.apply(
      TimelinePatch(query: query, direction: .refresh, instructions: [.pin(header)]), to: state)
    #expect(scrolled.effect == .preserve(anchor))
  }

  @Test func test_TIMELINE_11_pageAtTopStaysAtTopWhenItsFirstEntryIsReplaced() throws {
    // Explore read again: the trend the reader rested on at the top is gone, and others it had
    // seen further down survive. The page stays at the top instead of jumping to one of those.
    var state = TimelineState(query: query)
    state.entries = [entry("a"), entry("b"), entry("c")]
    state.viewport = ViewportAnchor(entryID: "a", offset: -60)
    let readAgain = TimelinePatch(
      query: query, direction: .refresh,
      instructions: [.clear, .add([entry("new"), entry("c"), entry("b")])])
    let replaced = try TimelineReducer.apply(readAgain, to: state)
    #expect(replaced.entries.map(\.id.entryID) == ["new", "c", "b"])
    #expect(replaced.viewport == nil && replaced.effect == .fallback(nil))
    // Read from further down, the same replacement keeps the nearest surviving entry.
    state.viewport = ViewportAnchor(entryID: "a", offset: 24)
    let scrolled = try TimelineReducer.apply(readAgain, to: state)
    #expect(scrolled.effect == .fallback(ViewportAnchor(entryID: "b", offset: 0)))
  }

  @Test func postDetailRefreshFromLocalDetailOrEmptyPreservesFocalOffsetWhenAncestorsInsert()
    async throws
  {
    let detailQuery = QueryIdentity(account: account.id, timeline: .post, owner: "focal-reply")
    func postEntry(_ entryID: String, postID: String, sort: String) -> TimelineEntry {
      TimelineEntry(
        id: EntryIdentity(query: detailQuery, entryID: entryID), sortIndex: sort,
        content: .item(.post(.present(PostIdentity(postID: postID)), repost: nil)))
    }
    let ancestor1 = postEntry("tweet-anc-1", postID: "anc-1", sort: "300")
    let ancestor2 = postEntry("tweet-anc-2", postID: "anc-2", sort: "200")
    let focal = postEntry("tweet-focal", postID: "focal-reply", sort: "100")
    let reply = postEntry("tweet-child", postID: "child-1", sort: "50")

    // Case 1: local-detail seeded from timeline with scrolled offset -> URT refresh inserts ancestors
    // above focal without a clear instruction; local-detail must be removed and focal offset kept.
    let store = TimelineStore()
    let homeBinding = try await store.bind(slotID: UUID(), query: query, account: account)
    let seedTicket = try await store.begin(.refresh, binding: homeBinding)
    let focalPost = PostPatch(id: PostIdentity(postID: "focal-reply"))
    var seedDelta = EntityDelta()
    seedDelta.posts = [focalPost]
    try await store.commit(
      NormalizedBatch(
        entities: seedDelta,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "home-reply"), sortIndex: "10",
                content: .item(.post(.present(PostIdentity(postID: "focal-reply")), repost: nil)))
            ])
          ]), issues: []),
      ticket: seedTicket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: seedTicket.generation))
    let detailBinding = try await store.bind(slotID: UUID(), query: detailQuery, account: account)
    #expect(try await store.seedEntityPage(detailBinding))
    try await store.setViewport(
      ViewportAnchor(entryID: "local-detail", offset: 72), binding: detailBinding, observation: 1)
    let refreshTicket = try await store.begin(.refresh, binding: detailBinding)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: detailQuery, direction: .refresh,
          instructions: [.add([ancestor1, ancestor2, focal, reply])]), issues: []),
      ticket: refreshTicket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: refreshTicket.generation))
    let committed = try await store.snapshot(detailBinding).state
    #expect(
      committed.entries.map(\.id.entryID) == [
        "tweet-anc-1", "tweet-anc-2", "tweet-focal", "tweet-child",
      ])
    #expect(committed.viewport == ViewportAnchor(entryID: "tweet-focal", offset: 72))
    #expect(committed.effect == .preserve(ViewportAnchor(entryID: "tweet-focal", offset: 72)))

    // Case 2: preheated-only empty state -> ancestors inserted above focal preserve focal at 0.
    let emptyState = TimelineState(query: detailQuery)
    let fromEmpty = try TimelineReducer.apply(
      TimelinePatch(
        query: detailQuery, direction: .refresh, instructions: [.add([ancestor1, focal, reply])]),
      to: emptyState, source: .network)
    #expect(fromEmpty.viewport == ViewportAnchor(entryID: "tweet-focal", offset: 0))
    #expect(fromEmpty.effect == .preserve(ViewportAnchor(entryID: "tweet-focal", offset: 0)))

    // Case 3: cache replay never triggers preserve effect (TIMELINE-11).
    let cacheReplay = try TimelineReducer.apply(
      TimelinePatch(
        query: detailQuery, direction: .refresh, instructions: [.add([ancestor1, focal, reply])]),
      to: emptyState, source: .cache)
    #expect(cacheReplay.effect == .none)

    // Case 4: authoritative tombstone/unavailable replaces local-detail without keeping stale focal anchor.
    var seeded = TimelineState(query: detailQuery)
    seeded.entries = [postEntry("local-detail", postID: "focal-reply", sort: "local")]
    seeded.viewport = ViewportAnchor(entryID: "local-detail", offset: 48)
    let tombstone = TimelineEntry(
      id: EntryIdentity(query: detailQuery, entryID: "tweet-focal"), sortIndex: "100",
      content: .item(
        .post(.tombstone(PostIdentity(postID: "focal-reply"), text: "Deleted"), repost: nil)))
    let deleted = try TimelineReducer.apply(
      TimelinePatch(
        query: detailQuery, direction: .refresh, instructions: [.clear, .add([tombstone])]),
      to: seeded, source: .network)
    #expect(
      deleted.effect == ViewportEffect.fallback(ViewportAnchor(entryID: "tweet-focal", offset: 0)))
    #expect(deleted.viewport == ViewportAnchor(entryID: "tweet-focal", offset: 0))
  }

  @Test func replacementDeduplicationGapContinuationAndModuleOrderAreStable() throws {
    var state = TimelineState(query: query)
    state.entries = [entry("existing"), entry("keep"), entry("target"), entry("tail")]
    let replaced = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .prepend,
        instructions: [.replace("target", entry("existing", sort: "new"))]), to: state)
    #expect(replaced.entries.map(\.id.entryID) == ["keep", "existing", "tail"])
    state.entries = [entry("a"), gap("g"), entry("b")]
    let filled = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .middle("g"),
        instructions: [.add([entry("insert"), gap("g", token: "next")])],
        cursors: [.gap("g"): .value(TimelineCursor(token: "next"))]), to: state)
    #expect(filled.entries.map(\.id.entryID) == ["a", "insert", "g", "b"])
    #expect(filled.cursors[.gap("g")]?.token == "next")
    let children = [
      TimelineModuleItem(id: "one", content: .label("1")),
      TimelineModuleItem(id: "two", content: .label("2")),
    ]
    let module = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "m"), sortIndex: "huge-opaque-number",
      content: .module(children))
    let pinned = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .prepend,
        instructions: [
          .pin(module),
          .addToModule(
            "m", [children[1], TimelineModuleItem(id: "three", content: .label("3"))],
            prepend: false),
        ]), to: filled)
    #expect(pinned.entries.first?.pinned == true)
    #expect(
      pinned.entries.first?.content
        == .module(children + [TimelineModuleItem(id: "three", content: .label("3"))]))
  }

  @Test func wrongAccountBatchIsAtomicAndCancelledLoadDoesNotClearData() async throws {
    let store = TimelineStore()
    let view = try await binding(store)
    try await seed(store, view)
    let before = try await store.snapshot(view)
    let ticket = try await store.begin(.append, binding: view)
    var invalid = EntityDelta()
    invalid.postViewers = [
      PostViewerPatch(
        account: AccountID(userID: "another-account"), post: PostIdentity(postID: "x"),
        fields: [.liked: .value(true)])
    ]
    await #expect(throws: EntityStoreError.self) {
      try await commit(store, ticket, [.clear], entities: invalid)
    }
    #expect(try await store.snapshot(view).state.entries == before.state.entries)
    await store.fail(ticket, reason: .cancelled)
    #expect(try await store.snapshot(view).state.loads[.append] == .idle)
    await store.unbind(view)
    await #expect(throws: OwnershipError.self) { try await store.snapshot(view) }
  }
  @Test func archiveReplayRestoresOnlyReachableEntitiesAndKeepsNewerLiveValues() async throws {
    let source = TimelineStore()
    let view = try await binding(source)
    let initial = try await source.begin(.refresh, binding: view)
    let postID = PostIdentity(postID: "shared")
    var post = PostPatch(id: postID)
    post.counts[.likes] = .value(1)
    var unrelated = PostPatch(id: PostIdentity(postID: "private-unrelated"))
    unrelated.source = .value("not referenced by this query")
    var entities = EntityDelta()
    entities.posts = [unrelated, post]
    try await commit(
      source, initial, [.add([entry("visible", post: "shared")])],
      cursors: [.bottom: .value(TimelineCursor(token: "cached-bottom"))], entities: entities)
    let anchor = ViewportAnchor(entryID: "visible", offset: 22)
    try await source.setViewport(anchor, binding: view)
    let archive = try await source.archive(view)
    #expect(archive.posts.map(\.post.id) == [postID])
    let restored = TimelineStore()
    let otherQuery = QueryIdentity(account: account.id, timeline: .post)
    let detail = try await binding(restored, query: otherQuery)
    let live = try await restored.begin(.refresh, binding: detail)
    post.counts[.likes] = .value(9)
    entities.posts = [post]
    try await commit(
      restored, live, [.add([entry("detail", query: otherQuery, post: "shared")])],
      entities: entities)
    let page = try await binding(restored)
    let replay = try await restored.beginReplay(page)
    try await restored.replay(archive, ticket: replay)
    let snapshot = try await restored.snapshot(page)
    #expect(snapshot.state.entries == archive.entries)
    #expect(snapshot.state.cursors == archive.cursors)
    #expect(snapshot.state.viewport == anchor)
    #expect(snapshot.state.effect == .none)
    #expect(snapshot.posts[postID]?.post.counts[.likes] == 9)
    await #expect(throws: OwnershipError.self) {
      try await restored.replay(archive, ticket: replay)
    }
  }

  @Test func aRestoredAuthorKeepsItsBadgeAndWorkHistory() async throws {
    let source = TimelineStore()
    let view = try await binding(source)
    let author = UserIdentity(userID: "SYNTHETIC-author")
    var post = PostPatch(id: PostIdentity(postID: "shared"))
    post.author = .value(author)
    var user = UserPatch(id: author, fetchedAt: Date())
    user.name = .value("Synthetic Author")
    user.verified = .value(true)
    user.workExperience = .value([])
    var entities = EntityDelta()
    entities.posts = [post]
    entities.users = [user]
    let ticket = try await source.begin(.refresh, binding: view)
    try await commit(
      source, ticket, [.add([entry("visible", post: "shared")])], entities: entities)
    let archive = try await source.archive(view)
    let restored = TimelineStore()
    let page = try await binding(restored)
    let replay = try await restored.beginReplay(page)
    try await restored.replay(archive, ticket: replay)
    let record = try #require(try await restored.snapshot(page).users[author])
    #expect(record.verified == true)
    #expect(record.workExperience == [])
  }

  @Test func lateCacheReplayCannotReviveContentAfterRefreshOrRebinding() async throws {
    let source = TimelineStore()
    let original = try await binding(source)
    try await seed(source, original)
    let archive = try await source.archive(original)
    let store = TimelineStore()
    let page = try await binding(store)
    let replay = try await store.beginReplay(page)
    let refresh = try await store.begin(.refresh, binding: page)
    try await commit(store, refresh, [.clear])
    await #expect(throws: OwnershipError.self) { try await store.replay(archive, ticket: replay) }
    #expect(try await store.snapshot(page).state.entries.isEmpty)
    let late = try await store.beginReplay(page)
    _ = try await store.bind(
      slotID: page.slotID, query: QueryIdentity(account: account.id, timeline: .search),
      account: account)
    await #expect(throws: OwnershipError.self) { try await store.replay(archive, ticket: late) }
  }

}

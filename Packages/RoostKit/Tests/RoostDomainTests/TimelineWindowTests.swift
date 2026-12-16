import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct TimelineWindowTests {
  private let owner = AccountRef(id: AccountID(userID: "window-owner"), sessionGeneration: 1)
  private func query(_ kind: TimelineKind = .bookmarks, owner: String? = nil) -> QueryIdentity {
    QueryIdentity(account: self.owner.id, timeline: kind, owner: owner)
  }
  private func row(_ number: Int, query: QueryIdentity, pinned: Bool = false) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: "row-\(number)"), sortIndex: "opaque-\(number)",
      content: .item(.post(.present(PostIdentity(postID: "post-\(number)")), repost: nil)),
      pinned: pinned)
  }
  private func batch(_ ticket: TimelineLoadTicket, rows: Range<Int>) -> NormalizedBatch {
    var delta = EntityDelta()
    delta.posts = rows.map { PostPatch(id: PostIdentity(postID: "post-\($0)")) }
    return NormalizedBatch(
      entities: delta,
      patch: TimelinePatch(
        query: ticket.binding.query, direction: ticket.direction,
        instructions: [.add(rows.map { row($0, query: ticket.binding.query) })],
        cursors: [
          .bottom: .value(TimelineCursor(token: "boundary-\(rows.upperBound)", context: "observed"))
        ]),
      issues: [])
  }
  private func commit(_ ticket: TimelineLoadTicket, rows: Range<Int>, store: TimelineStore)
    async throws
  {
    try await store.commit(
      batch(ticket, rows: rows), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  @Test(arguments: [
    TimelineKind.home, .bookmarks, .list, .search, .user, .userName, .community,
    .notifications, .topic, .userDirectory, .listMembers, .postInteractions,
  ])
  func continuousPaginationKeepsBoundedRowsEntitiesAndRealReturnBoundaries(kind: TimelineKind)
    async throws
  {
    let store = TimelineStore(retention: TimelineEntityRetention(unreferencedPosts: 0))
    let binding = try await store.bind(slotID: UUID(), query: query(kind), account: owner)
    for page in 0..<120 {
      if page > 0 {
        try await store.setViewport(
          ViewportAnchor(entryID: "row-\(page * 30 - 1)", offset: 17), binding: binding)
      }
      let ticket = try await store.begin(page == 0 ? .refresh : .append, binding: binding)
      if page > 0 { #expect(ticket.cursor?.token == "boundary-\(page * 30)") }
      try await commit(ticket, rows: (page * 30)..<((page + 1) * 30), store: store)
      let snapshot = try await store.snapshot(binding)
      #expect(snapshot.state.entries.count <= TimelineWindow.maximumItems)
      #expect(snapshot.posts.count == snapshot.state.entries.count)
      #expect(snapshot.state.windowCheckpoints.count <= TimelineWindow.maximumCheckpoints)
      #expect(snapshot.state.entries.last?.id.entryID == "row-\((page + 1) * 30 - 1)")
      #expect(snapshot.state.cursors[.bottom]?.token == "boundary-\((page + 1) * 30)")
    }
    let before = try await store.snapshot(binding)
    let checkpoint = try #require(before.state.earlierWindow)
    let returnTicket = try await store.beginWindow(binding)
    #expect(returnTicket.direction == .append && returnTicket.cursor == checkpoint.cursor)
    #expect(try await store.snapshot(binding).state.entries == before.state.entries)
    let number = try #require(checkpoint.entryID.split(separator: "-").last.flatMap { Int($0) })
    try await commit(returnTicket, rows: number..<(number + 30), store: store)
    let returned = try await store.snapshot(binding)
    #expect(returned.state.lastRead?.windowNavigation == true)
    #expect(returned.state.entries.first?.id.entryID == checkpoint.entryID)
    #expect(returned.state.entries.count == 30 && returned.posts.count == 30)
    #expect(returned.state.cursors[.bottom]?.token == "boundary-\(number + 30)")
    #expect(
      returned.state.viewport?.entryID == checkpoint.entryID && returned.state.viewport?.offset == 0
    )
    let following = try await store.begin(.append, binding: binding)
    #expect(following.cursor?.token == "boundary-\(number + 30)")
    try await commit(following, rows: (number + 30)..<(number + 60), store: store)
    #expect(try await store.snapshot(binding).state.entries.count == 60)
  }

  @Test func appendAwayFromTheTailKeepsTheAnchorAndOffersItsActualNextRequest() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(), account: owner)
    try await commit(store.begin(.refresh, binding: binding), rows: 0..<300, store: store)
    try await store.setViewport(ViewportAnchor(entryID: "row-0", offset: 19), binding: binding)
    try await commit(store.begin(.append, binding: binding), rows: 300..<330, store: store)
    let current = try await store.snapshot(binding).state
    #expect(current.entries.first?.id.entryID == "row-0" && current.entries.count == 300)
    #expect(current.viewport?.offset == 19 && current.cursors[.bottom] == nil)
    #expect(current.laterWindow?.cursor?.token == "boundary-300")
    let jump = try await store.beginWindow(binding, later: true)
    #expect(jump.direction == .append && jump.cursor?.token == "boundary-300")
    try await commit(jump, rows: 300..<330, store: store)
    #expect(try await store.snapshot(binding).state.entries.first?.id.entryID == "row-300")
    #expect(try await store.snapshot(binding).state.cursors[.bottom]?.token == "boundary-330")
  }

  @Test func failedOrSupersededWindowReadsNeverReplaceTheCurrentBody() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(), account: owner)
    try await commit(store.begin(.refresh, binding: binding), rows: 0..<300, store: store)
    try await store.setViewport(ViewportAnchor(entryID: "row-299", offset: 9), binding: binding)
    try await commit(store.begin(.append, binding: binding), rows: 300..<330, store: store)
    let before = try await store.snapshot(binding).state.entries
    let failed = try await store.beginWindow(binding)
    await store.fail(failed, reason: .offline)
    #expect(try await store.snapshot(binding).state.entries == before)
    let stale = try await store.beginWindow(binding)
    _ = try await store.begin(.refresh, binding: binding)
    await #expect(throws: OwnershipError.superseded) {
      try await commit(stale, rows: 0..<30, store: store)
    }
    #expect(try await store.snapshot(binding).state.entries == before)
    await store.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: OwnershipError.superseded) { try await store.beginWindow(binding) }
  }

  @Test(arguments: [TimelineKind.home, .user, .userName, .list, .community])
  func pinnedHeadersHaveABoundedAllowanceAndNeverLeaveTheMovingWindow(kind: TimelineKind) throws {
    let query = query(kind, owner: "profile")
    var state = TimelineState(query: query)
    let header = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "header"), sortIndex: "header",
      content: .item(.label("Header")), pinned: true)
    state.entries = [header] + (0..<1000).map { row($0, query: query) }
    state.viewport = ViewportAnchor(entryID: "row-999", offset: 9)
    state.cursors = [.top: TimelineCursor(token: "top"), .bottom: TimelineCursor(token: "bottom")]
    TimelineWindow.trim(&state, direction: .append)
    #expect(state.entries.first == header && state.entries.count == (kind == .home ? 300 : 301))
    #expect(state.entries[1].id.entryID == (kind == .home ? "row-701" : "row-700"))
    #expect(state.windowGaps[state.entries[1].id.entryID] == [state.entries[1].id.entryID])
    #expect(state.cursors[.top] == nil && state.cursors[.bottom]?.token == "bottom")
    state.entries = (0..<1000).map { row($0, query: query, pinned: true) }
    TimelineWindow.trim(&state)
    #expect(state.entries.count == (kind == .home ? 300 : 332))
  }

  @Test(arguments: [false, true])
  func focalAndAncestorContextSurviveBothDirectAndModuleWindows(module: Bool) throws {
    let query = query(.post, owner: "post-400")
    var state = TimelineState(query: query)
    var small = TimelineState(query: query)
    small.entries = (360..<450).map { row($0, query: query) }
    #expect(TimelineWindow.trim(&small) == false && small.entries.count == 90)
    let entries = (0..<1500).map { row($0, query: query) }
    if module {
      state.entries = [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "conversation"), sortIndex: "opaque",
          content: .module(
            entries.enumerated().map { index, entry in
              if case .item(let item) = entry.content {
                return TimelineModuleItem(id: "child-\(index)", content: item)
              }
              return TimelineModuleItem(id: "child-\(index)", content: .label("Unexpected"))
            }))
      ]
    } else {
      state.entries = entries
    }
    state.cursors[.bottom] = TimelineCursor(token: "bottom")
    state.cursors[.showMore("conversation")] = TimelineCursor(token: "module-bottom")
    TimelineWindow.trim(&state, direction: .append)
    let items = state.entries.flatMap { entry -> [TimelineItemContent] in
      switch entry.content {
      case .item(let item): return [item]
      case .module(let children): return children.map(\.content)
      }
    }
    let posts = items.compactMap {
      if case .post(let reference, _) = $0 { reference.identity?.postID } else { nil }
    }
    #expect(posts.count == 332)
    #expect(Array(posts.prefix(32)) == (369...400).map { "post-\($0)" })
    #expect(posts.last == "post-1499" && posts.contains("post-1200"))
    #expect(state.cursors[.bottom]?.token == "bottom")
    #expect(!state.windowGaps.isEmpty)
    let firstPageEntries =
      module
      ? [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "conversation"), sortIndex: "opaque",
          content: .module(
            entries.enumerated().compactMap { index, entry in
              if case .item(let item) = entry.content {
                return TimelineModuleItem(id: "child-\(index)", content: item)
              }
              return nil
            }))
      ] : entries
    let patch = TimelinePatch(
      query: query, direction: .refresh,
      instructions: [.add(firstPageEntries)],
      cursors: [.bottom: .value(TimelineCursor(token: "bottom"))])
    let initial = try TimelineReducer.apply(patch, to: TimelineState(query: query))
    let ancestorBoundary = try #require(initial.earlierWindow)
    #expect(ancestorBoundary.direction == .refresh && ancestorBoundary.cursor == nil)
    let ancestors = try TimelineReducer.apply(
      patch, to: TimelineState(query: query), windowStart: ancestorBoundary)
    let ancestorPosts = ancestors.entries.flatMap { entry -> [TimelineItemContent] in
      switch entry.content {
      case .item(let item): return [item]
      case .module(let children): return children.map(\.content)
      }
    }.compactMap {
      if case .post(let reference, _) = $0 { reference.identity?.postID } else { nil }
    }
    #expect(ancestorPosts.count == 332 && ancestorPosts.first == "post-0")
    #expect(ancestorPosts.contains("post-299") && ancestorPosts.contains("post-400"))
    #expect(ancestors.laterWindow != nil && ancestors.cursors[.bottom] == nil)
  }

  @Test func moduleTailLossInvalidatesItsCursorAndAssociatedLoads() throws {
    let query = query(.post, owner: "post-0")
    var state = TimelineState(query: query)
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "module"), sortIndex: "opaque",
        content: .module(
          (0..<1000).map {
            TimelineModuleItem(
              id: "child-\($0)",
              content: .post(.present(PostIdentity(postID: "post-\($0)")), repost: nil))
          }))
    ]
    state.cursors[.showMore("module")] = TimelineCursor(token: "outside-window")
    state.cursors[.showMore("removed-module")] = TimelineCursor(token: "removed")
    state.loads[.module("removed-module")] = .exhausted
    TimelineWindow.trim(&state)
    if case .module(let children) = state.entries.first?.content {
      #expect(children.count == 301 && children.last?.id == "child-300")
    } else {
      Issue.record("Module disappeared")
    }
    #expect(state.cursors[.showMore("module")] == nil)
    #expect(state.cursors[.showMore("removed-module")] == nil)
    #expect(state.loads[.module("removed-module")] == nil)
  }

  @Test(arguments: [false, true])
  func oldNonHomeArchivesAreBoundedBeforeEntitiesAreReplayedAndFirstReadReplacesTheTail(
    module: Bool
  )
    async throws
  {
    let store = TimelineStore(retention: TimelineEntityRetention(unreferencedPosts: 0))
    let query = query()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    var state = TimelineState(query: query)
    let oldRows = (0..<4000).map { row($0, query: query) }
    state.entries =
      module
      ? [
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "old-module"), sortIndex: "opaque",
          content: .module(
            oldRows.enumerated().compactMap { index, entry in
              if case .item(let item) = entry.content {
                return TimelineModuleItem(id: "child-\(index)", content: item)
              }
              return nil
            }))
      ] : oldRows
    state.cursors[.bottom] = TimelineCursor(token: "old-4000-tail")
    state.viewport = ViewportAnchor(entryID: "row-3999", offset: 14)
    state.fetchedAt = Date()
    let posts = Dictionary(
      uniqueKeysWithValues: (0..<4000).map { index in
        let id = PostIdentity(postID: "post-\(index)")
        return (
          id, PostProjection(post: PostRecord(id: id), viewer: ViewerState(account: owner.id))
        )
      })
    let legacy = TimelineArchive(
      snapshot: TimelineSnapshot(binding: binding, state: state, posts: posts, users: [:]))
    try await store.replay(legacy, ticket: store.beginReplay(binding))
    let replayed = try await store.snapshot(binding)
    #expect(replayed.state.entries.count == (module ? 1 : 300) && replayed.posts.count == 300)
    #expect(replayed.state.fetchedAt == nil && replayed.state.cursors[.bottom] == nil)
    try await commit(store.begin(.refresh, binding: binding), rows: 9000..<9030, store: store)
    let fresh = try await store.snapshot(binding)
    #expect(fresh.state.entries.count == 30 && fresh.state.entries.first?.id.entryID == "row-9000")
    #expect(fresh.state.cursors[.bottom]?.token == "boundary-9030")
  }

  @Test func trimmedReplayedArchiveOmitsTopCursorAndPreservesContentOnCursorOnlyRefresh()
    async throws
  {
    let store = TimelineStore(retention: TimelineEntityRetention(unreferencedPosts: 0))
    let homeQuery = query(.home)
    let binding = try await store.bind(slotID: UUID(), query: homeQuery, account: owner)
    var state = TimelineState(query: homeQuery)
    state.entries = (0..<400).map { row($0, query: homeQuery) }
    state.cursors[.top] = TimelineCursor(token: "old-top")
    state.cursors[.bottom] = TimelineCursor(token: "old-400-tail")
    state.fetchedAt = Date()
    let posts = Dictionary(
      uniqueKeysWithValues: (0..<400).map { index in
        let id = PostIdentity(postID: "post-\(index)")
        return (
          id, PostProjection(post: PostRecord(id: id), viewer: ViewerState(account: owner.id))
        )
      })
    let legacy = TimelineArchive(
      snapshot: TimelineSnapshot(binding: binding, state: state, posts: posts, users: [:]))
    try await store.replay(legacy, ticket: store.beginReplay(binding))
    let replayed = try await store.snapshot(binding).state
    #expect(replayed.entries.count == 300 && replayed.fetchedAt == nil && replayed.windowWasTrimmed)
    #expect(replayed.cursors[.top] == TimelineCursor(token: "old-top"))

    // First refresh of a trimmed archive omits the saved Top cursor and preserves the 300 rows if
    // the response carries only cursors without an explicit clear.
    let firstRefresh = try await store.begin(.refresh, binding: binding)
    #expect(firstRefresh.cursor == nil && !firstRefresh.showLatest)
    let topCursor = TimelineEntry(
      id: EntryIdentity(query: homeQuery, entryID: "cursor-top"), sortIndex: "999",
      content: .item(.cursor(.top, TimelineCursor(token: "next-top"))))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: homeQuery, direction: .refresh, instructions: [.add([topCursor])],
          cursors: [
            .top: .value(TimelineCursor(token: "next-top")),
            .bottom: .value(TimelineCursor(token: "empty-bottom")),
          ]),
        issues: []),
      ticket: firstRefresh,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: firstRefresh.generation))
    let preserved = try await store.snapshot(binding).state
    #expect(preserved.entries.count == 300 && preserved.entries.first?.id.entryID == "row-0")
    #expect(preserved.cursors[.top] == TimelineCursor(token: "next-top"))
    #expect(preserved.cursors[.bottom] == nil)

    // A showLatest refresh with a full first page cleanly replaces the trimmed window.
    let fullRefresh = try await store.begin(.refresh, binding: binding, showLatest: true)
    #expect(fullRefresh.cursor == nil && fullRefresh.showLatest)
    try await commit(fullRefresh, rows: 9000..<9030, store: store)
    let replaced = try await store.snapshot(binding).state
    #expect(replaced.entries.count == 30 && replaced.entries.first?.id.entryID == "row-9000")
    #expect(replaced.cursors[.bottom]?.token == "boundary-9030")
    #expect(!replaced.windowWasTrimmed)
  }

  @Test func oversizedSingleResponseCanMoveForwardAndBackWithoutInventingACursor() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(), account: owner)
    try await commit(store.begin(.refresh, binding: binding), rows: 0..<1200, store: store)
    for start in stride(from: 300, through: 900, by: 300) {
      let jump = try await store.beginWindow(binding, later: true)
      #expect(jump.direction == .refresh && jump.cursor == nil)
      #expect(jump.windowCheckpoint?.entryID == "row-\(start)")
      try await commit(jump, rows: 0..<1200, store: store)
      let state = try await store.snapshot(binding).state
      #expect(state.entries.first?.id.entryID == "row-\(start)" && state.entries.count == 300)
    }
    #expect(try await store.snapshot(binding).state.cursors[.bottom]?.token == "boundary-1200")
    let earlier = try await store.beginWindow(binding)
    #expect(earlier.windowCheckpoint?.entryID == "row-600" && earlier.cursor == nil)
    try await commit(earlier, rows: 0..<1200, store: store)
    #expect(try await store.snapshot(binding).state.entries.first?.id.entryID == "row-600")
  }

  @Test func moduleReturnUsesTheObservedShowMoreCursorAndPreservesTheFocalChild() async throws {
    let store = TimelineStore(retention: TimelineEntityRetention(unreferencedPosts: 0))
    let query = query(.post, owner: "post-0")
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    func children(_ range: Range<Int>) -> [TimelineModuleItem] {
      range.map {
        TimelineModuleItem(
          id: "child-\($0)",
          content: .post(.present(PostIdentity(postID: "post-\($0)")), repost: nil))
      }
    }
    func apply(_ ticket: TimelineLoadTicket, range: Range<Int>, initial: Bool = false) async throws
    {
      var delta = EntityDelta()
      delta.posts = range.map { PostPatch(id: PostIdentity(postID: "post-\($0)")) }
      let instructions: [TimelineInstruction] =
        initial
        ? [
          .add([
            TimelineEntry(
              id: EntryIdentity(query: query, entryID: "conversation"), sortIndex: "opaque",
              content: .module(children(range)))
          ])
        ]
        : [.addToModule("conversation", children(range), prepend: false)]
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query, direction: ticket.direction, instructions: instructions,
            cursors: [
              .showMore("conversation"): .value(
                TimelineCursor(token: "boundary-\(range.upperBound)", context: "module"))
            ]), issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
    }
    try await apply(store.begin(.refresh, binding: binding), range: 0..<31, initial: true)
    for page in 0..<20 {
      let start = 31 + page * 30
      try await apply(
        store.begin(.module("conversation"), binding: binding), range: start..<(start + 30))
    }
    let checkpoint = try #require(try await store.snapshot(binding).state.earlierWindow)
    let start = try #require(checkpoint.childID?.split(separator: "-").last.flatMap { Int($0) })
    let jump = try await store.beginWindow(binding)
    #expect(jump.direction == .module("conversation") && jump.cursor?.token == "boundary-\(start)")
    try await apply(jump, range: start..<(start + 30))
    let snapshot = try await store.snapshot(binding)
    guard case .module(let retained) = snapshot.state.entries.first?.content else {
      Issue.record("Conversation disappeared")
      return
    }
    #expect(retained.first?.id == "child-0" && retained[1].id == "child-\(start)")
    #expect(retained.count == 31 && snapshot.posts.count == 31)
    #expect(snapshot.state.cursors[.showMore("conversation")]?.token == "boundary-\(start + 30)")
    #expect(snapshot.state.windowGaps["conversation"] == ["child-\(start)"])
    try await store.archive(binding).validate()
  }

  @Test func anInteriorModuleCannotDonateItsCursorToADifferentDiscardedModule() throws {
    let query = query()
    func module(_ id: String, count: Int) -> TimelineEntry {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id), sortIndex: "opaque",
        content: .module(
          (0..<count).map { TimelineModuleItem(id: "\(id)-\($0)", content: .label("\($0)")) }))
    }
    var state = TimelineState(query: query)
    state = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .refresh,
        instructions: [
          .add([module("A", count: 100), module("B", count: 100), module("C", count: 100)])
        ],
        cursors: [
          .bottom: .value(TimelineCursor(token: "C-tail")),
          .showMore("B"): .value(TimelineCursor(token: "B-tail")),
        ]), to: state)
    state.viewport = ViewportAnchor(entryID: "A", offset: 1)
    let appended = try TimelineReducer.apply(
      TimelinePatch(
        query: query, direction: .module("B"),
        instructions: [
          .addToModule(
            "B", (100..<130).map { TimelineModuleItem(id: "B-\($0)", content: .label("\($0)")) },
            prepend: false)
        ],
        cursors: [.showMore("B"): .value(TimelineCursor(token: "B-next"))]), to: state,
      requestCursor: TimelineCursor(token: "B-tail"))
    #expect(appended.cursors[.bottom] == nil)
    #expect(appended.cursors[.showMore("B")]?.token == "B-next")
    #expect(appended.laterWindow?.direction == .refresh && appended.laterWindow?.cursor == nil)
    #expect(appended.laterWindow?.entryID == "C" && appended.laterWindow?.childID == "C-70")
    var empty = TimelineState(query: query)
    let reread = TimelinePatch(
      query: query, direction: .refresh,
      instructions: [
        .add([module("A", count: 100), module("B", count: 130), module("C", count: 100)])
      ],
      cursors: [.bottom: .value(TimelineCursor(token: "C-tail"))])
    empty = try TimelineReducer.apply(reread, to: empty, windowStart: appended.laterWindow)
    #expect(empty.entries.count == 1 && empty.entries.first?.id.entryID == "C")
    if case .module(let children) = empty.entries.first?.content {
      #expect(children.count == 30 && children.first?.id == "C-70" && children.last?.id == "C-99")
    } else {
      Issue.record("Expected C's actual tail")
    }
    #expect(empty.cursors[.bottom]?.token == "C-tail")
  }

  @Test func archiveRoundTripKeepsOnlyBoundedCheckpointAndGapMetadata() async throws {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query(), account: owner)
    try await commit(store.begin(.refresh, binding: binding), rows: 0..<300, store: store)
    try await store.setViewport(ViewportAnchor(entryID: "row-299", offset: 5), binding: binding)
    try await commit(store.begin(.append, binding: binding), rows: 300..<330, store: store)
    let encoded = try JSONEncoder().encode(await store.archive(binding))
    let archive = try JSONDecoder().decode(TimelineArchive.self, from: encoded)
    let cold = TimelineStore()
    let restored = try await cold.bind(slotID: UUID(), query: query(), account: owner)
    try await cold.replay(archive, ticket: cold.beginReplay(restored))
    let ticket = try await cold.beginWindow(restored)
    #expect(ticket.direction == .refresh && ticket.cursor == nil)
    #expect(archive.entries.count == 300 && archive.posts.count == 300)
    #expect(archive.windowGaps?["row-30"] == ["row-30"])
  }
}

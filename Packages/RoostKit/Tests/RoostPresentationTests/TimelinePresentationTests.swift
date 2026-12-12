import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostUI

struct TimelinePresentationTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)

  private func snapshot(
    _ timeline: TimelineKind, owner: String? = nil, account: AccountRef? = nil,
    sort: String = "latest"
  ) async throws
    -> TimelineSnapshot
  {
    let store = TimelineStore()
    let account = account ?? self.owner
    let query = QueryIdentity(account: account.id, timeline: timeline, owner: owner, sort: sort)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    return try await store.snapshot(binding)
  }
  private func row(
    _ entry: String, post: String, query: QueryIdentity, text: String = "Café 中文",
    revision: UInt64 = 1, context: Bool = false, purpose: TimelineModulePurpose? = nil,
    account: AccountRef? = nil
  ) -> TimelineEntryRow {
    let author = UserRowModel(
      id: UserIdentity(userID: "author"), name: "Fixture author", username: "fixture",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    let post = PostRowModel(
      id: PostIdentity(postID: post), owner: account ?? owner, revision: revision, author: author,
      text: AttributedString(text), createdAt: nil, counts: [.likes: Int(revision)], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true)
    return TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: false,
      children: [TimelineChildRow(id: entry, content: .post(post))], occurrences: [],
      purpose: purpose, preservesContext: context)
  }
  private func input(
    _ snapshot: TimelineSnapshot, rows: [TimelineEntryRow], previous: [TimelineEntryRow] = [],
    options: ReadingProjectionOptions = .init(), text: String = ""
  ) -> TimelinePresentationInput {
    TimelinePresentationInput(
      snapshot: snapshot, rawRows: rows, previousRows: previous, previousLocalRows: [],
      previousState: snapshot.state, newPostEntries: [], noticeDismissed: false,
      options: options, searchText: text)
  }

  @Test func focalRenderingIdentitySurvivesInitialPostToThreadCommit() async throws {
    let snapshot = try await snapshot(.post, owner: "focal")
    let query = snapshot.binding.query
    let initial = row("local-detail", post: "focal", query: query)
    let first = try await TimelinePresentation.prepare(input(snapshot, rows: [initial]))
    let thread = [
      row("opaque-ancestor", post: "ancestor", query: query),
      row("opaque-focal", post: "focal", query: query, revision: 2),
      row("opaque-reply", post: "reply", query: query),
    ]
    let committed = try await TimelinePresentation.prepare(
      input(snapshot, rows: thread, previous: first.rows))
    let before = try #require(first.rows.first)
    let after = committed.rows[1]
    #expect(before.id != after.id && before.children[0].id != after.children[0].id)
    #expect(before.renderingIdentity == after.renderingIdentity)
    #expect(before.renderingChildren[0].id == after.renderingChildren[0].id)
    #expect(after.id == thread[1].id && after.children == thread[1].children)
    #expect(committed.orderedIDs == thread.map(\.id))
  }

  @Test func focalRenderingIdentityKeepsModulesAndRepeatedPlacementsDistinct() async throws {
    let snapshot = try await snapshot(.post, owner: "focal")
    let query = snapshot.binding.query
    let initial = row("local-detail", post: "focal", query: query)
    let first = try await TimelinePresentation.prepare(input(snapshot, rows: [initial]))
    let ancestor = row("ancestor", post: "ancestor", query: query)
    let focal = row("focal-child", post: "focal", query: query)
    let duplicate = row("duplicate", post: "focal", query: query)
    let entry = EntryIdentity(query: query, entryID: "opaque-module")
    let occurrence = OccurrenceIdentity(
      entry: entry, post: PostIdentity(postID: "focal"), sortIndex: "opaque-sort",
      childID: "focal-child")
    let module = TimelineEntryRow(
      id: entry, pinned: false, children: ancestor.children + focal.children + duplicate.children,
      occurrences: [occurrence], preservesContext: true)
    let committed = try await TimelinePresentation.prepare(
      input(snapshot, rows: [module, duplicate], previous: first.rows))
    #expect(first.rows[0].renderingIdentity == committed.rows[0].renderingIdentity)
    #expect(first.rows[0].renderingChildren[0].id == committed.rows[0].renderingChildren[1].id)
    #expect(committed.rows[0].children == module.children)
    #expect(committed.rows[0].occurrences == [occurrence] && committed.rows[0].preservesContext)
    #expect(Set(committed.rows.map(\.renderingIdentity)).count == 2)
    #expect(Set(committed.rows[0].renderingChildren.map(\.id)).count == 3)
    #expect(committed.rows[1].renderingIdentity == .entry(duplicate.id))
    #expect(committed.focalEntry == entry)
  }

  @Test func focalRenderingIdentityChangesWithAccountSessionAndQuery() async throws {
    let snapshot = try await snapshot(.post, owner: "focal")
    let first = try await TimelinePresentation.prepare(
      input(snapshot, rows: [row("local-detail", post: "focal", query: snapshot.binding.query)]))
    for (account, post, sort) in [
      (AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1), "focal", "latest"),
      (AccountRef(id: owner.id, sessionGeneration: 2), "focal", "latest"),
      (owner, "other-post", "latest"), (owner, "focal", "likes"),
    ] {
      let changed = try await self.snapshot(.post, owner: post, account: account, sort: sort)
      let prepared = try await TimelinePresentation.prepare(
        input(
          changed,
          rows: [row("local-detail", post: post, query: changed.binding.query, account: account)]))
      #expect(first.rows[0].renderingIdentity != prepared.rows[0].renderingIdentity)
    }
    let home = try await self.snapshot(.home)
    let homeRow = row("local-detail", post: "focal", query: home.binding.query)
    let prepared = try await TimelinePresentation.prepare(input(home, rows: [homeRow]))
    #expect(prepared.rows[0].renderingIdentity == .entry(homeRow.id))
    #expect(prepared.focalEntry == nil)
  }

  @Test(arguments: [TimelineKind.bookmarks, .community])
  func preparedSearchKeepsContextAndAppearanceAliasesWithoutIndexingHiddenBodies(
    _ timeline: TimelineKind
  )
    async throws
  {
    let snapshot = try await snapshot(timeline)
    let query = snapshot.binding.query
    let rows = [
      row("first", post: "p", query: query), row("duplicate", post: "p", query: query),
      row("context", post: "p", query: query, context: true),
      row("suggested", post: "hidden", query: query, purpose: .followRecommendation),
      row("other", post: "q", query: query, text: "Another body"),
    ]
    let prepared = try await TimelinePresentation.prepare(
      input(
        snapshot, rows: rows, previous: rows, options: .init(deduplicate: true),
        text: "CAFE fixture 中文"))
    #expect(prepared.rows.map(\.id.entryID) == ["first", "context"])
    #expect(prepared.localSearchRows.map(\.id.entryID) == ["first", "context", "other"])
    #expect(prepared.aliases == ["duplicate": "first"])
    #expect(prepared.loadedPostCount == 2 && prepared.matchingPostCount == 1)
    #expect(prepared.indices[rows[2].id] == 1 && prepared.ids["context"] == rows[2].id)
    #expect(Set(prepared.removedIDs) == Set([rows[1].id, rows[3].id, rows[4].id]))
    #expect(prepared.keyboardRoute(for: rows[0].id) == .post(PostIdentity(postID: "p")))
    #expect(prepared.keyboardPost(for: rows[2].id)?.id == PostIdentity(postID: "p"))
    #expect(prepared.keyboardPost(for: rows[3].id) == nil && prepared.keyboardTargets.isEmpty)
    #expect(Set(prepared.exposure.contents.keys) == [PostIdentity(postID: "p")])
    #expect(prepared.exposure.contents[PostIdentity(postID: "p")]?.text == "Café 中文")
    #expect(prepared.rows[1].preservesContext && prepared.containsPost)
    #expect(prepared.rowsChanged && prepared.localRowsChanged && !prepared.stateChanged)
    #expect(rows.count == 5)
  }

  @Test func largePagePreparationComparesBodiesAndBuildsIndicesBeforeInstallation() async throws {
    let snapshot = try await snapshot(.home)
    let query = snapshot.binding.query
    let body = String(repeating: "梧桐 🦜 café ", count: 512)
    let rows = (0..<300).map { row("e\($0)", post: "p\($0)", query: query, text: body) }
    let same = try await TimelinePresentation.prepare(input(snapshot, rows: rows, previous: rows))
    #expect(!same.rowsChanged && !same.stateChanged && same.removedIDs.isEmpty)
    #expect(same.orderedIDs == rows.map(\.id) && same.matchingPostCount == 300)
    #expect(same.indices.count == 300 && same.keyboardTargets.isEmpty)
    #expect(same.keyboardPost(for: rows[0].id)?.id == PostIdentity(postID: "p0"))
    #expect(same.keyboardPost(for: rows[151].id)?.id == PostIdentity(postID: "p151"))
    #expect(same.keyboardRoute(for: rows[299].id) == .post(PostIdentity(postID: "p299")))
    #expect(same.exposure.contents.count == 300)
    #expect(same.exposure.contents[PostIdentity(postID: "p151")]?.text == body)
    var changed = rows
    changed.removeFirst()
    changed.insert(row("new", post: "new", query: query, text: body), at: 0)
    changed[151] = row("e151", post: "p151", query: query, text: body, revision: 2)
    let next = try await TimelinePresentation.prepare(
      input(
        snapshot, rows: changed, previous: rows))
    #expect(next.rowsChanged && next.removedIDs == [rows[0].id])
    #expect(next.indices[rows[151].id] == 151)
    #expect(next.keyboardTargets.isEmpty)
    #expect(next.keyboardPost(for: rows[0].id) == nil)
    #expect(next.keyboardPost(for: changed[0].id)?.id == PostIdentity(postID: "new"))
    #expect(next.keyboardPost(for: rows[151].id)?.counts[.likes] == 2)
    #expect(next.keyboardRoute(for: rows[151].id) == .post(PostIdentity(postID: "p151")))
    #expect(next.exposure.contents.count == 300 && next.matchingPostCount == 300)
    #expect(rows.count == 300 && rows[151].children != next.rows[151].children)
  }

  @Test(arguments: [TimelineKind.user, .userName])
  func profileFlagsArePreparedWithTheSameIdentityRulesAsTheRows(_ timeline: TimelineKind)
    async throws
  {
    let snapshot = try await snapshot(timeline, owner: timeline == .user ? "author" : "FiXtUrE")
    let query = snapshot.binding.query
    let user = UserRowModel(
      id: UserIdentity(userID: "author"), name: "Fixture", username: "fixture", avatar: nil,
      bio: nil, followers: nil, following: nil, available: true)
    let userRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "profile"), pinned: false,
      children: [TimelineChildRow(id: "profile", content: .user(user))], occurrences: [])
    let prepared = try await TimelinePresentation.prepare(input(snapshot, rows: [userRow]))
    #expect(prepared.ownerHeader && prepared.availableProfileOwner && !prepared.containsPost)
    #expect(prepared.keyboardRoute(for: userRow.id) == .user(.id(user.id)))
    #expect(prepared.keyboardPost(for: userRow.id) == nil && prepared.keyboardTargets.isEmpty)
    #expect(prepared.exposure.contents.isEmpty)
  }

  @Test @MainActor func cancelledPreparationDoesNotProduceAPresentation() async throws {
    let snapshot = try await snapshot(.home)
    let input = input(snapshot, rows: [row("a", post: "a", query: snapshot.binding.query)])
    let pending = Task { @MainActor in try await TimelinePresentation.prepare(input) }
    pending.cancel()
    do {
      _ = try await pending.value
      Issue.record("Cancelled CPU preparation returned a presentation")
    } catch is CancellationError {
    }
  }

  @Test func rowVersionsChangeOnlyForChangedValuesAndKeepSeparateLocalSearchBodies() async throws {
    let snapshot = try await snapshot(.bookmarks)
    let query = snapshot.binding.query
    let rows = [row("a", post: "a", query: query), row("b", post: "b", query: query)]
    let first = try await TimelinePresentation.prepare(input(snapshot, rows: rows))
    var nextInput = TimelinePresentationInput(
      snapshot: snapshot, rawRows: rows, previousRows: first.rows,
      previousLocalRows: first.localSearchRows, previousState: snapshot.state,
      newPostEntries: [], noticeDismissed: false, options: .init(), searchText: "Café",
      previousRowVersions: first.rowVersions, previousLocalRowVersions: first.localRowVersions)
    let same = try await TimelinePresentation.prepare(nextInput)
    #expect(
      same.rowVersions == first.rowVersions && same.localRowVersions == first.localRowVersions)
    nextInput = TimelinePresentationInput(
      snapshot: snapshot,
      rawRows: [rows[0], row("b", post: "b", query: query, revision: 2)],
      previousRows: same.rows, previousLocalRows: same.localSearchRows,
      previousState: snapshot.state, newPostEntries: [], noticeDismissed: false,
      options: .init(), searchText: "does not match",
      previousRowVersions: same.rowVersions, previousLocalRowVersions: same.localRowVersions)
    let searched = try await TimelinePresentation.prepare(nextInput)
    #expect(searched.rowVersions.isEmpty && searched.rows.isEmpty)
    #expect(searched.localRowVersions[rows[0].id] == first.localRowVersions[rows[0].id])
    #expect(searched.localRowVersions[rows[1].id] != first.localRowVersions[rows[1].id])
    #expect(searched.localRowVersions.count == 2)
  }

  @Test func aFilteredModuleGetsItsOwnVersionWhileItsMountedOriginalStaysUnchanged() async throws {
    let snapshot = try await snapshot(.community)
    let query = snapshot.binding.query
    let a = row("a", post: "a", query: query)
    let b = row("b", post: "b", query: query, text: "Another body")
    let module = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "module"), pinned: false,
      children: a.children + b.children, occurrences: [], preservesContext: true)
    let first = try await TimelinePresentation.prepare(input(snapshot, rows: [module]))
    let next = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot, rawRows: [module], previousRows: first.rows,
        previousLocalRows: first.localSearchRows, previousState: snapshot.state,
        newPostEntries: [], noticeDismissed: false, options: .init(), searchText: "Café",
        previousRowVersions: first.rowVersions, previousLocalRowVersions: first.localRowVersions))
    #expect(first.keyboardTargets.modules == [0: .init(postIndex: 0, routeIndex: 0)])
    #expect(next.rows.first?.children.map(\.id) == ["a"])
    #expect(next.keyboardTargets.isEmpty)
    #expect(next.keyboardPost(for: module.id)?.id == PostIdentity(postID: "a"))
    #expect(next.keyboardRoute(for: module.id) == .post(PostIdentity(postID: "a")))
    #expect(next.rowVersions[module.id] != first.rowVersions[module.id])
    #expect(next.localRowVersions == first.localRowVersions)
    #expect(next.localSearchRows.first?.children.count == 2)
  }

  @Test func sparseKeyboardTargetsIndexLargeModulesAndSurviveSameIDReplacement() async throws {
    let snapshot = try await snapshot(.home)
    let query = snapshot.binding.query
    func postChild(
      _ childID: String, postID: String?, available: Bool = true, filtered: FilterNotice? = nil
    ) -> TimelineChildRow {
      TimelineChildRow(
        id: childID,
        content: .post(
          PostRowModel(
            id: postID.map { PostIdentity(postID: $0) }, owner: owner, revision: 1, author: nil,
            text: AttributedString("Body \(childID)"), createdAt: nil, counts: [:], media: [],
            quote: nil, repostedBy: nil, article: nil, available: available, filtered: filtered)))
    }

    var largeChildren: [TimelineChildRow] = [
      TimelineChildRow(id: "header", content: .label("Header")),
      TimelineChildRow(
        id: "note",
        content: .notification(AttributedString("Liked"), target: PostIdentity(postID: "note"))),
      TimelineChildRow(id: "gap", content: .gap(.append)),
      postChild("unavail", postID: "u", available: false),
      postChild("nil-id", postID: nil),
      postChild("empty-id", postID: ""),
    ]
    for idx in 0..<200 {
      largeChildren.append(TimelineChildRow(id: "pad-\(idx)", content: .label("Pad \(idx)")))
    }
    let notice = FilterNotice(rule: "safety", source: "local", summary: "Filtered")
    largeChildren.append(postChild("first", postID: "first", filtered: notice))
    largeChildren.append(postChild("second", postID: "second"))

    let largeModule = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "large-module"), pinned: false,
      children: largeChildren, occurrences: [], preservesContext: true)
    let unroutableModule = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "empty-module"), pinned: false,
      children: [
        postChild("e-unavail", postID: "u", available: false),
        postChild("e-nil", postID: nil),
      ], occurrences: [])
    let singleRow = row("single", post: "single-post", query: query)

    let prepared = try await TimelinePresentation.prepare(
      input(snapshot, rows: [largeModule, unroutableModule, singleRow]))
    #expect(
      prepared.keyboardTargets.modules == [
        0: .init(postIndex: 206, routeIndex: 1),
        1: .init(postIndex: nil, routeIndex: nil),
      ])
    #expect(prepared.keyboardRoute(for: largeModule.id) == .post(PostIdentity(postID: "note")))
    let modulePost = try #require(prepared.keyboardPost(for: largeModule.id))
    #expect(modulePost.id == PostIdentity(postID: "first"))
    #expect(
      TimelineKeyboardLike.target(modulePost, owner: owner, enabled: true, revealed: []) == nil)
    #expect(
      TimelineKeyboardLike.target(modulePost, owner: owner, enabled: true, revealed: ["first"])
        == modulePost)
    #expect(prepared.keyboardRoute(for: unroutableModule.id) == nil)
    #expect(prepared.keyboardPost(for: unroutableModule.id) == nil)
    #expect(prepared.keyboardPost(for: singleRow.id)?.id == PostIdentity(postID: "single-post"))
    #expect(prepared.keyboardRoute(for: singleRow.id) == .post(PostIdentity(postID: "single-post")))

    // Same-ID replacement: module becomes single-child row, and single-child row becomes a module
    // whose first openable route (empty postID) differs from its first likeable direct post.
    let shrunkModule = row("large-module", post: "replaced", query: query)
    let expandedSingle = TimelineEntryRow(
      id: singleRow.id, pinned: false,
      children: [postChild("empty", postID: ""), postChild("real", postID: "real")],
      occurrences: [])
    let replaced = try await TimelinePresentation.prepare(
      input(
        snapshot, rows: [shrunkModule, unroutableModule, expandedSingle], previous: prepared.rows))
    #expect(
      replaced.keyboardTargets.modules == [
        1: .init(postIndex: nil, routeIndex: nil),
        2: .init(postIndex: 1, routeIndex: 0),
      ])
    #expect(replaced.keyboardPost(for: largeModule.id)?.id == PostIdentity(postID: "replaced"))
    #expect(replaced.keyboardRoute(for: largeModule.id) == .post(PostIdentity(postID: "replaced")))
    #expect(replaced.keyboardRoute(for: singleRow.id) == .post(PostIdentity(postID: "")))
    #expect(replaced.keyboardPost(for: singleRow.id)?.id == PostIdentity(postID: "real"))
  }

  @Test func reusablePresentationChecksAreScopedToLoadsGenerationAndViewport() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let firstTicket = try await store.begin(.refresh, binding: binding)
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "e1"), sortIndex: "1",
      content: .item(.label("Item")))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []),
      ticket: firstTicket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: firstTicket.generation))
    let base = try await store.snapshot(binding)
    #expect(base.contentRevision != 0)

    var zero = base
    zero.contentRevision = 0
    #expect(!TimelinePresentation.canReuse(from: zero, to: zero))
    #expect(!TimelinePresentation.canReuse(from: base, to: zero))

    let otherBinding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let other = try await store.snapshot(otherBinding)
    #expect(!TimelinePresentation.canReuse(from: base, to: other))

    let loadingTicket = try await store.begin(.refresh, binding: binding)
    let loading = try await store.snapshot(binding)
    #expect(TimelinePresentation.canReuse(from: base, to: loading))
    #expect(TimelinePresentation.reusableStateChanged(from: base.state, to: loading.state))

    try await store.setViewport(
      ViewportAnchor(entryID: "e1", offset: 24), binding: binding, observation: 1)
    await store.fail(loadingTicket, reason: .cancelled)
    let cancelled = try await store.snapshot(binding)
    #expect(TimelinePresentation.canReuse(from: loading, to: cancelled))
    #expect(TimelinePresentation.reusableStateChanged(from: loading.state, to: cancelled.state))
    #expect(!TimelinePresentation.reusableStateChanged(from: cancelled.state, to: cancelled.state))

    let refreshTicket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []),
      ticket: refreshTicket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: refreshTicket.generation))
    let committed = try await store.snapshot(binding)
    #expect(!TimelinePresentation.canReuse(from: cancelled, to: committed))

    let postQuery = QueryIdentity(account: owner.id, timeline: .post, owner: "focal")
    let postBinding = try await store.bind(slotID: UUID(), query: postQuery, account: owner)
    let postBase = try await store.snapshot(postBinding)
    var deletedPost = postBase
    deletedPost.deletedPosts = [PostIdentity(postID: "focal")]
    #expect(!TimelinePresentation.canReuse(from: postBase, to: deletedPost))
  }
}

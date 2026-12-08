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
    #expect(prepared.keyboardRoutes[rows[0].id] == .post(PostIdentity(postID: "p")))
    #expect(prepared.keyboardPosts[rows[2].id]?.id == PostIdentity(postID: "p"))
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
    #expect(same.indices.count == 300 && same.keyboardPosts.count == 300)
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
    #expect(next.keyboardPosts[rows[151].id]?.counts[.likes] == 2)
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
    #expect(prepared.keyboardRoutes[userRow.id] == .user(.id(user.id)))
    #expect(prepared.keyboardPosts.isEmpty && prepared.exposure.contents.isEmpty)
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
    #expect(next.rows.first?.children.map(\.id) == ["a"])
    #expect(next.rowVersions[module.id] != first.rowVersions[module.id])
    #expect(next.localRowVersions == first.localRowVersions)
    #expect(next.localSearchRows.first?.children.count == 2)
  }
}

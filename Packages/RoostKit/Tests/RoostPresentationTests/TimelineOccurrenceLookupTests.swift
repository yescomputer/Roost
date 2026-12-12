import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

struct TimelineOccurrenceLookupTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private let authorID = UserIdentity(userID: "author-1")

  private func textPatch(
    _ postID: String, text: String, quote: PostReference? = nil, repost: PostReference? = nil
  ) -> PostPatch {
    var patch = PostPatch(id: PostIdentity(postID: postID))
    patch.author = .value(authorID)
    patch.content = .value(
      .plain(TextDocument(rawText: text, textRevision: "r1", indexUnit: .unicodeScalar)))
    if let quote {
      patch.quote = .value(quote)
    }
    if let repost {
      patch.repost = .value(repost)
    }
    return patch
  }

  private func authorPatch() -> UserPatch {
    var author = UserPatch(id: authorID, fetchedAt: Date())
    author.name = .value("Reader")
    author.username = .value("reader")
    return author
  }

  private func commitSnapshot(
    query: QueryIdentity,
    posts: [PostPatch],
    entries: [TimelineEntry]
  ) async throws -> TimelineSnapshot {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    delta.posts = posts
    delta.users = [authorPatch()]
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: ticket, lease: lease)
    return try await store.snapshot(binding)
  }

  private func oracleOccurrences(for entry: TimelineEntry, children: [TimelineChildRow])
    -> [OccurrenceIdentity]
  {
    entry.occurrences.filter { occurrence in
      children.contains { child in
        guard child.id == (occurrence.childID ?? entry.id.entryID),
          case .post(let post) = child.content
        else { return false }
        return post.available
      }
    }
  }

  private func oracleOccurrence(for child: TimelineChildRow, in row: TimelineEntryRow)
    -> OccurrenceIdentity?
  {
    row.occurrences.first { ($0.childID ?? row.id.entryID) == child.id }
  }

  private func postRow(_ id: String, text: String = "Body", replyTo: PostIdentity? = nil)
    -> PostRowModel
  {
    PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
      text: AttributedString(text), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true, replyTo: replyTo)
  }

  @Test func singlePostEntriesStayCompactAndPreserveFallbackSemantics() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let availableEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "e-post"), sortIndex: "3",
      content: .item(.post(.present(PostIdentity(postID: "p-1")), repost: nil)))
    let unavailableEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "e-unavail"), sortIndex: "2",
      content: .item(
        .post(.unavailable(PostIdentity(postID: "p-unavail"), reason: "deleted"), repost: nil)))
    let labelEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "e-label"), sortIndex: "1",
      content: .item(.label("Section")))

    let snapshot = try await commitSnapshot(
      query: query,
      posts: [textPatch("p-1", text: "Hello single post")],
      entries: [availableEntry, unavailableEntry, labelEntry])

    let rows = try await TimelineProjector().project(snapshot)
    #expect(rows.count == 3)

    let single = rows[0]
    #expect(single.occurrences.count == 1)
    #expect(single.occurrences[0].childID == nil)
    #expect(single.occurrences[0].post == PostIdentity(postID: "p-1"))
    #expect(single.childOccurrenceMapping == .aligned)
    #expect(single.occurrence(forChildAt: 0) == single.occurrences[0])
    #expect(single.occurrence(forChildAt: -1) == nil)
    #expect(single.occurrence(forChildAt: 1) == nil)
    #expect(single.renderingChildren.count == 1)
    #expect(single.renderingChildren[0].index == 0)
    #expect(single.renderingChildren[0].id == .child("e-post"))
    #expect(single.renderingChildren[0].occurrence == single.occurrences[0])

    let unavailable = rows[1]
    #expect(unavailable.occurrences.isEmpty)
    #expect(unavailable.childOccurrenceMapping == .none)
    #expect(unavailable.occurrence(forChildAt: 0) == nil)
    #expect(unavailable.renderingChildren[0].occurrence == nil)

    let label = rows[2]
    #expect(label.occurrences.isEmpty)
    #expect(label.childOccurrenceMapping == .none)
    #expect(label.renderingChildren[0].occurrence == nil)

    // Single child matching a later occurrence uses `.single` with first-match semantics.
    let singleEntryID = EntryIdentity(query: query, entryID: "e-single-offset")
    let occ0 = OccurrenceIdentity(
      entry: singleEntryID, post: PostIdentity(postID: "other"), sortIndex: "1", childID: "other")
    let occ1 = OccurrenceIdentity(
      entry: singleEntryID, post: PostIdentity(postID: "first"), sortIndex: "1", childID: "target")
    let occ2 = OccurrenceIdentity(
      entry: singleEntryID, post: PostIdentity(postID: "second"), sortIndex: "1", childID: "target")
    let offsetRow = TimelineEntryRow(
      id: singleEntryID, pinned: false,
      children: [TimelineChildRow(id: "target", content: .post(postRow("first")))],
      occurrences: [occ0, occ1, occ2])
    #expect(offsetRow.childOccurrenceMapping == .single(1))
    #expect(offsetRow.occurrence(forChildAt: 0) == occ1)
    #expect(offsetRow.renderingChildren[0].occurrence == occ1)
  }

  @Test func largeModuleProjectionAndLookupMatchOracleAndStayAligned() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let count = 300
    let patches = (0..<count).map { index in
      textPatch("post-\(index)", text: "Module item \(index)")
    }
    let items = (0..<count).map { index in
      TimelineModuleItem(
        id: "child-\(index)",
        content: .post(.present(PostIdentity(postID: "post-\(index)")), repost: nil))
    }
    let moduleEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "module-300"), sortIndex: "1000",
      content: .module(items))

    let snapshot = try await commitSnapshot(query: query, posts: patches, entries: [moduleEntry])
    let rows = try await TimelineProjector().project(snapshot)
    let module = try #require(rows.first)

    #expect(module.children.count == count)
    #expect(module.occurrences.count == count)
    #expect(module.occurrences == oracleOccurrences(for: moduleEntry, children: module.children))
    #expect(module.childOccurrenceMapping == .aligned)
    #expect(module.renderingChildren.count == count)

    for (expectedIndex, rendered) in module.renderingChildren.enumerated() {
      #expect(rendered.index == expectedIndex)
      #expect(rendered.id == .child("child-\(expectedIndex)"))
      #expect(rendered.child == module.children[expectedIndex])
      let expected = module.occurrences[expectedIndex]
      #expect(rendered.occurrence == expected)
      #expect(module.occurrence(forChildAt: expectedIndex) == expected)
    }
  }

  @Test func moduleProjectionFiltersOccurrencesLinearlyForHiddenWarnedUnavailableRepostsAndQuotes()
    async throws
  {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let originalID = PostIdentity(postID: "p-orig")
    let outerRepostID = PostIdentity(postID: "p-repost-outer")
    let removedRepostOuterID = PostIdentity(postID: "p-removed-outer")
    let quotedWarnID = PostIdentity(postID: "p-quoted-warn")
    let quotedHideID = PostIdentity(postID: "p-quoted-hide")

    let patches = [
      textPatch("p-plain", text: "Plain update"),
      textPatch("p-warn", text: "Contains spoiler"),
      textPatch("p-hide", text: "Blocked spam"),
      textPatch("p-orig", text: "Original reposted post"),
      textPatch("p-repost-outer", text: "Outer repost shell", repost: .present(originalID)),
      textPatch("p-removed-outer", text: "Removed repost shell", repost: .present(originalID)),
      textPatch("p-quoted-warn", text: "Quoted spoiler"),
      textPatch("p-quoted-hide", text: "Quoted spam"),
      textPatch("p-quote-warn", text: "Commenting", quote: .present(quotedWarnID)),
      textPatch("p-quote-hide", text: "Amplifying", quote: .present(quotedHideID)),
    ]

    let items: [TimelineModuleItem] = [
      TimelineModuleItem(
        id: "c-plain", content: .post(.present(PostIdentity(postID: "p-plain")), repost: nil)),
      TimelineModuleItem(
        id: "c-warn", content: .post(.present(PostIdentity(postID: "p-warn")), repost: nil)),
      TimelineModuleItem(
        id: "c-hide", content: .post(.present(PostIdentity(postID: "p-hide")), repost: nil)),
      TimelineModuleItem(
        id: "c-unavail",
        content: .post(
          .unavailable(PostIdentity(postID: "p-unavail"), reason: "deleted"), repost: nil)),
      TimelineModuleItem(
        id: "c-repost",
        content: .post(
          .present(outerRepostID),
          repost: RepostContext(
            outerPost: outerRepostID, actor: authorID, original: .present(originalID)))),
      TimelineModuleItem(
        id: "c-removed-repost",
        content: .post(
          .present(removedRepostOuterID),
          repost: RepostContext(
            outerPost: removedRepostOuterID, actor: authorID, original: .present(originalID)))),
      TimelineModuleItem(
        id: "c-gap", content: .cursor(.showMore("more"), TimelineCursor(token: "cursor-1"))),
      TimelineModuleItem(
        id: "c-quote-warn",
        content: .post(.present(PostIdentity(postID: "p-quote-warn")), repost: nil)),
      TimelineModuleItem(
        id: "c-quote-hide",
        content: .post(.present(PostIdentity(postID: "p-quote-hide")), repost: nil)),
    ]

    let moduleEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "module-mixed"), sortIndex: "50",
      content: .module(items))

    let committed = try await commitSnapshot(query: query, posts: patches, entries: [moduleEntry])
    var snapshot = committed
    snapshot.removedReposts = [removedRepostOuterID]

    let rules = try FilterRuleSet.compile([
      FilterRule(
        id: "warn-spoiler", order: 0,
        expression: FilterExpression(kind: .keyword, source: "spoiler"), fields: .text,
        action: .warn),
      FilterRule(
        id: "hide-spam", order: 1,
        expression: FilterExpression(kind: .keyword, source: "spam"), fields: .text,
        action: .hide),
    ]).get()

    let rows = try await TimelineProjector().project(snapshot, filters: rules)
    let module = try #require(rows.first)

    #expect(
      module.children.map(\.id) == [
        "c-plain", "c-warn", "c-unavail", "c-repost", "c-gap", "c-quote-warn",
      ])
    #expect(module.occurrences == oracleOccurrences(for: moduleEntry, children: module.children))
    #expect(module.occurrences.map(\.childID) == ["c-plain", "c-warn", "c-repost", "c-quote-warn"])
    #expect(
      module.occurrences.map(\.post.postID) == ["p-plain", "p-warn", "p-orig", "p-quote-warn"])
    #expect(module.childOccurrenceMapping == .indexed([0, 1, -1, 2, -1, 3]))

    for rendered in module.renderingChildren {
      #expect(rendered.occurrence == oracleOccurrence(for: rendered.child, in: module))
      #expect(module.occurrence(forChildAt: rendered.index) == rendered.occurrence)
    }
    #expect(module.renderingChildren[2].occurrence == nil)
    #expect(module.renderingChildren[3].occurrence?.post == originalID)
    #expect(module.renderingChildren[4].occurrence == nil)
    #expect(module.renderingChildren[5].occurrence?.post == PostIdentity(postID: "p-quote-warn"))
  }

  @Test func duplicateChildIDsPreserveFirstMatchSemanticsInProjectionAndRendering() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let patches = [
      textPatch("p-dup-1", text: "First duplicate"),
      textPatch("p-dup-2", text: "Second duplicate"),
      textPatch("p-mixed-avail", text: "Available duplicate"),
      textPatch("p-unique", text: "Unique"),
    ]
    let items: [TimelineModuleItem] = [
      TimelineModuleItem(
        id: "dup-both", content: .post(.present(PostIdentity(postID: "p-dup-1")), repost: nil)),
      TimelineModuleItem(
        id: "dup-both", content: .post(.present(PostIdentity(postID: "p-dup-2")), repost: nil)),
      TimelineModuleItem(
        id: "dup-mixed",
        content: .post(.present(PostIdentity(postID: "p-mixed-avail")), repost: nil)),
      TimelineModuleItem(
        id: "dup-mixed",
        content: .post(
          .unavailable(PostIdentity(postID: "p-mixed-unavail"), reason: "deleted"), repost: nil)),
      TimelineModuleItem(
        id: "dup-unavail-first",
        content: .post(
          .unavailable(PostIdentity(postID: "p-unavail-first"), reason: "deleted"), repost: nil)),
      TimelineModuleItem(
        id: "dup-unavail-first",
        content: .post(.present(PostIdentity(postID: "p-mixed-avail")), repost: nil)),
      TimelineModuleItem(
        id: "unique", content: .post(.present(PostIdentity(postID: "p-unique")), repost: nil)),
    ]
    let moduleEntry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "module-dups"), sortIndex: "20",
      content: .module(items))

    let snapshot = try await commitSnapshot(query: query, posts: patches, entries: [moduleEntry])
    let rows = try await TimelineProjector().project(snapshot)
    let module = try #require(rows.first)

    #expect(module.occurrences == oracleOccurrences(for: moduleEntry, children: module.children))
    #expect(module.occurrences.count == 5)
    #expect(module.childOccurrenceMapping == .indexed([0, 0, 2, 2, -1, -1, 4]))

    for rendered in module.renderingChildren {
      #expect(rendered.occurrence == oracleOccurrence(for: rendered.child, in: module))
    }
    #expect(module.renderingChildren[0].occurrence?.post == PostIdentity(postID: "p-dup-1"))
    #expect(module.renderingChildren[1].occurrence?.post == PostIdentity(postID: "p-dup-1"))
    #expect(module.renderingChildren[2].occurrence?.post == PostIdentity(postID: "p-mixed-avail"))
    #expect(module.renderingChildren[3].occurrence?.post == PostIdentity(postID: "p-mixed-avail"))
    #expect(module.renderingChildren[4].occurrence == nil)
    #expect(module.renderingChildren[5].occurrence == nil)
    #expect(module.renderingChildren[6].occurrence?.post == PostIdentity(postID: "p-unique"))

    // Reordered occurrences and nil childID falling back to entryID preserve first-match order.
    let entryID = EntryIdentity(query: query, entryID: "entry-root")
    let occNilFirst = OccurrenceIdentity(
      entry: entryID, post: PostIdentity(postID: "root-1"), sortIndex: "1", childID: nil)
    let occNilSecond = OccurrenceIdentity(
      entry: entryID, post: PostIdentity(postID: "root-2"), sortIndex: "1", childID: "entry-root")
    let occChild = OccurrenceIdentity(
      entry: entryID, post: PostIdentity(postID: "child-1"), sortIndex: "1", childID: "c-2")
    let manual = TimelineEntryRow(
      id: entryID, pinned: false,
      children: [
        TimelineChildRow(id: "c-2", content: .post(postRow("child-1"))),
        TimelineChildRow(id: "entry-root", content: .post(postRow("root-1"))),
        TimelineChildRow(id: "missing", content: .post(postRow("none"))),
      ],
      occurrences: [occNilFirst, occNilSecond, occChild])
    #expect(manual.childOccurrenceMapping == .indexed([2, 0, -1]))
    #expect(manual.renderingChildren[0].occurrence == occChild)
    #expect(manual.renderingChildren[1].occurrence == occNilFirst)
    #expect(manual.renderingChildren[2].occurrence == nil)
  }

  @Test func focalIdentityNoOccurrenceFallbackAndDownstreamFiltersPreserveLookup() async throws {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "focal")
    let snapshot = try await commitSnapshot(query: query, posts: [], entries: [])
    let entryID = EntryIdentity(query: query, entryID: "thread-module")
    let focalOcc = OccurrenceIdentity(
      entry: entryID, post: PostIdentity(postID: "focal"), sortIndex: "9", childID: "focal-child")
    let replyOcc = OccurrenceIdentity(
      entry: entryID, post: PostIdentity(postID: "reply"), sortIndex: "9", childID: "reply-child")

    let module = TimelineEntryRow(
      id: entryID, pinned: false,
      children: [
        TimelineChildRow(id: "ancestor", content: .post(postRow("ancestor", text: "Ancestor"))),
        TimelineChildRow(id: "focal-child", content: .post(postRow("focal", text: "Focal"))),
        TimelineChildRow(
          id: "reply-child",
          content: .post(
            postRow("reply", text: "Reply text", replyTo: PostIdentity(postID: "focal")))),
      ],
      occurrences: [focalOcc, replyOcc], preservesContext: true)
    let fallbackRow = TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: "no-occ"), pinned: false,
      children: [
        TimelineChildRow(id: "a", content: .post(postRow("a"))),
        TimelineChildRow(id: "b", content: .post(postRow("b"))),
      ],
      occurrences: [])

    let prepared = try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot, rawRows: [module, fallbackRow], previousRows: [],
        previousLocalRows: [], previousState: snapshot.state, newPostEntries: [],
        noticeDismissed: false, options: .init(), searchText: ""))

    let preparedModule = prepared.rows[0]
    #expect(preparedModule.focalChildID == "focal-child")
    #expect(
      preparedModule.renderingChildren.map(\.id) == [
        .child("ancestor"), .focal, .child("reply-child"),
      ])
    #expect(preparedModule.renderingChildren[0].occurrence == nil)
    #expect(preparedModule.renderingChildren[1].occurrence == focalOcc)
    #expect(preparedModule.renderingChildren[2].occurrence == replyOcc)

    let preparedFallback = prepared.rows[1]
    #expect(preparedFallback.childOccurrenceMapping == .none)
    #expect(preparedFallback.renderingChildren[0].occurrence == nil)
    #expect(preparedFallback.renderingChildren[1].occurrence == nil)

    // Downstream ReadingProjection and LoadedPostSearch rebuild compact occurrence mappings.
    let withoutReplies = ReadingProjection(
      [module], options: .init(hiddenPostTypes: [.replies]))
    let filteredModule = try #require(withoutReplies.rows.first)
    #expect(filteredModule.children.map(\.id) == ["ancestor", "focal-child"])
    #expect(filteredModule.childOccurrenceMapping == .indexed([-1, 0]))
    #expect(filteredModule.renderingChildren[0].occurrence == nil)
    #expect(filteredModule.renderingChildren[1].occurrence == focalOcc)

    let searched = LoadedPostSearch.filter([module], text: "Reply")
    let searchedModule = try #require(searched.first)
    #expect(searchedModule.children.map(\.id) == ["reply-child"])
    #expect(searchedModule.childOccurrenceMapping == .aligned)
    #expect(searchedModule.renderingChildren[0].occurrence == replyOcc)
  }
}

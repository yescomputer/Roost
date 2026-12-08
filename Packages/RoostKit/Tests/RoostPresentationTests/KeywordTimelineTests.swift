import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostUI

struct KeywordTimelineTests {
  private let owner = AccountRef(id: AccountID(userID: "keyword-reader"), sessionGeneration: 1)

  private func snapshot(
    _ kind: TimelineKind, count: Int = 5, focal: Bool = true, visibleQuote: Bool = true,
    replyLinks: Bool = true, repeatedContext: Bool = false
  ) async throws
    -> TimelineSnapshot
  {
    let query = QueryIdentity(account: owner.id, timeline: kind, owner: "p1")
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    delta.posts = (0..<count).map { index in
      var post = PostPatch(id: PostIdentity(postID: "p\(index)"))
      let text = index < 3 ? "屏蔽 Café .* context-\(index)" : "visible \(index)"
      post.content = .value(
        .plain(TextDocument(rawText: text, textRevision: text, indexUnit: .unicodeScalar)))
      if index > 0, replyLinks {
        post.replyTo = .value(PostIdentity(postID: index == 1 ? "p0" : "p1"))
      }
      post.author = .value(UserIdentity(userID: "author"))
      if index == 3 {
        let quote = PostIdentity(postID: "p2")
        post.quote = .value(
          visibleQuote ? .present(quote) : .unavailable(quote, reason: "restricted"))
      }
      return post
    }
    var user = UserPatch(id: UserIdentity(userID: "author"), fetchedAt: Date())
    user.name = .value("广告")
    user.username = .value("spam")
    delta.users = [user]
    var children = (0..<count).filter { focal || $0 != 1 }.map {
      TimelineModuleItem(
        id: "child-\($0)", content: .post(.present(PostIdentity(postID: "p\($0)")), repost: nil))
    }
    if repeatedContext {
      children.append(
        TimelineModuleItem(
          id: "repeated-context", content: .post(.present(PostIdentity(postID: "p0")), repost: nil))
      )
    }
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "thread"), sortIndex: "opaque",
      content: .module(count > 300 ? Array(children.prefix(301)) : children))
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query,
          direction: .refresh, instructions: [.add([entry])],
          cursors: count > 300 ? [.showMore("thread"): .value(TimelineCursor(token: "more"))] : [:]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    if count > 300 {
      let append = try await store.begin(.module("thread"), binding: binding)
      try await store.commit(
        NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: query,
            direction: .module("thread"),
            instructions: [.addToModule("thread", Array(children.dropFirst(301)), prepend: false)],
            cursors: [:]), issues: []), ticket: append,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: append.generation))
    }
    return try await store.snapshot(binding)
  }

  private func prepare(
    _ snapshot: TimelineSnapshot, feed: String = "", replies: String = "",
    global: FilterRuleSet = .empty
  ) async throws -> TimelinePresentation {
    let raw = try await TimelineProjector().project(snapshot, filters: global)
    return try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot, rawRows: raw, previousRows: [], previousLocalRows: [],
        previousState: nil, newPostEntries: [], noticeDismissed: false, options: .init(),
        searchText: "",
        feedKeywords: KeywordFilterList(text: feed).makeMatcher(),
        replyKeywords: KeywordFilterList(text: replies).makeMatcher()))
  }

  private func ids(_ rows: [TimelineEntryRow]) -> [String] {
    rows.flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post.id?.postID } else { nil }
    }
  }

  @Test(
    arguments: TimelineKind.allCases.filter { ![.post, .hiddenReplies, .editHistory].contains($0) })
  func feedKeywordsApplyToEveryExistingPostTimelineButReplyKeywordsDoNot(_ kind: TimelineKind)
    async throws
  {
    let snapshot = try await snapshot(kind)
    #expect(try await ids(prepare(snapshot, feed: "CAFE\u{301}").rows) == ["p4"])
    #expect(try await ids(prepare(snapshot, replies: "屏蔽").rows) == ["p0", "p1", "p2", "p3", "p4"])
  }

  @Test func editHistoryKeepsEveryVersionRegardlessOfScopedKeywords() async throws {
    let snapshot = try await snapshot(.editHistory)
    let expected = ["p0", "p1", "p2", "p3", "p4"]
    #expect(try await ids(prepare(snapshot, feed: "屏蔽\nvisible").rows) == expected)
    #expect(try await ids(prepare(snapshot, replies: "屏蔽\nvisible").rows) == expected)
    let global = try FilterRuleSet.compile([
      FilterRule(id: "global", order: 0, expression: .init(kind: .keyword, source: "屏蔽"))
    ]).get()
    #expect(try await ids(prepare(snapshot, feed: "visible", global: global).rows) == ["p4"])
  }

  @Test func repliesNeverHideTheFocalOrAncestorsAndFeedKeywordsDoNotCrossIntoDetails() async throws
  {
    let snapshot = try await snapshot(.post)
    #expect(try await ids(prepare(snapshot, feed: "屏蔽").rows) == ["p0", "p1", "p2", "p3", "p4"])
    let filtered = try await prepare(snapshot, replies: "屏蔽")
    #expect(ids(filtered.rows) == ["p0", "p1", "p4"])
    #expect(filtered.focalEntry?.entryID == "thread")
    #expect(filtered.rows[0].focalChildID == "child-1")
    #expect(filtered.rows[0].preservesContext)
    #expect(filtered.rows[0].occurrences.map(\.post.postID) == ["p0", "p1", "p4"])
    #expect(filtered.hasFilteredReplies)
  }

  @Test func hiddenRepliesUseOnlyReplyKeywordsAndGlobalRulesStillHideContext() async throws {
    let hidden = try await self.snapshot(.hiddenReplies)
    #expect(try await ids(prepare(hidden, feed: "屏蔽").rows) == ["p0", "p1", "p2", "p3", "p4"])
    #expect(try await ids(prepare(hidden, replies: ".*").rows) == ["p4"])
    let global = try FilterRuleSet.compile([
      FilterRule(id: "global", order: 0, expression: .init(kind: .keyword, source: "屏蔽"))
    ]).get()
    let detail = try await snapshot(.post)
    #expect(try await ids(prepare(detail, replies: "屏蔽", global: global).rows) == ["p4"])
  }

  @Test func missingFocalDoesNotGuessThatContextIsReplies() async throws {
    let partial = try await snapshot(.post, focal: false)
    #expect(try await ids(prepare(partial, replies: "屏蔽").rows) == ["p0", "p2", "p3", "p4"])
  }

  @Test func unavailableQuotesAndAuthorFieldsAreNeverMatched() async throws {
    let feed = try await snapshot(.home, visibleQuote: false)
    #expect(try await ids(prepare(feed, feed: "屏蔽").rows) == ["p3", "p4"])
    #expect(try await ids(prepare(feed, feed: "广告\nSPAM").rows) == ["p0", "p1", "p2", "p3", "p4"])
    let detail = try await snapshot(.post, visibleQuote: false)
    #expect(try await ids(prepare(detail, replies: "屏蔽").rows) == ["p0", "p1", "p3", "p4"])
    #expect(
      try await ids(prepare(detail, replies: "广告\nSPAM").rows) == ["p0", "p1", "p2", "p3", "p4"])
  }

  @Test func hidingTheFocalWithAGlobalRuleDoesNotTurnItsAncestorsIntoReplies() async throws {
    let snapshot = try await snapshot(.post)
    let global = try FilterRuleSet.compile([
      FilterRule(id: "global", order: 0, expression: .init(kind: .keyword, source: "context-1"))
    ]).get()
    let filtered = try await prepare(snapshot, replies: "屏蔽", global: global)
    #expect(ids(filtered.rows) == ["p0", "p4"])
    #expect(filtered.focalEntry == nil)
  }

  @Test func compiledScopesCanBeReusedAcrossFullWindowsWithoutMatchingAuthorFields() async throws {
    let keywords = try KeywordFilterList(
      text: ((0..<499).map { "needle-\($0)~" } + ["visible"]).joined(separator: "\n"))
    let feed = keywords.makeMatcher()
    let replies = keywords.makeMatcher()
    for kind in [TimelineKind.home, .post] {
      let snapshot = try await snapshot(kind, count: 300)
      let raw = try await TimelineProjector().project(snapshot)
      let input = TimelinePresentationInput(
        snapshot: snapshot, rawRows: raw, previousRows: [],
        previousLocalRows: [], previousState: nil, newPostEntries: [], noticeDismissed: false,
        options: .init(), searchText: "", feedKeywords: feed, replyKeywords: replies)
      for _ in 0..<2 {
        let presentation = try await TimelinePresentation.prepare(input)
        #expect(ids(presentation.rows) == ["p0", "p1", "p2"])
      }
    }
  }

  @Test func allHiddenRepliesShowTheFilteredEmptyStateButASurvivingNestedReplyDoesNot() async throws
  {
    let snapshot = try await snapshot(.post, count: 3)
    let presentation = try await prepare(snapshot, replies: "屏蔽")
    let posts = presentation.rows.flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { post } else { nil }
    }
    #expect(
      DetailRepliesEmptyState.resolve(
        focal: PostIdentity(postID: "p1"), posts: posts,
        fresh: true, loading: false, failed: false, incomplete: false, revealed: [],
        hiddenReplies: presentation.hasFilteredReplies) == .filtered)
    var nested = try #require(posts.last)
    nested = PostRowModel(
      id: PostIdentity(postID: "nested"), owner: owner, revision: 1,
      author: nil, text: AttributedString("visible"), createdAt: nil, counts: [:], media: [],
      quote: nil,
      repostedBy: nil, article: nil, available: true, replyTo: PostIdentity(postID: "p2"))
    #expect(
      DetailRepliesEmptyState.resolve(
        focal: PostIdentity(postID: "p1"), posts: posts + [nested],
        fresh: true, loading: false, failed: false, incomplete: false, revealed: [],
        hiddenReplies: true) == nil)
  }

  @Test func hidingAWindowBoundaryKeepsTheOmissionOnTheNextSurvivingChild() async throws {
    let snapshot = try await snapshot(.post, count: 331)
    let raw = try await TimelineProjector().project(snapshot)
    #expect(raw[0].children[0].id == "child-0" && raw[0].children[1].id == "child-1")
    #expect(raw[0].windowGaps == ["child-31"])
    let presentation = try await prepare(snapshot, replies: "visible 31")
    #expect(presentation.rows[0].windowGaps == ["child-32"])
    #expect(!presentation.rows[0].children.contains { $0.id == "child-31" })
    #expect(
      presentation.rows[0].children[0].id == "child-0"
        && presentation.rows[0].children[1].id == "child-1")
  }

  @Test func filteredEmptyRepliesUsePlacementContextWhenParentMetadataIsMissing() async throws {
    let snapshot = try await snapshot(.post, count: 3)
    let filtered = try await prepare(snapshot, replies: "屏蔽")
    let posts = filtered.rows.flatMap(\.children).compactMap { child -> PostRowModel? in
      guard case .post(var post) = child.content else { return nil }
      post.replyTo = nil
      return post
    }
    for incomplete in [false, true] {
      #expect(
        DetailRepliesEmptyState.resolve(
          focal: PostIdentity(postID: "p1"), posts: posts,
          fresh: true, loading: false, failed: false, incomplete: incomplete, revealed: [],
          hiddenReplies: filtered.hasFilteredReplies) == .filtered)
    }
    let hidden = try await self.snapshot(.hiddenReplies)
    let all = try await prepare(hidden, replies: "屏蔽\nvisible")
    #expect(all.rows.isEmpty && all.hasFilteredReplies)
  }

  @Test func repeatedAncestorPlacementsStayVisibleWithoutParentMetadata() async throws {
    let snapshot = try await snapshot(.post, replyLinks: false, repeatedContext: true)
    #expect(try await ids(prepare(snapshot, replies: "屏蔽").rows) == ["p0", "p1", "p4", "p0"])
  }
}

import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostText
import Testing

@testable import RoostUI

/// What a timeline page reads on every body pass is worked out once, with the rows, and says
/// the same as the scans it replaced.
@MainActor struct TimelinePageFactsTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)

  private func snapshot(_ timeline: TimelineKind, owner: String? = nil) async throws
    -> TimelineSnapshot
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: self.owner.id, timeline: timeline, owner: owner)
    let binding = try await store.bind(slotID: UUID(), query: query, account: self.owner)
    return try await store.snapshot(binding)
  }
  private func user(_ id: String, name: String, username: String, posts: Int? = nil)
    -> UserRowModel
  {
    var user = UserRowModel(
      id: UserIdentity(userID: id), name: name, username: username, avatar: nil, bio: nil,
      followers: nil, following: nil, available: true)
    user.posts = posts
    return user
  }
  private func row(_ entry: String, query: QueryIdentity, _ content: TimelineRowContent)
    -> TimelineEntryRow
  {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: false,
      children: [TimelineChildRow(id: entry, content: content)], occurrences: [])
  }
  private func post(_ id: String, author: UserRowModel, likes: Int = 0, replyTo: String? = nil)
    -> PostRowModel
  {
    PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: author,
      text: AttributedString("text"), createdAt: nil, counts: [.likes: likes], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true,
      replyTo: replyTo.map { PostIdentity(postID: $0) })
  }
  private func prepare(_ snapshot: TimelineSnapshot, rows: [TimelineEntryRow]) async throws
    -> TimelinePresentation
  {
    try await TimelinePresentation.prepare(
      TimelinePresentationInput(
        snapshot: snapshot, rawRows: rows, previousRows: [], previousLocalRows: [],
        previousState: snapshot.state, newPostEntries: [], noticeDismissed: false,
        options: .init(), searchText: ""))
  }

  @Test func profileFactsNameTheOwnerCountItsPostsAndOrderByPopularity() async throws {
    let snapshot = try await snapshot(.userName, owner: "Owner")
    let query = snapshot.binding.query
    let profile = user("7", name: "Profile owner", username: "owner", posts: 12)
    let rows = [
      row("header", query: query, .user(profile)),
      row("quiet", query: query, .post(post("1", author: profile, likes: 1))),
      row("loud", query: query, .post(post("2", author: profile, likes: 9))),
    ]
    let facts = try await prepare(snapshot, rows: rows).facts
    #expect(facts.entityTitle == "Profile owner")
    #expect(facts.ownerPostCount == 12)
    #expect(!facts.showsAccount)
    #expect(facts.popularRows?.map(\.id.entryID) == ["header", "loud", "quiet"])
    #expect(
      facts.popularRows
        == ProfilePostSorting.orderedRows(
          rows, sort: .popular, timeline: .userName, owner: "Owner"))
  }

  @Test func listFactsReadTheHeaderAndOwnListsComeFirst() async throws {
    let list = try await snapshot(.list, owner: "L1")
    let header = ListSummary(id: "L1", name: "Reading list")
    let listFacts = try await prepare(
      list, rows: [row("header", query: list.binding.query, .list(header))]
    ).facts
    #expect(listFacts.listHeader == header && listFacts.entityTitle == "Reading list")

    let community = try await snapshot(.community, owner: "C1")
    let communityHeader = CommunitySummary(id: "C1", name: "Swift Readers")
    let communityFacts = try await prepare(
      community, rows: [row("header", query: community.binding.query, .community(communityHeader))]
    ).facts
    #expect(communityFacts.entityTitle == "Swift Readers")

    let lists = try await snapshot(.lists)
    let query = lists.binding.query
    let rows = [
      row("suggested", query: query, .list(ListSummary(id: "a", name: "A", ownerID: "x"))),
      row("followed", query: query, .list(ListSummary(id: "b", name: "B", following: true))),
      row("own", query: query, .list(ListSummary(id: "c", name: "C", ownerID: "reader"))),
    ]
    let prepared = try await prepare(lists, rows: rows)
    #expect(prepared.rows.map(\.id.entryID) == ["followed", "own", "suggested"])
    #expect(prepared.orderedIDs == prepared.rows.map(\.id))
  }

  @Test func postFactsFindOnlyTheAccountsOwnRootPost() async throws {
    let snapshot = try await snapshot(.post, owner: "root")
    let query = snapshot.binding.query
    let me = user("reader", name: "Me", username: "me")
    let other = user("9", name: "Other", username: "other")
    let own = try await prepare(
      snapshot, rows: [row("root", query: query, .post(post("root", author: me)))]
    ).facts
    #expect(own.managementRoot == PostIdentity(postID: "root"))
    let reply = try await prepare(
      snapshot, rows: [row("root", query: query, .post(post("root", author: me, replyTo: "up")))]
    ).facts
    #expect(reply.managementRoot == nil)
    let theirs = try await prepare(
      snapshot, rows: [row("root", query: query, .post(post("root", author: other)))]
    ).facts
    #expect(theirs.managementRoot == nil)
  }

  @Test func unchangedRowsKeepTheirVersionsAndReorderedRowsCountAsChanged() async throws {
    let snapshot = try await snapshot(.home)
    let query = snapshot.binding.query
    let author = user("1", name: "A", username: "a")
    let rows = ["x", "y"].map { row($0, query: query, .post(post($0, author: author))) }
    let first = try await prepare(snapshot, rows: rows)
    func again(_ next: [TimelineEntryRow]) async throws -> TimelinePresentation {
      try await TimelinePresentation.prepare(
        TimelinePresentationInput(
          snapshot: snapshot, rawRows: next, previousRows: first.rows, previousLocalRows: [],
          previousState: snapshot.state, newPostEntries: [], noticeDismissed: false,
          options: .init(), searchText: "", previousRowVersions: first.rowVersions))
    }
    let same = try await again(rows)
    #expect(!same.rowsChanged && same.rowVersions == first.rowVersions)
    let swapped = try await again(rows.reversed())
    #expect(swapped.rowsChanged && swapped.rowVersions == first.rowVersions)
    let fewer = try await again([rows[0]])
    #expect(fewer.rowsChanged)
  }

  @Test @MainActor func textLayoutComputesTruncationWithoutPrescreeningBound() {
    let cache = PostTextLayoutCache(capacity: 32)
    let short = AttributedString("A short post")
    let shortLayout = cache.layout(
      attributed: short, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 3,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(!shortLayout.isTruncated && shortLayout.lines.count == 1)
    let fourLines = AttributedString((1...4).map(String.init).joined(separator: "\n"))
    let clamped = cache.layout(
      attributed: fourLines, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 3,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(clamped.isTruncated && clamped.lines.count == 3)
    let fits = cache.layout(
      attributed: fourLines, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 4,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(!fits.isTruncated && fits.lines.count == 4)
    let long = AttributedString(String(repeating: "word ", count: 200))
    let longLayout = cache.layout(
      attributed: long, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 10,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(longLayout.isTruncated && longLayout.lines.count == 10)
    let cjk = cache.layout(
      attributed: AttributedString("中文"), width: 300, fontSize: 17, lineSpacing: 4.5, lineLimit: 1,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(!cjk.isTruncated && cjk.lines.count == 1)
  }

  @Test func textScriptMatchesTheParagraphScan() {
    for text in [
      "Hello", "\u{05E9}\u{05DC}\u{05D5}\u{05DD} world",
      "123\n\u{0645}\u{0631}\u{062D}\u{0628}\u{0627}",
      "\u{2067}\u{05E9}\u{2069} latin", "\u{2067}open isolate\nשלום", "中文内容 text", "", "123 !?",
    ] {
      #expect(
        ParagraphDirection.firstStrong(in: text.unicodeScalars)
          == ParagraphDirection.dominant(in: text))
      let script = TextScript(AttributedString(text))
      #expect(script.rightToLeft == (ParagraphDirection.dominant(in: text) == .rightToLeft))
      #expect(script.cjk == ReadingLineHeight.isCJKDominant(text))
      #expect(
        ParagraphDirection.containsRightToLeft(text)
          || ParagraphDirection.dominant(in: text) != .rightToLeft)
    }
  }

  @Test func readingBodyDropsTheRepeatedReplyHandleAndFollowsReplyChanges() {
    var post = PostRowModel(
      id: PostIdentity(postID: "1"), owner: owner, revision: 1, author: nil,
      text: AttributedString("@someone שלום"), createdAt: nil, counts: [:], media: [],
      quote: nil, repostedBy: nil, article: nil, available: true,
      replyTo: PostIdentity(postID: "0"),
      replyHandle: "someone")
    #expect(post.readingBody?.text == AttributedString("שלום"))
    #expect(post.readingBody?.script.rightToLeft == true)
    post.replyHandle = nil
    #expect(post.readingBody?.text == AttributedString("@someone שלום"))
    #expect(post.readingBody?.script.rightToLeft == false)
  }
}

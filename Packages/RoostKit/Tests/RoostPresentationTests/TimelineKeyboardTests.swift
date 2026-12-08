import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct TimelineKeyboardTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }

  private func post(
    _ id: String?, available: Bool = true, quote: QuoteRowModel? = nil,
    filtered: FilterNotice? = nil, account: AccountRef? = nil
  ) -> TimelineRowContent {
    .post(
      PostRowModel(
        id: id.map { PostIdentity(postID: $0) }, owner: account ?? owner, revision: 1, author: nil,
        text: nil,
        createdAt: nil, counts: [:], media: [], quote: quote, repostedBy: nil, article: nil,
        available: available, filtered: filtered))
  }

  private func row(_ entry: String, _ children: TimelineRowContent...) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: false,
      children: children.enumerated().map {
        TimelineChildRow(id: "\(entry)-\($0.offset)", content: $0.element)
      },
      occurrences: [])
  }

  @Test func movementStaysWithinRowsAndStartsFromTheEdgeInTheDirectionPressed() {
    let rows = [row("a", post("1")), row("b", post("2")), row("c", post("3"))]
    var focus = TimelineKeyboardFocus()
    focus.move(by: -1, in: rows)
    #expect(focus.entry?.entryID == "c")
    focus = TimelineKeyboardFocus()
    focus.move(by: 1, in: rows)
    #expect(focus.entry?.entryID == "a")
    focus.move(by: -1, in: rows)
    #expect(focus.entry?.entryID == "a")
    focus.move(by: 1, in: rows)
    focus.move(by: 1, in: rows)
    focus.move(by: 1, in: rows)
    #expect(focus.entry?.entryID == "c")
    focus.move(by: 1, in: [])
    #expect(focus.entry?.entryID == "c")
  }

  @Test func refreshesKeepTheFocusedEntryAndRemovalFallsBackToItsFormerPosition() {
    var focus = TimelineKeyboardFocus()
    let rows = [row("a", post("1")), row("b", post("2")), row("c", post("3"))]
    focus.move(by: 1, in: rows)
    focus.move(by: 1, in: rows)
    #expect(focus.entry?.entryID == "b")
    #expect(focus.focusedPost(in: rows)?.id?.postID == "2")
    // New posts arriving above keep the same entry focused.
    focus.reconcile(with: [row("new", post("0"))] + rows)
    #expect(focus.entry?.entryID == "b")
    #expect(focus.focusedPost(in: [row("new", post("0"))] + rows)?.id?.postID == "2")
    // The focused entry disappears: the row now at its position takes over.
    focus.reconcile(with: [row("new", post("0")), row("a", post("1")), row("c", post("3"))])
    #expect(focus.entry?.entryID == "c")
    #expect(
      focus.focusedPost(in: [row("new", post("0")), row("a", post("1")), row("c", post("3"))])?.id?
        .postID == "3")
    focus.reconcile(with: [row("new", post("0"))])
    #expect(focus.entry?.entryID == "new")
    focus.reconcile(with: [])
    #expect(focus.entry == nil)
    #expect(focus.focusedPost(in: []) == nil)
  }

  @Test func openingUsesTheFirstAvailableTargetAndNothingForUnavailableRows() {
    let rows = [
      row("hidden", post("1", available: false), .label("Pinned")),
      row("mixed", .gap(.append), post("2")),
      row("note", .notification(AttributedString("Liked"), target: PostIdentity(postID: "3"))),
      row("list", .list(ListSummary(id: "42", name: "Reading"))),
    ]
    var focus = TimelineKeyboardFocus()
    #expect(focus.route(in: rows) == nil)
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) == nil)
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) == .post(PostIdentity(postID: "2")))
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) == .post(PostIdentity(postID: "3")))
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) == .list("42"))
  }

  @Test func likesUseFirstAvailableDirectPostAndIgnoreNavigationTargets() {
    let rows = [
      row(
        "module", .notification(AttributedString("Liked"), target: PostIdentity(postID: "note")),
        .gap(.append), post(nil), post(""), post("unavailable", available: false), post("first"),
        post("second")),
      row("note", .notification(AttributedString("Liked"), target: PostIdentity(postID: "note"))),
      row("list", .list(ListSummary(id: "42", name: "Reading"))),
      row("empty", post(nil), post("unavailable", available: false)),
    ]
    var focus = TimelineKeyboardFocus()
    #expect(focus.focusedPost(in: rows) == nil)
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) == .post(PostIdentity(postID: "note")))
    #expect(focus.focusedPost(in: rows)?.id?.postID == "first")
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) != nil && focus.focusedPost(in: rows) == nil)
    focus.move(by: 1, in: rows)
    #expect(focus.route(in: rows) != nil && focus.focusedPost(in: rows) == nil)
    focus.move(by: 1, in: rows)
    #expect(focus.focusedPost(in: rows) == nil)
  }

  @Test func focusedQuoteLikesItsMainPostAndNeverItsEmbeddedQuote() {
    let quote = QuoteRowModel(
      id: PostIdentity(postID: "quoted"), author: nil, text: nil, available: true)
    let rows = [
      row("quote", post("main", quote: quote)), row("unavailable", post(nil, quote: quote)),
    ]
    var focus = TimelineKeyboardFocus()
    focus.move(by: 1, in: rows)
    #expect(focus.focusedPost(in: rows)?.id?.postID == "main")
    focus.move(by: 1, in: rows)
    #expect(focus.focusedPost(in: rows) == nil)
  }

  @Test func likeEligibilityRejectsDisabledStaleOwnerAndUnrevealedFilteredPosts() throws {
    let notice = FilterNotice(rule: "local-warning", source: "local", summary: "Filtered text")
    let rows = [row("filtered", post("main", filtered: notice))]
    var focus = TimelineKeyboardFocus()
    focus.move(by: 1, in: rows)
    let target = try #require(focus.focusedPost(in: rows))
    #expect(TimelineKeyboardLike.target(target, owner: owner, enabled: true, revealed: []) == nil)
    #expect(
      TimelineKeyboardLike.target(target, owner: owner, enabled: true, revealed: ["main"]) == target
    )
    // The page gate includes activity, coordinator availability, owner/query binding, settled
    // filters and sheet coverage. Even a revealed post cannot act while that gate is disabled.
    #expect(
      TimelineKeyboardLike.target(target, owner: owner, enabled: false, revealed: ["main"]) == nil)
    #expect(
      TimelineKeyboardLike.target(
        target,
        owner: AccountRef(id: owner.id, sessionGeneration: 2), enabled: true, revealed: ["main"])
        == nil)
    #expect(
      TimelineKeyboardLike.target(
        target,
        owner: AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1), enabled: true,
        revealed: ["main"]) == nil)
    #expect(
      TimelineKeyboardLike.target(nil, owner: owner, enabled: true, revealed: ["main"]) == nil)
  }

}

struct PinnedTimelineItemTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)

  @Test func pinnedNamesAndSymbolsPreserveOrderAcrossKinds() {
    let query = QueryIdentity(account: owner.id, timeline: .pinned)
    func row(_ id: String, _ content: TimelineRowContent) -> TimelineEntryRow {
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: id), pinned: false,
        children: [TimelineChildRow(id: id, content: content)], occurrences: [])
    }
    let items = PinnedTimelineItem.items(from: [
      row("community-9", .community(CommunitySummary(id: "9", name: "Makers"))),
      row("label", .label("Pinned")),
      row("list-1", .list(ListSummary(id: "1", name: "Reading"))),
      row(
        "topic-1",
        .topic(TopicTimelineSummary(id: "topic", name: "Stocks and economy", tabLabel: "Stocks"))),
    ])
    #expect(items.map(\.id) == ["community-9", "list-1", "topic-1"])
    #expect(items.map(\.route) == [.community("9"), .list("1"), .topic("topic")])
    #expect(items.map(\.symbol) == ["person.3", "list.bullet", "number"])
    #expect(items.last?.title == "Stocks and economy")
    #expect(items.first?.title == "Makers")
  }
}

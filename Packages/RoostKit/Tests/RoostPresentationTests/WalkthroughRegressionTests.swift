import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// Behaviour a reader met while walking through the app: what a page keeps, joins or says.
struct WalkthroughRegressionTests {
  private let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-me"), sessionGeneration: 1)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }

  private func row(_ entry: String, posts: [String], pinned: Bool = false) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: entry), pinned: pinned,
      children: posts.map { id in
        TimelineChildRow(
          id: entry + "-" + id,
          content: .post(
            PostRowModel(
              id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil,
              text: AttributedString(id), createdAt: nil, counts: [:], media: [], quote: nil,
              repostedBy: nil, article: nil, available: true)))
      }, occurrences: [])
  }

  @Test func aPostBesideTheConversationThatHoldsItIsShownOnce() {
    let options = ReadingProjectionOptions(deduplicate: false)
    // After an own reply: the conversation arrives above the post's plain row, or below it.
    for rows in [
      [row("talk", posts: ["a", "reply"]), row("plain", posts: ["a"]), row("b", posts: ["b"])],
      [row("plain", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"])],
    ] {
      let projection = ReadingProjection(rows, options: options)
      #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
      // A saved position on the plain row leads to the conversation.
      #expect(projection.aliases == ["plain": "talk"])
    }
    // Apart from each other, or pinned to a profile, both stay.
    let apart = [
      row("plain", posts: ["a"]), row("b", posts: ["b"]), row("talk", posts: ["a", "reply"]),
    ]
    #expect(ReadingProjection(apart, options: options).rows.count == 3)
    let pinned = [row("plain", posts: ["a"], pinned: true), row("talk", posts: ["a", "reply"])]
    #expect(ReadingProjection(pinned, options: options).rows.count == 2)
  }

  @Test func aSavedPlaceSurvivesTwoMerges() {
    let rows = [
      row("first", posts: ["a"]), row("talk", posts: ["a", "reply"]), row("b", posts: ["b"]),
      row("again", posts: ["a"]),
    ]
    let projection = ReadingProjection(rows, options: ReadingProjectionOptions(deduplicate: true))
    #expect(projection.rows.map(\.id.entryID) == ["talk", "b"])
    #expect(projection.aliases == ["first": "talk", "again": "talk"])
  }

  @Test func aTrendsQuotedNameGoesToTheExactPhrase() throws {
    let trend = SearchRefinement(typed: "\"Kyle Williams\"")
    #expect(trend.term.isEmpty && trend.exactPhrase == "Kyle Williams")
    #expect(try trend.query() == "\"Kyle Williams\"")
    let mixed = SearchRefinement(typed: "injury \"Kyle Williams\" today")
    #expect(mixed.term == "injury today" && mixed.exactPhrase == "Kyle Williams")
    // Anything but one whole phrase stays as typed.
    for text in ["plain words", "a\"b c\"d", "one \" quote", "\"a\" \"b\"", "\"\""] {
      let kept = SearchRefinement(typed: text)
      #expect(kept.term == text && kept.exactPhrase.isEmpty)
    }
  }

  @Test func aRefusedSearchNamesItsField() {
    var draft = SearchRefinement(term: "fine")
    draft.excludedWords = "bad\"quote"
    #expect(draft.field(of: .invalidLiteral) == .excludedWords)
    draft.excludedWords = ""
    draft.recipient = "not a name!"
    #expect(draft.field(of: .invalidAuthor) == .recipient)
    draft.recipient = ""
    draft.minimumLikes = "many"
    #expect(draft.field(of: .invalidNumber) == .minimumLikes)
    #expect(draft.field(of: .empty) == nil)
  }

  @Test func aClosedDrawerLeavesALandscapeScreen() {
    func shift(_ offset: CGFloat, inset: CGFloat) -> CGFloat {
      ReadingDrawerLayout.drawerShift(offset: offset, width: 320, leadingInset: inset)
    }
    #expect(shift(0, inset: 62) == -382)
    #expect(shift(320, inset: 62) == 0)
    #expect(shift(100, inset: 0) == -220)
  }

  @Test func aReplacementRowClearsThePinnedControls() {
    let id = TimelineListItemID.publishedReplyNotice(PostIdentity(postID: "r"))
    let plain = TimelineVisualAnchor(itemID: id, intraRowOffset: 0)
    typealias Policy = TimelineStickySectionPolicy
    #expect(Policy.placement(of: plain, stickyHeight: 60, isFirstRow: true) == .top)
    #expect(
      Policy.placement(of: plain, stickyHeight: 60, isFirstRow: false)
        == .anchor(TimelineVisualAnchor(itemID: id, intraRowOffset: -60)))
    #expect(Policy.placement(of: plain, stickyHeight: 0, isFirstRow: true) == .anchor(plain))
  }

  @Test func aHistoryPreviewHasNoBlankLines() {
    #expect(HistorySummaryText.preview("One\n\n \nTwo\n\n") == "One\nTwo")
    #expect(HistorySummaryText.preview("Only") == "Only")
  }
}

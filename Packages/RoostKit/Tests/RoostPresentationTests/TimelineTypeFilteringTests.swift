import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct TimelineTypeFilteringTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
  private var query: QueryIdentity {
    QueryIdentity(account: owner.id, timeline: .list, owner: "list")
  }
  private func child(_ id: String, type: TimelinePostType? = nil, available: Bool = true)
    -> TimelineChildRow
  {
    var post = PostRowModel(
      id: PostIdentity(postID: id == "repost" ? "plain" : id), owner: owner, revision: 1,
      author: nil, text: AttributedString(id), createdAt: nil, counts: [:],
      media: type == .media
        ? [
          Media(
            id: .remote("photo"), kind: .image, previewURL: nil, alt: nil,
            width: nil, height: nil, durationMilliseconds: nil, variants: [])
        ] : [],
      quote: type == .quotes
        ? QuoteRowModel(
          id: PostIdentity(postID: "quoted"), author: nil, text: nil, available: false)
        : nil,
      repostedBy: nil, article: nil, available: available)
    post.isRepost = type == .reposts
    if type == .replies { post.replyTo = PostIdentity(postID: "parent") }
    return TimelineChildRow(id: id, content: .post(post))
  }
  private func row(_ child: TimelineChildRow) -> TimelineEntryRow {
    TimelineEntryRow(
      id: EntryIdentity(query: query, entryID: child.id), pinned: false,
      children: [child], occurrences: [])
  }
  @Test(arguments: TimelinePostType.allCases)
  func eachTypeHidesOnlyMatchingAvailablePostsAndCanRestoreThem(_ type: TimelinePostType) {
    let input =
      [row(child("plain"))] + TimelinePostType.allCases.map { row(child($0.rawValue, type: $0)) }
      + [row(child("unknown", type: type, available: false))]
    let projected = ReadingProjection(input, options: .init(hiddenPostTypes: [type]))
    #expect(projected.rows.map(\.id) == input.filter { $0.id.entryID != type.rawValue }.map(\.id))
    #expect(ReadingProjection(input, options: .init()).rows == input)
  }
  @Test func hidingARepostBeforeDedupKeepsItsOriginalAndConversationGap() {
    let moduleID = EntryIdentity(query: query, entryID: "conversation")
    let reply = child("reply", type: .replies)
    let context = child("context")
    let module = TimelineEntryRow(
      id: moduleID, pinned: false, children: [reply, context],
      occurrences: [
        OccurrenceIdentity(
          entry: moduleID, post: PostIdentity(postID: "reply"), sortIndex: "2", childID: "reply"),
        OccurrenceIdentity(
          entry: moduleID, post: PostIdentity(postID: "context"), sortIndex: "1", childID: "context"
        ),
      ], preservesContext: true, windowGaps: ["reply"])
    let input = [row(child("repost", type: .reposts)), row(child("plain")), module]
    let projected = ReadingProjection(
      input,
      options: .init(
        deduplicate: true, hiddenPostTypes: [.reposts, .replies]))
    #expect(projected.rows.map(\.id.entryID) == ["plain", "conversation"])
    #expect(projected.rows[1].children == [context] && projected.rows[1].preservesContext)
    #expect(projected.rows[1].occurrences.map(\.post.postID) == ["context"])
    #expect(projected.rows[1].windowGaps == ["context"])
    #expect(input[2].children.count == 2 && input[2].windowGaps == ["reply"])
    #expect(projected.aliases.isEmpty)
  }
}

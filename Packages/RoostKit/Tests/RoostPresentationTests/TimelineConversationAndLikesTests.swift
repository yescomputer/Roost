import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct TimelineConversationAndLikesTests {
  private let owner = AccountRef(id: AccountID(userID: "u-1"), sessionGeneration: 1)

  private func makePost(
    _ id: String, replyTo: String? = nil, conversation: String? = nil
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "a-1"), name: "Author", username: "author", avatar: nil,
        bio: nil, followers: nil, following: nil, verified: true, available: true),
      text: AttributedString("Post \(id)"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true,
      replyTo: replyTo.map { PostIdentity(postID: $0) },
      conversation: conversation.map { PostIdentity(postID: $0) })
  }

  @Test func directReplyChainConnectsWithSolidLines() {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let entry = EntryIdentity(query: query, entryID: "conv-1")
    let row = TimelineEntryRow(
      id: entry, pinned: false,
      children: [
        TimelineChildRow(id: "c1", content: .post(makePost("p1", conversation: "p1"))),
        TimelineChildRow(
          id: "c2", content: .post(makePost("p2", replyTo: "p1", conversation: "p1"))),
      ],
      occurrences: [])

    let connections = TimelineConversationLayout.connections(for: row, timeline: .home)
    #expect(connections["c1"]?.connectsAbove == false)
    #expect(connections["c1"]?.connectsBelow == true)
    #expect(connections["c1"]?.hasGapBelow == false)
    #expect(connections["c2"]?.connectsAbove == true)
    #expect(connections["c2"]?.connectsBelow == false)
    #expect(connections["c2"]?.hasGapAbove == false)
  }

  @Test func omittedIntermediateReplyProducesDashedGapCueWithThreadTarget() {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let entry = EntryIdentity(query: query, entryID: "conv-gap")
    let row = TimelineEntryRow(
      id: entry, pinned: false,
      children: [
        TimelineChildRow(id: "c1", content: .post(makePost("p1", conversation: "p1"))),
        TimelineChildRow(
          id: "c3", content: .post(makePost("p3", replyTo: "p2", conversation: "p1"))),
      ],
      occurrences: [])

    let connections = TimelineConversationLayout.connections(for: row, timeline: .home)
    #expect(connections["c1"]?.hasGapBelow == true)
    #expect(connections["c3"]?.hasGapAbove == true)
    #expect(connections["c3"]?.threadTarget == PostIdentity(postID: "p1"))
  }

  @Test func intermediateGapChildMarksConversationGap() {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "p1")
    let entry = EntryIdentity(query: query, entryID: "conv-module")
    let row = TimelineEntryRow(
      id: entry, pinned: false,
      children: [
        TimelineChildRow(id: "c1", content: .post(makePost("p1", conversation: "p1"))),
        TimelineChildRow(id: "gap", content: .gap(.module("conv-module"))),
        TimelineChildRow(
          id: "c2", content: .post(makePost("p2", replyTo: "p1", conversation: "p1"))),
      ],
      occurrences: [])

    #expect(TimelineConversationLayout.isConversationGap(at: 1, in: row))
    #expect(!TimelineConversationLayout.isConversationGap(at: 0, in: row))
    let connections = TimelineConversationLayout.connections(for: row, timeline: .post)
    #expect(connections["c1"]?.hasGapBelow == true)
    #expect(connections["c2"]?.hasGapAbove == true)
  }

  @Test func likesEmptyStateClassifiesAuthorOnlyEmptyFailedAndUnavailable() {
    let likesQuery = QueryIdentity(
      account: owner.id, timeline: .postInteractions, owner: "p1", child: "likes")
    let repostsQuery = QueryIdentity(
      account: owner.id, timeline: .postInteractions, owner: "p1", child: "reposts")

    #expect(
      PostLikesEmptyState.classify(
        query: repostsQuery, refreshFailure: nil, pagePhase: .ready, entriesRemain: false) == nil)
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: .accountAccess, pagePhase: .failed, entriesRemain: false)
        == .authorOnly)
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: nil, pagePhase: .ready, entriesRemain: false,
        isAuthorKnown: false) == .authorOnly)
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: .unavailable, pagePhase: .failed, entriesRemain: false)
        == .unavailable)
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: nil, pagePhase: .ready, entriesRemain: true)
        == .unavailable)
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: .transport, pagePhase: .failed, entriesRemain: false)
        == .failed(.transport))
    #expect(
      PostLikesEmptyState.classify(
        query: likesQuery, refreshFailure: nil, pagePhase: .ready, entriesRemain: false) == .empty)
  }
}

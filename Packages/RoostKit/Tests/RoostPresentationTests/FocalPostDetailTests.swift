import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// Every count sits beside its action, on the focused post as in a timeline row; a post page keeps
/// a reply bar for the post it is about.
struct FocalPostDetailTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)

  @Test func theDefaultBarCountsEveryActionBesideItsSymbol() {
    let post = Self.post(counts: [
      .replies: 4, .reposts: 3, .quotes: 2, .likes: 9, .bookmarks: 5, .views: 12_000,
    ])
    func actions(canInteract: Bool) -> [PostActionBar.ResolvedAction] {
      PostActionBar.resolveActions(
        for: post, arrangement: .defaultValue, canCompose: true, canInteract: canInteract,
        countForAction: { post.counts[$0.count] })
    }
    let id = PostIdentity(postID: "SYNTHETIC-post")
    #expect(
      actions(canInteract: true) == [
        .replyInteractive(id: id, count: 4), .interactive(.repost, count: 3),
        .interactive(.like, count: 9), .interactive(.bookmark, count: 5), .views(12_000),
      ])
    // Without an interaction queue the counts stay, bookmark's included.
    #expect(actions(canInteract: false).contains(.countOnly(.bookmark, count: 5)))
  }

  @Test func theFocusedBarSharesOutTheWidth() throws {
    let pitch = PostActionBarGeometry.spreadPitch(count: 5, width: 400)
    let xs = try #require(
      PostActionBarGeometry.positions(
        [44, 60, 56, 66, 55], trailing: [false, false, false, false, true], width: 400,
        pitch: pitch))
    #expect(xs == [0, 80, 160, 240, 345])
  }

  private static func post(
    author: String? = "Reuters", available: Bool = true, deleted: Bool = false,
    history: Bool = false, counts: [PostCount: Int] = [:]
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author"), name: "Reuters", username: author,
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("A post"), createdAt: .now, counts: counts, media: [], quote: nil,
      repostedBy: nil, article: nil, available: available, readOnlyHistory: history,
      deletedByYou: deleted)
  }

  @Test func theReplyBarAnswersTheFocusedPostWhenItCanBeAnswered() throws {
    let target = try #require(PostReplyTarget.resolve(Self.post(), canCompose: true))
    #expect(target.handle == "Reuters")
    #expect(target.post == PostIdentity(postID: "SYNTHETIC-post"))
    #expect(target.context.author == "Reuters")
    // As the reply button: without an editor there is nothing to open.
    #expect(PostReplyTarget.resolve(Self.post(), canCompose: false) == nil)
  }

  @Test func theReplyBarStaysAwayFromAPostThatCannotBeAnswered() {
    #expect(PostReplyTarget.resolve(nil, canCompose: true) == nil)
    #expect(PostReplyTarget.resolve(Self.post(available: false), canCompose: true) == nil)
    #expect(PostReplyTarget.resolve(Self.post(deleted: true), canCompose: true) == nil)
    #expect(PostReplyTarget.resolve(Self.post(history: true), canCompose: true) == nil)
    // Still loading without its author: no handle to name yet.
    #expect(PostReplyTarget.resolve(Self.post(author: nil), canCompose: true) == nil)
  }

  @Test func aNoticeFloatsOverAPagesBottomBarInsteadOfPushingIt() {
    // No bar: the notice takes its own room at the page's bottom edge.
    let plain = NoticeLiftLayout.placement(cardHeight: 64, lift: 0)
    #expect(plain.room == 64 && plain.raise == 0)
    // A reply bar 60 pt tall: the notice takes no room under it and sits just above it.
    let lifted = NoticeLiftLayout.placement(cardHeight: 64, lift: 60)
    #expect(lifted.room == 0 && lifted.raise == 60)
  }

  @MainActor @Test func onlyThePageShownHoldsTheBottomBarRoom() {
    let clearance = BottomBarClearance()
    let detail = UUID()
    let pushed = UUID()
    clearance.claim(detail, height: 60)
    #expect(clearance.height == 60)
    // A post pushed over it claims first; the page underneath leaving keeps that claim.
    clearance.claim(pushed, height: 58)
    clearance.release(detail)
    #expect(clearance.height == 58)
    clearance.release(pushed)
    #expect(clearance.height == 0)
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

/// The focused post says each count once, on its own line, over a bar of symbols; a post page
/// keeps a reply bar for the post it is about.
struct FocalPostDetailTests {
  private static let owner = AccountRef(
    id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
  private static let all: Set<PostInteractionDirectory> = [.reposts, .quotes, .likes]

  @Test func aPostNobodyTouchedHasNoStatsLine() {
    let none = FocalPostStat.resolve(
      counts: [.reposts: 0, .quotes: 0, .likes: 0, .bookmarks: 0], isOwnPost: true,
      directories: Self.all)
    #expect(none.isEmpty)
    #expect(FocalPostStat.resolve(counts: [:], isOwnPost: false, directories: Self.all).isEmpty)
  }

  @Test func zeroCountsAreLeftOutAndTheOrderNeverChanges() {
    let stats = FocalPostStat.resolve(
      counts: [.bookmarks: 2, .likes: 9, .quotes: 0, .reposts: 3], isOwnPost: false,
      directories: Self.all)
    #expect(stats.map(\.kind) == [.reposts, .likes, .bookmarks])
    #expect(stats.map(\.value) == [3, 9, 2])
    // The identifier the repost count always had.
    #expect(stats.first?.id == "post-repost-count")
  }

  @Test func onlyTheAuthorCanOpenWhoLikedAndNobodyWhoBookmarked() {
    let counts: [FocalPostStat.Kind: Int] = [.reposts: 1, .quotes: 1, .likes: 1, .bookmarks: 1]
    let someoneElses = FocalPostStat.resolve(
      counts: counts, isOwnPost: false, directories: Self.all)
    #expect(someoneElses.map(\.opensList) == [true, true, false, false])
    let own = FocalPostStat.resolve(counts: counts, isOwnPost: true, directories: Self.all)
    #expect(own.map(\.opensList) == [true, true, true, false])
    // Lists X does not offer stay plain text; the counts still show.
    let closed = FocalPostStat.resolve(counts: counts, isOwnPost: true, directories: [])
    #expect(closed.count == 4 && closed.allSatisfy { !$0.opensList })
  }

  @Test func theFocusedBarKeepsWhatATapActsOn() {
    let id = PostIdentity(postID: "SYNTHETIC-post")
    let actions: [PostActionBar.ResolvedAction] = [
      .replyInteractive(id: id, count: 4), .interactive(.repost, count: 3),
      .countOnly(.like, count: 9), .interactive(.bookmark, count: nil), .views(12_000),
      .share(URL(string: "https://example.invalid/p")!),
    ]
    #expect(
      PostActionBar.focalActions(actions).map(\.id) == [.reply, .repost, .bookmark, .share])
    #expect(PostActionBar.focalActions([.replyCount(2), .views(5)]).isEmpty)
  }

  @Test func focusedActionsSpreadFromEdgeToEdge() {
    let centers = PostActionBarGeometry.focalCenters(count: 5, width: 400, glyphWidth: 20)
    #expect(centers.first == 10 && centers.last == 390)
    let steps = zip(centers.dropFirst(), centers).map { $0 - $1 }
    #expect(steps.allSatisfy { abs($0 - 95) < 0.001 })
    #expect(PostActionBarGeometry.focalCenters(count: 1, width: 400, glyphWidth: 20) == [10])
    #expect(PostActionBarGeometry.focalCenters(count: 0, width: 400, glyphWidth: 20).isEmpty)
  }

  private static func post(
    author: String? = "Reuters", available: Bool = true, deleted: Bool = false,
    history: Bool = false
  ) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-post"), owner: owner, revision: 1,
      author: UserRowModel(
        id: UserIdentity(userID: "SYNTHETIC-author"), name: "Reuters", username: author,
        avatar: nil, bio: nil, followers: nil, following: nil, available: true),
      text: AttributedString("A post"), createdAt: .now, counts: [:], media: [], quote: nil,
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

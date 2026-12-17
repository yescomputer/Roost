import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

struct CompactReadingTests {
  @Test func profileWebsiteShowsHostAndPathWithoutSchemeOrWWW() throws {
    let site = try #require(URL(string: "https://www.Example.com/roost/"))
    #expect(ProfileWebsite.displayText(site) == "Example.com/roost")
    let root = try #require(URL(string: "http://example.com/"))
    #expect(ProfileWebsite.displayText(root) == "example.com")
  }

  @Test func replyingToShowsOnlyWhenTheRepliedPostIsNotInView() {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    func reply(to parent: String?) -> PostRowModel {
      PostRowModel(
        id: PostIdentity(postID: "SYNTHETIC-reply"), owner: owner, revision: 1, author: nil,
        text: AttributedString("reply"), createdAt: nil, counts: [:], media: [], quote: nil,
        repostedBy: nil, article: nil, available: true,
        replyTo: parent.map { PostIdentity(postID: $0) }, replyHandle: "parent")
    }
    let joined = TimelineConversationConnection(
      connectsAbove: true, connectsBelow: false, hasGapAbove: false, hasGapBelow: false,
      threadTarget: nil, repliesAbove: true)

    #expect(
      TimelineConversationLayout.showsReplyingTo(
        reply(to: "SYNTHETIC-parent"), connection: .none, focalPostID: nil))
    #expect(
      !TimelineConversationLayout.showsReplyingTo(
        reply(to: "SYNTHETIC-parent"), connection: joined, focalPostID: nil))
    #expect(
      !TimelineConversationLayout.showsReplyingTo(
        reply(to: "SYNTHETIC-focal"), connection: .none, focalPostID: "SYNTHETIC-focal"))
    #expect(
      TimelineConversationLayout.showsReplyingTo(
        reply(to: "SYNTHETIC-parent"), connection: .none, focalPostID: "SYNTHETIC-focal"))
    #expect(
      !TimelineConversationLayout.showsReplyingTo(
        reply(to: nil), connection: .none, focalPostID: nil))
  }
}

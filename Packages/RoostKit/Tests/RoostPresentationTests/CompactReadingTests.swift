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

  @Test func chatShowsTheTimeOnceAtTheEndOfEachRun() {
    let me = UserIdentity(userID: "SYNTHETIC-me")
    let them = UserIdentity(userID: "SYNTHETIC-them")
    let start = Date(timeIntervalSince1970: 1_000_000)
    func message(_ id: String, _ sender: UserIdentity, after seconds: TimeInterval) -> ChatMessage {
      ChatMessage(
        id: id, conversationID: "c", sender: sender, text: id,
        createdAt: start.addingTimeInterval(seconds))
    }
    let messages = [
      message("4", me, after: 1_000), message("1", them, after: 0), message("2", them, after: 30),
      message("3", me, after: 60),
    ]
    #expect(ChatMessageRuns.timedIDs(messages) == ["2", "3", "4"])
  }

  @Test func communityNoteSourcesLinkTheWordsThatCiteThem() throws {
    let cited = try #require(URL(string: "https://example.invalid/cited"))
    let elsewhere = try #require(URL(string: "https://example.invalid/elsewhere"))
    let context = CommunityNoteContext(
      id: "SYNTHETIC-note", title: "Readers added context",
      text: "See example.invalid/report for details.", explanation: nil,
      sources: [
        ReadingSource(url: cited, label: "example.invalid/report"),
        ReadingSource(url: elsewhere, label: "example.invalid"),
      ],
      url: try #require(URL(string: "https://x.com/i/birdwatch/n/SYNTHETIC-note")),
      fetchedAt: Date(timeIntervalSince1970: 0))
    let linked = CommunityNoteReadingView.linkedText(context)
    let links = linked.text.runs.compactMap { run in
      run.link.map { (String(linked.text[run.range].characters), $0) }
    }
    #expect(links.count == 1)
    #expect(links.first?.0 == "example.invalid/report" && links.first?.1 == cited)
    #expect(linked.unmatched.map(\.url) == [elsewhere])
  }
}

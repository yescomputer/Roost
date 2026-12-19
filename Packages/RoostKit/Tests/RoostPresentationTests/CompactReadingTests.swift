import Foundation
import RoostDomain
import RoostIdentity
import RoostText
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

  @Test func nestedReplyHidesOnlyAutomaticRecipientsAndKeepsTheFirstBodyLink() throws {
    let prefix = "@parent @root "
    let body = "@parent 说得对 🎉"
    let raw = prefix + body
    func document(_ prefix: String?) -> TextDocument {
      TextDocument(rawText: raw, textRevision: "r", indexUnit: .unicodeScalar, replyPrefix: prefix)
    }
    let encoded = try JSONEncoder().encode(document(prefix))
    let original = try JSONDecoder().decode(TextDocument.self, from: encoded)
    #expect(!original.hasSameContent(as: document(nil)))
    var post = PostRowModel(
      id: PostIdentity(postID: "SYNTHETIC-reply"),
      owner: AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1),
      revision: 1, author: nil, text: TextRenderer.render(original).attributedString(),
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true, textDocument: original, replyTo: PostIdentity(postID: "SYNTHETIC-parent"),
      replyHandle: "parent")
    let shown = try #require(post.readingBody?.text)
    #expect(String(shown.characters) == body)
    #expect(shown.runs.first?.link != nil)
    post.replyHandle = nil
    #expect(post.readingBody?.text == shown)
    post.replyHandle = "parent"
    post.textDocument = document("")
    #expect(post.readingBody?.text == post.text)
    post.textDocument = document(nil)
    let fallback = try #require(post.readingBody?.text)
    #expect(String(fallback.characters) == "@root " + body)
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

  @Test func carouselPositionBadgeIsShortAndVoiceOverReadsTheSentence() {
    let badge = MediaPositionBadge(index: 0, count: 2)
    #expect(badge.text == "1/2")
    #expect(badge.accessibilityLabel == "1 of 2")
  }

  @Test func trailingLinksToTheCardArticleOrQuoteAreLeftOutOfTheText() throws {
    func link(_ text: String, _ raw: String, expanded: String) -> TextEntity {
      let range = (text as NSString).range(of: raw, options: .backwards)
      return TextEntity(
        range: TextOffsets(range.location, range.location + range.length), kind: .url,
        textRevision: "r", rawURL: raw, expandedURL: expanded, display: "shown")
    }
    func rendered(_ raw: String, expanded: String, post: PostRecord) -> String {
      let text = "Body \(raw)"
      let document = TextDocument(
        rawText: text, textRevision: "r", indexUnit: .utf16,
        entities: [link(text, raw, expanded: expanded)])
      return TextRenderer.render(
        PostAttachmentLinks.document(document, post: post), recognizeEntities: false
      ).text
    }
    var article = PostRecord(id: PostIdentity(postID: "SYNTHETIC-1"))
    article.articlePreview = ArticlePreview(id: "200", title: "Title", preview: nil)
    #expect(
      rendered("https://t.co/a", expanded: "http://x.com/i/article/200", post: article)
        == "Body ")
    // Another Article's link stays.
    #expect(
      rendered("https://t.co/a", expanded: "https://x.com/i/article/201", post: article)
        == "Body shown")

    var card = PostRecord(id: PostIdentity(postID: "SYNTHETIC-2"))
    card.card = PostCard(
      kind: .summaryLargeImage, url: try #require(URL(string: "https://t.co/card")))
    #expect(rendered("https://t.co/card", expanded: "https://example.com", post: card) == "Body ")
    #expect(
      rendered("https://t.co/else", expanded: "https://example.com", post: card) == "Body shown")

    var quote = PostRecord(id: PostIdentity(postID: "SYNTHETIC-3"))
    quote.quote = .present(PostIdentity(postID: "300"))
    #expect(
      rendered("https://t.co/q", expanded: "https://twitter.com/alice/status/300", post: quote)
        == "Body ")
    // Without an attachment nothing is hidden.
    let plain = PostRecord(id: PostIdentity(postID: "SYNTHETIC-4"))
    #expect(
      rendered("https://t.co/q", expanded: "https://x.com/alice/status/300", post: plain)
        == "Body shown")
  }

  @Test func articleLinksAreRecognizedOnlyOnX() throws {
    func id(_ string: String) throws -> String? {
      PostAttachmentLinks.articleID(try #require(URL(string: string)))
    }
    #expect(try id("https://x.com/i/article/42") == "42")
    #expect(try id("https://www.twitter.com/alice/article/42") == "42")
    #expect(try id("https://example.com/i/article/42") == nil)
    #expect(try id("https://x.com/alice/status/42") == nil)
  }
}

import CoreGraphics
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

struct ArticleOutlineTests {
  private func block(
    _ id: String, _ text: String, kind: ArticleBlock.Kind = .heading, level: Int? = nil
  )
    -> ArticleBlock
  {
    ArticleBlock(
      id: id, kind: kind,
      text: TextDocument(rawText: text, textRevision: "fixture", indexUnit: .unicodeScalar),
      media: [], sources: [], headingLevel: level)
  }

  @Test func repeatedHeadingTextRetainsDistinctOrderedDestinationsAndArticleOwnership() {
    let blocks = [
      block("a", " 开始 \n", level: 1), block("p", "Paragraph", kind: .paragraph),
      block("b", "开始", level: 3), block("c", "   "), block("b", "Duplicate block ID"),
    ]
    let first = ArticlePreview(
      id: "one", title: nil, preview: nil, body: ArticleBody(blocks: blocks, cover: nil))
    let second = ArticlePreview(
      id: "two", title: nil, preview: nil, body: ArticleBody(blocks: blocks, cover: nil))
    let outline = ArticleOutline(first)
    #expect(outline.headings.map(\.title) == ["开始", "开始"])
    #expect(outline.headings.map(\.level) == [1, 3])
    #expect(
      outline.headings.map(\.id) == [
        .block(article: "one", block: "a"), .block(article: "one", block: "b"),
      ])
    #expect(outline.headings.first?.id != ArticleOutline(second).headings.first?.id)
  }

  @Test func summaryAndParagraphOnlyArticlesDoNotInventSections() {
    #expect(
      ArticleOutline(ArticlePreview(id: "summary", title: "Title", preview: "Preview")).headings
        .isEmpty)
    let full = ArticlePreview(
      id: "full", title: nil, preview: nil,
      body: ArticleBody(blocks: [block("a", "Body", kind: .paragraph)], cover: nil))
    #expect(ArticleOutline(full).headings.isEmpty)
  }

  @Test func repeatedArticleOccurrencesAndReplacedSessionsDoNotShareScrollAnchors() {
    let account = AccountID(userID: "viewer")
    let owner = AccountRef(id: account, sessionGeneration: 1)
    let query = QueryIdentity(account: account, timeline: .post, owner: "post")
    let entry = EntryIdentity(query: query, entryID: "entry")
    let post = PostIdentity(postID: "post")
    func anchor(child: String, generation: UInt64 = 1) -> ArticleScrollAnchor {
      ArticleScrollAnchor(
        scope: ArticleScrollScope(
          owner: AccountRef(id: owner.id, sessionGeneration: generation), post: post,
          entry: entry, child: child), target: .beginning(article: "same-article"))
    }
    #expect(anchor(child: "first") != anchor(child: "second"))
    #expect(anchor(child: "first") != anchor(child: "first", generation: 2))
    #expect(anchor(child: "first") == anchor(child: "first"))
  }

  @Test func articleParagraphAnchorRestoresParagraphAcrossTypographyAndSizeChanges() throws {
    let owner = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "post-1")
    let focalRow = TimelineRowRenderingIdentity.focal(query, owner)

    let items: [TimelineListItemID] =
      [.row(focalRow)]
      + (0..<15).map {
        .articleBlock(row: focalRow, articleID: "art-1", blockID: String($0))
      }
      + [.articleTail(row: focalRow, articleID: "art-1")]

    // Portrait layout: header 200 pt, 15 blocks of 120 pt each, tail 200 pt.
    var portraitFrames: [CGRect] = [CGRect(x: 0, y: 0, width: 390, height: 200)]
    for idx in 0..<15 {
      portraitFrames.append(CGRect(x: 0, y: CGFloat(200 + idx * 120), width: 390, height: 120))
    }
    portraitFrames.append(CGRect(x: 0, y: 2000, width: 390, height: 200))

    // Reader scrolled to visibleTop = 1070 -> block 7 starts at 1040 (height 120) -> 30 pt (25%).
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: portraitFrames, visibleTop: 1070))
    let paragraph = try #require(
      TimelineViewportAnchorMapper.articleParagraphAnchor(from: visual, owner: owner))
    #expect(paragraph.blockID == "7")
    #expect(paragraph.offsetInBlock == 30)
    #expect(abs(paragraph.fractionInBlock - 0.25) < 0.001)

    // Larger typography grows each block to 200 pt; fractional restore keeps 25% (= 50 pt) into block 7.
    let targetItem = paragraph.listItemID(for: focalRow)
    #expect(targetItem == .articleBlock(row: focalRow, articleID: "art-1", blockID: "7"))
    let grownIntra = paragraph.resolvedIntraItemOffset(itemHeight: 200, useFraction: true)
    #expect(abs(grownIntra - 50) < 0.01)

    // Landscape resize shrinks each block to 80 pt; fractional restore keeps 25% (= 20 pt) instead
    // of overflowing past the paragraph.
    let shrunkIntra = paragraph.resolvedIntraItemOffset(itemHeight: 80, useFraction: true)
    #expect(abs(shrunkIntra - 20) < 0.01)

    // Non-reflow structural insertion above keeps exact pixel offset clamped to item height.
    let exactIntra = paragraph.resolvedIntraItemOffset(itemHeight: 120, useFraction: false)
    #expect(abs(exactIntra - 30) < 0.01)
  }

  @MainActor
  @Test func articleReadingPositionIsolatesAccountsOccurrencesAndNeverFightsUserScroll() {
    let store = ArticleReadingPositionStore()
    let ownerA = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 1)
    let ownerASession2 = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 2)
    let ownerB = AccountRef(id: AccountID(userID: "reader-b"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: ownerA.id, timeline: .post, owner: "shared-post")
    let queryAOtherSort = QueryIdentity(
      account: ownerA.id, timeline: .post, owner: "shared-post", sort: "recent")
    let queryB = QueryIdentity(account: ownerB.id, timeline: .post, owner: "shared-post")

    let anchorA = ArticleParagraphAnchor(
      owner: ownerA, articleID: "art-same", blockID: "4", offsetInBlock: 24, fractionInBlock: 0.2)
    store.save(anchorA, for: ownerA, query: queryA)

    // Isolated by exact AccountRef (userID + sessionGeneration) and full QueryIdentity.
    #expect(store.anchor(for: ownerA, query: queryA) == anchorA)
    #expect(store.anchor(for: ownerASession2, query: queryA) == nil)
    #expect(store.anchor(for: ownerA, query: queryAOtherSort) == nil)
    #expect(store.anchor(for: ownerB, query: queryB) == nil)

    // Mismatched owner cannot overwrite another account's slot.
    store.save(anchorA, for: ownerB, query: queryB)
    #expect(store.anchor(for: ownerB, query: queryB) == nil)

    // Split paragraph item IDs stay distinct across accounts and session generations.
    let itemA = anchorA.listItemID(for: .focal(queryA, ownerA))
    let itemASession2 = anchorA.listItemID(for: .focal(queryA, ownerASession2))
    let itemB = anchorA.listItemID(for: .focal(queryB, ownerB))
    #expect(itemA != itemASession2)
    #expect(itemA != itemB)

    // Retention drops removed accounts while preserving active owners; clear removes one query.
    let anchorB = ArticleParagraphAnchor(
      owner: ownerB, articleID: "art-same", blockID: "9", offsetInBlock: 10, fractionInBlock: 0.1)
    store.save(anchorB, for: ownerB, query: queryB)
    store.retain([ownerA])
    #expect(store.anchor(for: ownerA, query: queryA) == anchorA)
    #expect(store.anchor(for: ownerB, query: queryB) == nil)
    store.clear(for: ownerA, query: queryA)
    #expect(store.anchor(for: ownerA, query: queryA) == nil)

    // List restore state machine permanently cancels an active paragraph restore on user drag.
    var stateMachine = TimelineRestoreStateMachine()
    let token = stateMachine.beginRestore(
      targetID: itemA, intraRowOffset: 24, intraRowFraction: 0.2, useFraction: true)
    #expect(token != nil)
    stateMachine.userDidBeginInteracting()
    #expect(stateMachine.evaluatePass(token: token!, error: 120) == .stop)
    stateMachine.userDidEndInteracting()
    #expect(!stateMachine.canApply(token: token!))
  }

  @MainActor
  @Test func articleBlockRenderCacheReusesUnchangedBlocksAndUpdatesOnTextChange() {
    var renderCounts: [String: Int] = [:]
    var cjkCounts: [String: Int] = [:]
    var outlineCount = 0
    let cache = ArticleBlockRenderCache(
      renderDocument: { document in
        renderCounts[document.rawText, default: 0] += 1
        return TextRenderer.render(document).attributedString()
      },
      detectCJK: { rawText in
        cjkCounts[rawText, default: 0] += 1
        return ReadingLineHeight.isCJKDominant(rawText.prefix(400))
      },
      buildOutline: { article in
        outlineCount += 1
        return ArticleOutline(article)
      })

    let heading = block("h1", "Intro", kind: .heading, level: 1)
    let paragraph = block("p1", "Hello @reader https://example.com", kind: .paragraph)
    let article = ArticlePreview(
      id: "art-cache", title: "Title", preview: nil,
      body: ArticleBody(blocks: [heading, paragraph], cover: nil))

    // First evaluation parses each block and builds the outline once.
    cache.prepare(for: article)
    let firstHeading = cache.renderedText(for: heading, articleID: article.id)
    let firstParagraph = cache.renderedText(for: paragraph, articleID: article.id)
    let firstOutline = cache.outline(for: article)
    #expect(renderCounts == ["Intro": 1, "Hello @reader https://example.com": 1])
    #expect(cjkCounts == ["Intro": 1, "Hello @reader https://example.com": 1])
    #expect(outlineCount == 1)
    #expect(!firstParagraph.cjk)
    #expect(firstOutline.headings.map(\.title) == ["Intro"])

    // Repeated evaluation of the same article reuses all cached blocks and outline.
    cache.prepare(for: article)
    #expect(cache.renderedText(for: heading, articleID: article.id) == firstHeading)
    #expect(cache.renderedText(for: paragraph, articleID: article.id) == firstParagraph)
    #expect(cache.outline(for: article) == firstOutline)
    #expect(renderCounts == ["Intro": 1, "Hello @reader https://example.com": 1])
    #expect(cjkCounts == ["Intro": 1, "Hello @reader https://example.com": 1])
    #expect(outlineCount == 1)

    // Changing one block re-parses only the changed block and updates its CJK flag and outline.
    let updatedParagraph = block("p1", "更新后的中文段落内容", kind: .paragraph)
    let updatedArticle = ArticlePreview(
      id: "art-cache", title: "Title", preview: nil,
      body: ArticleBody(blocks: [heading, updatedParagraph], cover: nil))
    cache.prepare(for: updatedArticle)
    #expect(cache.renderedText(for: heading, articleID: updatedArticle.id) == firstHeading)
    let secondParagraph = cache.renderedText(for: updatedParagraph, articleID: updatedArticle.id)
    #expect(secondParagraph.cjk)
    #expect(String(secondParagraph.attributed.characters) == "更新后的中文段落内容")
    #expect(cache.outline(for: updatedArticle).headings.map(\.title) == ["Intro"])
    #expect(
      renderCounts == [
        "Intro": 1, "Hello @reader https://example.com": 1, "更新后的中文段落内容": 1,
      ])
    #expect(
      cjkCounts == [
        "Intro": 1, "Hello @reader https://example.com": 1, "更新后的中文段落内容": 1,
      ])
    #expect(outlineCount == 2)
  }
}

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

  @MainActor
  @Test func articleReadingPositionTrackerRestoresParagraphAcrossTypographyAndSizeChanges() throws {
    let owner = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "post-1")
    let scope = ArticleScrollScope(
      owner: owner, post: PostIdentity(postID: "post-1"),
      entry: EntryIdentity(query: query, entryID: "entry-1"), child: "child-1")
    let tracker = ArticleReadingPositionTracker()
    tracker.configure(owner: owner)

    let portrait = ArticleLayoutSignature(
      detailSize: 20, lineHeight: .standard, dynamicType: .large, containerWidth: 390,
      containerHeight: 700)
    #expect(!tracker.observeLayout(portrait, scrollContentHeight: 3000))

    // Lay out 15 blocks of 120 pt each starting at y = 200.
    for index in 0..<15 {
      tracker.recordBlock(
        scope: scope, articleID: "art-1", blockID: String(index),
        frame: CGRect(x: 0, y: CGFloat(200 + index * 120), width: 358, height: 104),
        normalizedScrollOffset: 1060, visibleHeight: 700)
    }
    tracker.observeScroll(normalizedScrollOffset: 1060, visibleHeight: 700)
    // Block 7 starts at 200 + 7*120 = 1040 (height 104); offset 1060 is 20 pt into block 7.
    #expect(tracker.activeAnchor?.blockID == "7")

    // 1. Typography enlarges: every block grows to 180 pt (stride 200).
    let larger = ArticleLayoutSignature(
      detailSize: 26, lineHeight: .standard, dynamicType: .large, containerWidth: 390,
      containerHeight: 700)
    #expect(tracker.observeLayout(larger, scrollContentHeight: 3000))
    // Before reflow reports new frames, tracker waits instead of settling against stale geometry.
    let staleRange = try #require(ScrollOffsetRange(contentHeight: 3000, visibleHeight: 700))
    #expect(
      tracker.nextRestoreAction(
        normalizedScrollOffset: 1060, range: staleRange, measuredContentHeight: 3000) == .wait)

    // Report reflowed frames for the larger typography.
    for index in 0..<15 {
      tracker.recordBlock(
        scope: scope, articleID: "art-1", blockID: String(index),
        frame: CGRect(x: 0, y: CGFloat(240 + index * 200), width: 358, height: 180),
        normalizedScrollOffset: 1060, visibleHeight: 700)
    }
    let grownRange = try #require(ScrollOffsetRange(contentHeight: 4200, visibleHeight: 700))
    let action = tracker.nextRestoreAction(
      normalizedScrollOffset: 1060, range: grownRange, measuredContentHeight: 4200)
    guard case .scrollToY(let restoredY) = action else {
      Issue.record("Expected scrollToY restore for block 7, got \(action)")
      return
    }
    // Block 7 now sits at y = 240 + 7*200 = 1640, with ~20/104 * 180 ≈ 34.6 pt into block 7.
    #expect(abs(restoredY - (1640 + (20.0 / 104.0) * 180.0)) < 1.0)

    // Reaching the target settles the restore cleanly.
    tracker.observeScroll(normalizedScrollOffset: CGFloat(restoredY), visibleHeight: 700)
    #expect(
      tracker.nextRestoreAction(
        normalizedScrollOffset: CGFloat(restoredY), range: grownRange, measuredContentHeight: 4200)
        == .reached)
    #expect(tracker.pendingRestore == nil)
    #expect(tracker.activeAnchor?.blockID == "7")
  }

  @MainActor
  @Test func articleReadingPositionIsolatesAccountsOccurrencesAndNeverFightsUserScroll() throws {
    let store = ArticleReadingPositionStore()
    let ownerA = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 1)
    let ownerASession2 = AccountRef(id: AccountID(userID: "reader-a"), sessionGeneration: 2)
    let ownerB = AccountRef(id: AccountID(userID: "reader-b"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: ownerA.id, timeline: .post, owner: "shared-post")
    let queryB = QueryIdentity(account: ownerB.id, timeline: .post, owner: "shared-post")
    let scope1 = ArticleScrollScope(
      owner: ownerA, post: PostIdentity(postID: "shared-post"),
      entry: EntryIdentity(query: queryA, entryID: "occ-1"), child: "c1")
    let scope2 = ArticleScrollScope(
      owner: ownerA, post: PostIdentity(postID: "shared-post"),
      entry: EntryIdentity(query: queryA, entryID: "occ-2"), child: "c2")

    let tracker = ArticleReadingPositionTracker()
    tracker.configure(owner: ownerA)
    let layout = ArticleLayoutSignature(
      detailSize: 20, lineHeight: .standard, dynamicType: .large, containerWidth: 390,
      containerHeight: 700)
    tracker.observeLayout(layout, scrollContentHeight: 3000)
    tracker.recordBlock(
      scope: scope1, articleID: "art-same", blockID: "4",
      frame: CGRect(x: 0, y: 400, width: 358, height: 100),
      normalizedScrollOffset: 1520, visibleHeight: 700)
    tracker.recordBlock(
      scope: scope2, articleID: "art-same", blockID: "4",
      frame: CGRect(x: 0, y: 1500, width: 358, height: 100),
      normalizedScrollOffset: 1520, visibleHeight: 700)
    tracker.observeScroll(normalizedScrollOffset: 1520, visibleHeight: 700)
    #expect(tracker.activeAnchor?.scope == scope2)

    // Saving on disappear isolates by exact AccountRef (ID + sessionGeneration) and query.
    tracker.prepareForDisappear(store: store, owner: ownerA, query: queryA)
    #expect(store.anchor(for: ownerA, query: queryA)?.scope == scope2)
    #expect(store.anchor(for: ownerASession2, query: queryA) == nil)
    #expect(store.anchor(for: ownerB, query: queryB) == nil)

    // Returning arms restore, and user scroll immediately cancels it so user drag is never hijacked.
    #expect(
      tracker.prepareForAppear(
        store: store, owner: ownerA, query: queryA, currentLayout: layout,
        scrollContentHeight: 3000))
    #expect(tracker.pendingRestore?.scope == scope2)
    tracker.cancelRestore()
    #expect(tracker.pendingRestore == nil)
    let range = try #require(ScrollOffsetRange(contentHeight: 3000, visibleHeight: 700))
    #expect(
      tracker.nextRestoreAction(
        normalizedScrollOffset: 200, range: range, measuredContentHeight: 3000) == .none)
  }

  @MainActor
  @Test func activeParagraphIsTheTopmostBlockCrossingTheReadingLine() {
    let owner = AccountRef(id: AccountID(userID: "reader-c"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "post-3")
    let scope = ArticleScrollScope(
      owner: owner, post: PostIdentity(postID: "post-3"),
      entry: EntryIdentity(query: query, entryID: "entry-3"), child: "child-3")
    let tracker = ArticleReadingPositionTracker()
    tracker.configure(owner: owner)
    // Recorded out of order; "b" and "a" start within half a point of each other.
    let frames: [(String, CGRect)] = [
      ("c", CGRect(x: 0, y: 600, width: 358, height: 200)),
      ("b", CGRect(x: 0, y: 300.3, width: 358, height: 200)),
      ("a", CGRect(x: 0, y: 300, width: 358, height: 200)),
      ("0", CGRect(x: 0, y: 100, width: 358, height: 100)),
    ]
    for (id, frame) in frames {
      tracker.recordBlock(
        scope: scope, articleID: "art-3", blockID: id, frame: frame,
        normalizedScrollOffset: 350, visibleHeight: 700)
    }
    tracker.observeScroll(normalizedScrollOffset: 350, visibleHeight: 700)
    #expect(tracker.activeAnchor?.blockID == "a")
    tracker.observeScroll(normalizedScrollOffset: 520, visibleHeight: 700)
    #expect(tracker.activeAnchor?.blockID == "c")
    // Past the last paragraph, into replies, no paragraph is held.
    tracker.observeScroll(normalizedScrollOffset: 900, visibleHeight: 700)
    #expect(tracker.activeAnchor == nil)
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

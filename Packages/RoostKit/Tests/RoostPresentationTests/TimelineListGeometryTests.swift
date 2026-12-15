import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

@Suite struct TimelineListGeometryTests {
  private let owner = AccountRef(id: AccountID(userID: "geom-reader"), sessionGeneration: 1)

  private func itemID(_ name: String) -> TimelineListItemID {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "focal-1")
    return .row(.entry(EntryIdentity(query: query, entryID: name)))
  }

  private func focalItemID() -> TimelineListItemID {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "focal-1")
    return .row(.focal(query, owner))
  }

  // MARK: - Height Cache & Invalidation Rules

  @Test func heightCacheInvalidatesPerVersionWithoutSnappingAndClearsOnLayoutChange() {
    var cache = TimelineHeightCache(defaultEstimatedHeight: 140)
    let baseKey = TimelineLayoutCacheKey(
      width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    let idA = itemID("a")
    let idB = itemID("b")
    let v1 = UUID()
    let v2 = UUID()

    #expect(cache.updateLayoutKey(baseKey) == false)
    _ = cache.syncContentVersions([idA: v1, idB: v1])
    let rA = cache.recordMeasured(320, for: idA)
    let rB = cache.recordMeasured(210, for: idB)
    #expect(rA.changed && rA.wasMeasured == false && abs(rA.delta - 180) < 0.01)
    #expect(rB.changed && rB.wasMeasured == false)
    #expect(cache.isMeasured(idA) && cache.cachedHeight(for: idA) == 320)

    // Changing only idA's content version invalidates idA's measured flag without touching idB,
    // and keeps 320 as fallback estimate until self-sizing confirms or adjusts.
    let invalidated = cache.syncContentVersions([idA: v2, idB: v1])
    #expect(invalidated == [idA])
    #expect(!cache.isMeasured(idA) && cache.cachedHeight(for: idA) == nil)
    #expect(cache.height(for: idA) == 320)
    #expect(cache.isMeasured(idB) && cache.cachedHeight(for: idB) == 210)

    // Identical layout key (within 0.5 pt width tolerance) does NOT clear cache.
    let minorWidthKey = TimelineLayoutCacheKey(
      width: 390.4, bodySize: 17, detailSize: 19, lineHeight: .standard,
      density: .comfortable, mediaSize: .standard, dynamicType: .large)
    #expect(cache.updateLayoutKey(minorWidthKey) == false)
    #expect(cache.isMeasured(idB))

    // Width, font size, line height, density, media size, or Dynamic Type change clears all.
    let changedKeys: [TimelineLayoutCacheKey] = [
      TimelineLayoutCacheKey(
        width: 430, bodySize: 17, detailSize: 19, lineHeight: .standard,
        density: .comfortable, mediaSize: .standard, dynamicType: .large),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 20, detailSize: 22, lineHeight: .standard,
        density: .comfortable, mediaSize: .standard, dynamicType: .large),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 17, detailSize: 19, lineHeight: .relaxed,
        density: .comfortable, mediaSize: .standard, dynamicType: .large),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
        density: .compact, mediaSize: .standard, dynamicType: .large),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
        density: .comfortable, mediaSize: .compact, dynamicType: .large),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
        density: .comfortable, mediaSize: .standard, dynamicType: .accessibility2),
      TimelineLayoutCacheKey(
        width: 390, bodySize: 17, detailSize: 19, lineHeight: .standard,
        density: .comfortable, mediaSize: .standard, dynamicType: .large,
        verticalSizeClassCompact: true),
    ]
    for nextKey in changedKeys {
      var probe = cache
      probe.recordMeasured(320, for: idA)
      #expect(probe.updateLayoutKey(nextKey) == true)
      #expect(probe.measuredCount == 0)
      #expect(!probe.isMeasured(idA))
      #expect(probe.height(for: idA) == 320)
    }
    var cleared = cache
    cleared.resetAll()
    #expect(cleared.height(for: idA) == 140)

    // Prune drops removed items.
    cache.recordMeasured(320, for: idA)
    cache.prune(retaining: [idB])
    #expect(!cache.isMeasured(idA) && cache.isMeasured(idB))
  }

  // MARK: - Incremental Column Layout Engine

  @Test func columnLayoutEngineUpdatesOnlySuffixFramesAndBinarySearchesRects() {
    var engine = TimelineColumnLayoutEngine()
    let items = (0..<200).map { itemID("row-\($0)") }
    engine.rebuild(items: items, width: 390) { _ in 100 }

    #expect(engine.count == 200)
    #expect(engine.contentHeight == 20_000)
    #expect(engine.frame(at: 0) == CGRect(x: 0, y: 0, width: 390, height: 100))
    #expect(engine.frame(at: 150) == CGRect(x: 0, y: 15_000, width: 390, height: 100))

    // Growing item 150 by +75 pt must only touch range 150..<200 and leave 0..<150 untouched.
    let delta = engine.updateHeight(at: 150, height: 175)
    #expect(abs(delta - 75) < 0.01)
    #expect(engine.lastRecomputedRange == 150..<200)
    #expect(engine.frame(at: 149) == CGRect(x: 0, y: 14_900, width: 390, height: 100))
    #expect(engine.frame(at: 150) == CGRect(x: 0, y: 15_000, width: 390, height: 175))
    #expect(engine.frame(at: 151) == CGRect(x: 0, y: 15_175, width: 390, height: 100))
    #expect(engine.contentHeight == 20_075)

    // Binary search intersects only overlapping frames.
    let visible = engine.visibleIndexRange(in: CGRect(x: 0, y: 14_950, width: 390, height: 300))
    #expect(visible == 149..<152)

    // Empty / out-of-bounds rect returns empty range.
    #expect(engine.visibleIndexRange(in: CGRect(x: 0, y: 30_000, width: 390, height: 300)).isEmpty)
  }

  // MARK: - Anchor Capture, Compensation & Short-Thread Trailing Space

  @Test func anchorCaptureAndTargetOffsetMatchPlanSection3Arithmetic() {
    let items = [itemID("anc-1"), focalItemID(), itemID("reply-1")]
    let frames = [
      CGRect(x: 0, y: 0, width: 390, height: 100),
      CGRect(x: 0, y: 100, width: 390, height: 220),
      CGRect(x: 0, y: 320, width: 390, height: 180),
    ]

    // Plan Section 3 example: old row minY = 100, reader scrolled 60 pt into it -> visibleTop = 160.
    let anchor = TimelineAnchorCalculator.captureAnchor(
      items: items, frames: frames, visibleTop: 160)
    #expect(anchor?.itemID == focalItemID())
    #expect(anchor?.intraRowOffset == 60)
    #expect(abs((anchor?.intraRowFraction ?? -1) - (60.0 / 220.0)) < 0.001)

    // Ancestors of height 280 inserted above -> new focal minY = 380 -> target visibleTop = 440.
    let offset = TimelineAnchorCalculator.targetContentOffsetY(
      itemMinY: 380, intraRowOffset: 60,
      adjustedTopInset: 98, adjustedBottomInset: 34,
      contentHeight: 1600, boundsHeight: 844)
    #expect(abs((offset + 98) - 440) < 0.01)

    // Target exceeding scrollable range clamps to reachable upper bound.
    let clampedHigh = TimelineAnchorCalculator.targetContentOffsetY(
      itemMinY: 1400, intraRowOffset: 50,
      adjustedTopInset: 98, adjustedBottomInset: 34,
      contentHeight: 1500, boundsHeight: 844)
    #expect(abs(clampedHigh - (1500 - 844 + 34)) < 0.01)

    // Pull-to-refresh overscroll (negative visibleTop) clamps captured intra-row offset to 0.
    let topAnchor = TimelineAnchorCalculator.captureAnchor(
      items: items, frames: frames, visibleTop: -60)
    #expect(topAnchor == TimelineVisualAnchor(itemID: itemID("anc-1"), intraRowOffset: 0))
  }

  @Test func shortThreadTrailingInsetMatchesPlanExampleAndShrinksWithoutOscillation() {
    // Plan Section 3 exact numbers:
    // visibleHeight = 760, focalMinY = 100, focal..end = 520 (contentHeight = 620), intraRowOffset = 60.
    // Needed trailing space = 760 - (620 - 160) = 300 pt.
    let trailing = TimelineAnchorCalculator.shortThreadTrailingInset(
      focalMinY: 100, focalIntraRowOffset: 60,
      contentHeight: 620, boundsHeight: 900,
      adjustedTopInset: 100, baseBottomInset: 40)
    #expect(trailing == 300)

    // Re-evaluating with baseBottomInset unchanged produces identical 300 (no self-feeding growth).
    let repeated = TimelineAnchorCalculator.shortThreadTrailingInset(
      focalMinY: 100, focalIntraRowOffset: 60,
      contentHeight: 620, boundsHeight: 900,
      adjustedTopInset: 100, baseBottomInset: 40)
    #expect(repeated == 300)

    // Replies grow -> trailing shrinks; once replies fill viewport -> trailing drops to 0.
    let grown = TimelineAnchorCalculator.shortThreadTrailingInset(
      focalMinY: 100, focalIntraRowOffset: 60,
      contentHeight: 780, boundsHeight: 900,
      adjustedTopInset: 100, baseBottomInset: 40)
    #expect(grown == 140)

    let full = TimelineAnchorCalculator.shortThreadTrailingInset(
      focalMinY: 100, focalIntraRowOffset: 60,
      contentHeight: 980, boundsHeight: 900,
      adjustedTopInset: 100, baseBottomInset: 40)
    #expect(full == 0)

    // Focal at top with no ancestors and 0 intraRowOffset needs no trailing space even if short.
    let noAncestorsAtTop = TimelineAnchorCalculator.shortThreadTrailingInset(
      focalMinY: 0, focalIntraRowOffset: 0,
      contentHeight: 300, boundsHeight: 900,
      adjustedTopInset: 100, baseBottomInset: 40)
    #expect(noAncestorsAtTop == 0)
  }

  @Test func aboveTopSelfSizingCompensationDistinguishesUnmeasuredScrollFromMeasuredExpand() {
    let visibleTop: CGFloat = 500
    // Fully above visibleTop: always compensate.
    #expect(
      TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: CGRect(x: 0, y: 200, width: 390, height: 150),
        visibleTop: visibleTop, wasPreviouslyMeasured: true))
    // Crossing visibleTop while previously unmeasured (upward scroll through unmeasured row): compensate.
    #expect(
      TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: CGRect(x: 0, y: 420, width: 390, height: 140),
        visibleTop: visibleTop, wasPreviouslyMeasured: false))
    // Crossing visibleTop while already measured (expanding below reading line): do not shift top away.
    #expect(
      !TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: CGRect(x: 0, y: 420, width: 390, height: 140),
        visibleTop: visibleTop, wasPreviouslyMeasured: true))
    // Below visibleTop: never compensate.
    #expect(
      !TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: CGRect(x: 0, y: 520, width: 390, height: 140),
        visibleTop: visibleTop, wasPreviouslyMeasured: false))
  }

  // MARK: - Visibility Fractions & Thresholds

  @Test func visibilityCalculatorHandlesNormalAndOversizedArticleCells() {
    let viewport = CGRect(x: 0, y: 100, width: 390, height: 700)

    // Normal 100pt cell 60% visible -> >= 0.5 exposure/media threshold.
    let normalVisible = TimelineVisibilityCalculator.visibleFraction(
      itemFrame: CGRect(x: 0, y: 60, width: 390, height: 100), visibleRect: viewport)
    #expect(abs(normalVisible - 0.6) < 0.01)
    #expect(TimelineVisibilityCalculator.isVisibleForExposureAndMedia(fraction: normalVisible))

    // Normal 100pt cell 20% visible -> translation visible (>= 0.1), exposure/media false (< 0.5).
    let partialVisible = TimelineVisibilityCalculator.visibleFraction(
      itemFrame: CGRect(x: 0, y: 20, width: 390, height: 100), visibleRect: viewport)
    #expect(abs(partialVisible - 0.2) < 0.01)
    #expect(TimelineVisibilityCalculator.isVisibleForTranslation(fraction: partialVisible))
    #expect(!TimelineVisibilityCalculator.isVisibleForExposureAndMedia(fraction: partialVisible))

    // Tall 2400pt Article cell filling the 700pt viewport -> fraction = 1.0 (not 700/2400 = 0.29).
    let tallArticle = TimelineVisibilityCalculator.visibleFraction(
      itemFrame: CGRect(x: 0, y: 0, width: 390, height: 2400), visibleRect: viewport)
    #expect(tallArticle == 1.0)
    #expect(TimelineVisibilityCalculator.isVisibleForExposureAndMedia(fraction: tallArticle))

    // Completely offscreen -> 0.
    let offscreen = TimelineVisibilityCalculator.visibleFraction(
      itemFrame: CGRect(x: 0, y: 900, width: 390, height: 120), visibleRect: viewport)
    #expect(offscreen == 0)
  }

  // MARK: - Restore Request State Machine & User Interruption

  @Test func restoreStateMachineCancelsOnUserDragConsumesSequencesOnceAndStopsOscillation() {
    var sm = TimelineRestoreStateMachine()
    let targetA = itemID("row-150")
    let targetB = itemID("row-200")

    // One-shot sequence consumption rejects duplicate replays from repeated SwiftUI updates.
    #expect(sm.consumeRequestIfNew(1) == true)
    #expect(sm.consumeRequestIfNew(1) == false)
    #expect(sm.consumeRequestIfNew(0) == false)
    #expect(sm.consumeRequestIfNew(2) == true)

    // User interruption permanently cancels in-flight restore token even after finger lifts.
    let token1 = sm.beginRestore(targetID: targetA, intraRowOffset: 40)
    #expect(token1 != nil)
    #expect(sm.canApply(token: token1!) == true)

    sm.userDidBeginInteracting()
    #expect(sm.canApply(token: token1!) == false)
    #expect(sm.state == .cancelledByUser(token1!))
    #expect(sm.evaluatePass(token: token1!, error: 20) == .stop)

    // Starting another restore while user is still interacting is rejected unless explicitly overridden.
    #expect(sm.beginRestore(targetID: targetB, intraRowOffset: 0) == nil)

    // After finger lifts, old token1 remains permanently invalid.
    sm.userDidEndInteracting()
    #expect(sm.canApply(token: token1!) == false)

    // New restore converges when error drops below tolerance.
    let token2 = sm.beginRestore(targetID: targetB, intraRowOffset: 10)!
    #expect(sm.evaluatePass(token: token2, error: 80) == .apply)
    #expect(sm.evaluatePass(token: token2, error: 12) == .apply)
    #expect(sm.evaluatePass(token: token2, error: 0.2) == .reached)
    #expect(sm.state == .completed(token2))
    #expect(sm.canApply(token: token2) == false)

    // Non-shrinking error stops immediately to prevent oscillation.
    let token3 = sm.beginRestore(targetID: targetB, intraRowOffset: 10)!
    #expect(sm.evaluatePass(token: token3, error: 15) == .apply)
    #expect(sm.evaluatePass(token: token3, error: 15) == .stop)
    #expect(sm.state == .completed(token3))

    // Self-sizing target jump (new unvisited targetY) is allowed to converge, while oscillating
    // back to a previously visited targetY stops immediately.
    let token4 = sm.beginRestore(targetID: targetB, intraRowOffset: 10)!
    #expect(sm.evaluatePass(token: token4, error: 190, targetY: 1260) == .apply)
    #expect(sm.evaluatePass(token: token4, error: 435, targetY: 1695) == .apply)
    #expect(sm.evaluatePass(token: token4, error: 0.1, targetY: 1695) == .reached)

    let token5 = sm.beginRestore(targetID: targetB, intraRowOffset: 10)!
    #expect(sm.evaluatePass(token: token5, error: 100, targetY: 1200) == .apply)
    #expect(sm.evaluatePass(token: token5, error: 120, targetY: 1320) == .apply)
    #expect(sm.evaluatePass(token: token5, error: 120, targetY: 1200) == .stop)
  }

  // MARK: - Hosted Cell Visibility Synchronous Offscreen Teardown

  @Test @MainActor func hostedCellVisibilityFiresSynchronousOffscreenCleanupsAndThresholds() {
    let visibility = TimelineHostedCellVisibility()
    var cleanupCount = 0
    let id = UUID()
    visibility.registerOffscreenCleanup(id: id) { cleanupCount += 1 }

    visibility.update(displayed: true, fraction: 0.2)
    #expect(visibility.isDisplayed)
    #expect(visibility.isVisibleAtTenth)
    #expect(!visibility.isVisibleAtHalf)
    #expect(cleanupCount == 0)

    visibility.update(displayed: true, fraction: 0.75)
    #expect(visibility.isVisibleAtHalf)
    #expect(cleanupCount == 0)

    visibility.endDisplay()
    #expect(!visibility.isDisplayed)
    #expect(!visibility.isVisibleAtTenth)
    #expect(!visibility.isVisibleAtHalf)
    #expect(cleanupCount == 1)

    visibility.unregisterOffscreenCleanup(id: id)
    visibility.endDisplay()
    #expect(cleanupCount == 1)
  }

  // MARK: - Split Article Items & Model Anchor Mapping

  private func makeArticlePost(
    postID: String = "focal-art-1",
    articleID: String = "article-1",
    blockIDs: [String] = ["0", "1", "2"],
    withBody: Bool = true,
    available: Bool = true,
    filtered: FilterNotice? = nil
  ) -> PostRowModel {
    let blocks = blockIDs.enumerated().map { idx, id in
      ArticleBlock(
        id: id, kind: idx == 0 ? .heading : .paragraph,
        text: TextDocument(rawText: "Block \(id)", textRevision: "r-\(id)", indexUnit: .utf16),
        media: [], sources: [], headingLevel: idx == 0 ? 2 : nil)
    }
    let article = ArticlePreview(
      id: articleID, title: "Split Article", preview: "Summary",
      body: withBody ? ArticleBody(blocks: blocks, cover: nil) : nil,
      readingStatus: withBody ? .full : .summary)
    return PostRowModel(
      id: PostIdentity(postID: postID), owner: owner, revision: 1, author: nil,
      text: AttributedString("Lead-in"), createdAt: nil, counts: [:], media: [], quote: nil,
      repostedBy: nil, article: article, available: available, filtered: filtered)
  }

  @Test func articleSplitPlanProducesIdenticalIDsForPreheatedAndFormalDetailAndSkipsOtherTimelines()
  {
    let postID = "focal-art-1"
    let detailQuery = QueryIdentity(account: owner.id, timeline: .post, owner: postID)
    let homeQuery = QueryIdentity(account: owner.id, timeline: .home)
    let focalPost = makeArticlePost(postID: postID, blockIDs: ["h0", "p1", "p1", "p2"])

    // Preheated split deduplicates block IDs and emits header -> blocks -> tail.
    let preheatedPlan = TimelineArticleSplitPlan.resolvePreheated(
      post: focalPost, query: detailQuery, account: owner)
    let focalRowID = TimelineRowRenderingIdentity.focal(detailQuery, owner)
    #expect(
      preheatedPlan?.itemIDs == [
        .row(focalRowID),
        .articleBlock(row: focalRowID, articleID: "article-1", blockID: "h0"),
        .articleBlock(row: focalRowID, articleID: "article-1", blockID: "p1"),
        .articleBlock(row: focalRowID, articleID: "article-1", blockID: "p2"),
        .articleTail(row: focalRowID, articleID: "article-1"),
      ])

    // Authoritative formal focal row produces the exact same sequence of item IDs.
    let formalRow = TimelineEntryRow(
      id: EntryIdentity(query: detailQuery, entryID: "entry-focal"),
      pinned: false,
      children: [TimelineChildRow(id: "c0", content: .post(focalPost))],
      occurrences: [],
      focalChildID: "c0")
    let formalPlan = TimelineArticleSplitPlan.resolve(
      row: formalRow, query: detailQuery, revealedPosts: [])
    #expect(formalPlan?.itemIDs == preheatedPlan?.itemIDs)
    #expect(formalPlan?.focalChildIndex == 0)

    // Outline targets map directly to header and paragraph item IDs.
    #expect(
      TimelineArticleSplitPlan.itemID(
        for: .beginning(article: "article-1"), rowIdentity: focalRowID) == .row(focalRowID))
    #expect(
      TimelineArticleSplitPlan.itemID(
        for: .block(article: "article-1", block: "p2"), rowIdentity: focalRowID)
        == .articleBlock(row: focalRowID, articleID: "article-1", blockID: "p2"))

    // Non-detail timelines, summary-only, unavailable, and unrevealed filtered posts never split.
    let homeRow = TimelineEntryRow(
      id: EntryIdentity(query: homeQuery, entryID: "entry-home"),
      pinned: false,
      children: [TimelineChildRow(id: "c0", content: .post(focalPost))],
      occurrences: [],
      focalChildID: "c0")
    #expect(
      TimelineArticleSplitPlan.resolve(row: homeRow, query: homeQuery, revealedPosts: []) == nil)
    #expect(
      TimelineArticleSplitPlan.resolvePreheated(post: focalPost, query: homeQuery, account: owner)
        == nil)

    let summaryPost = makeArticlePost(postID: postID, withBody: false)
    #expect(
      TimelineArticleSplitPlan.resolvePreheated(
        post: summaryPost, query: detailQuery, account: owner) == nil)

    let unavailablePost = makeArticlePost(postID: postID, available: false)
    #expect(
      TimelineArticleSplitPlan.resolvePreheated(
        post: unavailablePost, query: detailQuery, account: owner) == nil)

    let filteredPost = makeArticlePost(
      postID: postID, filtered: FilterNotice(rule: "r1", source: "local", summary: "Muted keyword"))
    let filteredRow = TimelineEntryRow(
      id: EntryIdentity(query: detailQuery, entryID: "entry-filtered"),
      pinned: false,
      children: [TimelineChildRow(id: "c0", content: .post(filteredPost))],
      occurrences: [],
      focalChildID: "c0")
    #expect(
      TimelineArticleSplitPlan.resolve(row: filteredRow, query: detailQuery, revealedPosts: [])
        == nil)
    #expect(
      TimelineArticleSplitPlan.resolve(
        row: filteredRow, query: detailQuery, revealedPosts: [postID])?.itemIDs.count == 5)
  }

  @Test func viewportAnchorMapperRoundTripsSplitParagraphsAndScalesFractionalOffsets() throws {
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: "focal-1")
    let focalRow = TimelineRowRenderingIdentity.focal(query, owner)
    let ancestorID = itemID("anc-1")
    let headerID = TimelineListItemID.row(focalRow)
    let b0 = TimelineListItemID.articleBlock(row: focalRow, articleID: "art-1", blockID: "0")
    let b1 = TimelineListItemID.articleBlock(row: focalRow, articleID: "art-1", blockID: "1")
    let tailID = TimelineListItemID.articleTail(row: focalRow, articleID: "art-1")
    let replyID = itemID("reply-1")

    let items = [ancestorID, headerID, b0, b1, tailID, replyID]
    let frames = [
      CGRect(x: 0, y: 0, width: 390, height: 120),
      CGRect(x: 0, y: 120, width: 390, height: 180),
      CGRect(x: 0, y: 300, width: 390, height: 100),
      CGRect(x: 0, y: 400, width: 390, height: 200),
      CGRect(x: 0, y: 600, width: 390, height: 150),
      CGRect(x: 0, y: 750, width: 390, height: 110),
    ]

    // Reading 50 pt into block 1 (minY 400, height 200 -> visibleTop = 450, fraction = 0.25).
    let captured = try #require(
      TimelineAnchorCalculator.captureAnchor(items: items, frames: frames, visibleTop: 450))
    #expect(captured.itemID == b1)
    #expect(captured.intraRowOffset == 50)
    #expect(abs(captured.intraRowFraction - 0.25) < 0.001)

    // Equivalent model ViewportAnchor expresses offset relative to focal header (450 - 120 = 330).
    let modelAnchor = try #require(
      TimelineViewportAnchorMapper.modelAnchor(
        from: captured, items: items, frames: frames,
        entryIDForRow: { $0 == focalRow ? "entry-focal" : nil }))
    #expect(modelAnchor == ViewportAnchor(entryID: "entry-focal", offset: 330))

    // Round-tripping modelAnchor maps back to block 1 with intraRowOffset 50 and fraction 0.25.
    let roundTripped = try #require(
      TimelineViewportAnchorMapper.visualTarget(
        for: modelAnchor, rowIdentity: focalRow, items: items, frames: frames))
    #expect(roundTripped.itemID == b1)
    #expect(abs(roundTripped.intraRowOffset - 50) < 0.01)
    #expect(abs(roundTripped.intraRowFraction - 0.25) < 0.001)

    // Scaling across a typography change (height 200 -> 320) keeps 25% (= 80 pt).
    #expect(abs(roundTripped.resolvedOffset(forItemHeight: 320, useFraction: true) - 80) < 0.01)
    #expect(abs(roundTripped.resolvedOffset(forItemHeight: 320, useFraction: false) - 50) < 0.01)

    // Paragraph anchor extraction yields block 1 inside paragraphs, nil on header/tail/replies.
    let paragraphAnchor = try #require(
      TimelineViewportAnchorMapper.articleParagraphAnchor(from: captured, owner: owner))
    #expect(paragraphAnchor.blockID == "1")
    #expect(paragraphAnchor.articleID == "art-1")
    #expect(abs(paragraphAnchor.fractionInBlock - 0.25) < 0.001)

    let headerAnchor = TimelineAnchorCalculator.captureAnchor(
      items: items, frames: frames, visibleTop: 140)
    let tailAnchor = TimelineAnchorCalculator.captureAnchor(
      items: items, frames: frames, visibleTop: 620)
    let replyAnchor = TimelineAnchorCalculator.captureAnchor(
      items: items, frames: frames, visibleTop: 780)
    #expect(
      TimelineViewportAnchorMapper.articleParagraphAnchor(from: headerAnchor, owner: owner) == nil)
    #expect(
      TimelineViewportAnchorMapper.articleParagraphAnchor(from: tailAnchor, owner: owner) == nil)
    #expect(
      TimelineViewportAnchorMapper.articleParagraphAnchor(from: replyAnchor, owner: owner) == nil)
  }

  // MARK: - Mixed Full-Width + 3-Column Media Grid + Sticky Supplementary Layout Engine

  @Test func mixedLayoutEngineBuildsAlternatingGridAndFullWidthSectionsWithStickySpace() throws {
    var engine = TimelineColumnLayoutEngine()
    let header = TimelineListItemID.ownerHeader
    let g0 = itemID("g0")
    let g1 = itemID("g1")
    let g2 = itemID("g2")
    let g3 = itemID("g3")
    let g4 = itemID("g4")
    let fullMasked = itemID("masked")
    let g5 = itemID("g5")
    let g6 = itemID("g6")
    let footer = TimelineListItemID.appendContinuation

    let items = [header, g0, g1, g2, g3, g4, fullMasked, g5, g6, footer]
    let modes: [TimelineListItemLayoutMode] = [
      .fullWidth,
      .gridTile, .gridTile, .gridTile,
      .gridTile, .gridTile,
      .fullWidth,
      .gridTile, .gridTile,
      .fullWidth,
    ]

    // Wide iPad container (1000 pt): grid is constrained to ReadingStyle.readingWidth (680 pt) and centered.
    engine.rebuild(
      items: items,
      modes: modes,
      width: 1000,
      gridMetrics: .mediaGrid,
      stickyPlacement: .afterItem(0),
      stickyHeight: 56
    ) { id in
      switch id {
      case header: 200
      case fullMasked: 160
      case footer: 64
      default: 100
      }
    }

    let expectedGridWidth: CGFloat = ReadingStyle.readingWidth
    let expectedOriginX: CGFloat = (1000 - expectedGridWidth) / 2
    let expectedTileWidth: CGFloat = (expectedGridWidth - 8) / 3

    // Header occupies 0..<200, sticky supplementary reserves 200..<256.
    #expect(engine.frame(for: header) == CGRect(x: 0, y: 0, width: 1000, height: 200))
    #expect(engine.stickyNaturalFrame == CGRect(x: 0, y: 200, width: 1000, height: 56))

    // First grid row (g0, g1, g2) sits directly under sticky (y = 256) with 3 equal columns & 4 pt gap.
    let f0 = try #require(engine.frame(for: g0))
    let f1 = try #require(engine.frame(for: g1))
    let f2 = try #require(engine.frame(for: g2))
    #expect(abs(f0.minY - 256) < 0.01)
    #expect(abs(f1.minY - 256) < 0.01)
    #expect(abs(f2.minY - 256) < 0.01)
    #expect(abs(f0.minX - expectedOriginX) < 0.01)
    #expect(abs(f1.minX - (f0.maxX + 4)) < 0.01)
    #expect(abs(f2.minX - (f1.maxX + 4)) < 0.01)
    #expect(abs(f0.width - expectedTileWidth) < 0.01)
    #expect(abs(f0.height - expectedTileWidth) < 0.01)
    #expect(abs(f1.width - f0.width) < 0.01 && abs(f2.width - f0.width) < 0.01)
    #expect(abs(f2.maxX - (expectedOriginX + expectedGridWidth)) < 0.01)

    // Second grid row (g3, g4) starts 4 pt below first row.
    let f3 = try #require(engine.frame(for: g3))
    let f4 = try #require(engine.frame(for: g4))
    let row2Y = 256 + expectedTileWidth + 4
    #expect(abs(f3.minY - row2Y) < 0.01 && abs(f4.minY - row2Y) < 0.01)
    #expect(abs(f3.minX - expectedOriginX) < 0.01)
    #expect(abs(f4.minX - (f3.maxX + 4)) < 0.01)

    // Full-width masked row sits right below partial grid row 2.
    let maskedFrame = try #require(engine.frame(for: fullMasked))
    let maskedY = row2Y + expectedTileWidth
    #expect(abs(maskedFrame.minY - maskedY) < 0.01)
    #expect(maskedFrame.width == 1000 && maskedFrame.height == 160)

    // Second grid run (g5, g6) starts directly under masked row.
    let f5 = try #require(engine.frame(for: g5))
    let f6 = try #require(engine.frame(for: g6))
    #expect(abs(f5.minY - maskedFrame.maxY) < 0.01)
    #expect(abs(f6.minY - maskedFrame.maxY) < 0.01)
    #expect(abs(f5.minX - expectedOriginX) < 0.01)
    #expect(abs(f6.minX - (f5.maxX + 4)) < 0.01)

    // Footer starts below second grid run.
    let footerFrame = try #require(engine.frame(for: footer))
    #expect(abs(footerFrame.minY - f5.maxY) < 0.01)
    #expect(abs(engine.contentHeight - footerFrame.maxY) < 0.01)

    // Growing header by +80 pt shifts sticky naturalY and every item below by exactly +80 pt.
    let headerDelta = engine.updateHeight(at: 0, height: 280)
    #expect(abs(headerDelta - 80) < 0.01)
    #expect(abs(engine.stickyNaturalY - 280) < 0.01)
    #expect(abs((engine.frame(for: g0)?.minY ?? 0) - 336) < 0.01)
    #expect(abs((engine.frame(for: fullMasked)?.minY ?? 0) - (maskedY + 80)) < 0.01)

    // Growing sticky height by +24 pt (56 -> 80) shifts all items after sticky by +24 pt, not header.
    let stickyDelta = engine.updateStickyHeight(80)
    #expect(abs(stickyDelta - 24) < 0.01)
    #expect(engine.frame(for: header)?.height == 280)
    #expect(abs((engine.frame(for: g0)?.minY ?? 0) - 360) < 0.01)
    #expect(abs((engine.frame(for: g1)?.minY ?? 0) - 360) < 0.01)
    #expect(abs((engine.frame(for: g2)?.minY ?? 0) - 360) < 0.01)

    // Binary search over row 1 returns all 3 columns of row 1 (indices 1, 2, 3).
    let hit = engine.visibleIndexRange(in: CGRect(x: 0, y: 370, width: 1000, height: 20))
    #expect(hit == 1..<4)
  }
}

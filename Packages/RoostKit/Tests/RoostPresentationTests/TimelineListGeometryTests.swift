import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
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
    #expect(anchor == TimelineVisualAnchor(itemID: focalItemID(), intraRowOffset: 60))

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
}

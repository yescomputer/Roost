import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing
import UIKit

@testable import RoostUI

@Suite
struct TimelineAnchorRestoreTests {
  private let account = AccountRef(id: AccountID(userID: "anchor-test"), sessionGeneration: 1)
  private var query: QueryIdentity {
    QueryIdentity(account: account.id, timeline: .home, sort: "latest")
  }

  @Test @MainActor func focalPostKeepsSentenceWhenTranslationMovesBody() throws {
    let query = QueryIdentity(account: account.id, timeline: .post, owner: "detail")
    let cell = TimelineHostedCollectionCell(frame: CGRect(x: 0, y: 0, width: 320, height: 1600))
    cell.hostedItemID = .row(.focal(query, account))
    let view = ReadingBodyTextView(usingTextLayoutManager: false)
    view.accessibilityIdentifier = "post-detail"
    let text = String(repeating: "原文和 emoji 🦉 ", count: 36)
    func layout(_ width: CGFloat) -> PostTextLayout {
      PostTextLayout(
        key: .init(
          plainText: text, runs: [], width: width, fontSize: 18, lineSpacing: 2, lineLimit: nil,
          defaultRightToLeft: false, tailMetrics: nil))
    }
    let original = layout(230)
    view.frame = CGRect(x: 0, y: 40, width: 230, height: original.height)
    view.readingLayout = original
    cell.contentView.addSubview(view)
    view.registerInRow()
    let top = original.lines[5].rect.minY + 40
    let line = try #require(cell.readingLine(at: top))
    view.frame.origin.y += 180
    let moved = try #require(cell.readingOffset(line))
    #expect(abs(moved - top - 180) < 0.5)
    view.readingLayout = layout(160)
    let narrow = try #require(cell.readingOffset(line))
    #expect(narrow > moved)
    view.removeFromSuperview()
    #expect(cell.readingOffset(line) == nil)
  }

  private func rowItem(_ id: String) -> TimelineListItemID {
    .row(.entry(EntryIdentity(query: query, entryID: id)))
  }

  @Test func partiallyVisibleLeadingRowAnchorsToNextRowSoHeightDeltaDoesNotShiftViewport() throws {
    let prev = rowItem("prev")
    let first = rowItem("first")
    let second = rowItem("second")
    let items = [prev, first, second]

    // Before cold start: `prev` is 500 pt (e.g. translated 1-line body), with only 16.7 pt
    // remaining visible (matching a partially visible action bar of 4.7 pt + 12 pt padding).
    let framesBefore = [
      CGRect(x: 0, y: 0, width: 440, height: 500),
      CGRect(x: 0, y: 500, width: 440, height: 512),
      CGRect(x: 0, y: 1012, width: 440, height: 512),
    ]
    let visibleTopBefore: CGFloat = 483.3
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: framesBefore, visibleTop: visibleTopBefore, preferRowsOnly: true))
    let persisted = try #require(
      TimelineViewportAnchorMapper.modelAnchor(
        from: visual, items: items, frames: framesBefore,
        entryIDForRow: { identity in
          if case .entry(let entry) = identity { return entry.entryID }
          return nil
        }))

    // After cold start: `prev` is 22 pt taller (e.g. untranslated 2-line body because its visible
    // fraction is below the 10% automatic translation threshold).
    let framesAfter = [
      CGRect(x: 0, y: 0, width: 440, height: 522),
      CGRect(x: 0, y: 522, width: 440, height: 512),
      CGRect(x: 0, y: 1034, width: 440, height: 512),
    ]
    let restored = try #require(
      TimelineViewportAnchorMapper.visualTarget(
        for: persisted,
        rowIdentity: .entry(EntryIdentity(query: query, entryID: persisted.entryID)),
        items: items,
        frames: framesAfter))
    let restoredIndex = try #require(items.firstIndex(of: restored.itemID))
    let restoredFrame = framesAfter[restoredIndex]
    let visibleTopAfter =
      restoredFrame.minY
      + restored.resolvedOffset(forItemHeight: restoredFrame.height, useFraction: false)

    // `first` must remain exactly 16.7 pt below `visibleTop` (0 pt extra shift, not +22 pt).
    let firstTopBefore = framesBefore[1].minY - visibleTopBefore
    let firstTopAfter = framesAfter[1].minY - visibleTopAfter
    #expect(abs(firstTopAfter - firstTopBefore) <= 0.5)
    // `prev`'s visible tail stays 16.7 pt (not 38.7 pt).
    let prevTailAfter = framesAfter[0].maxY - visibleTopAfter
    #expect(abs(prevTailAfter - 16.7) <= 0.5)
  }

  @Test func mostlyVisibleLeadingRowKeepsPositiveAnchorAndDoesNotShiftDownwardOnExpansion() throws {
    let prev = rowItem("prev")
    let first = rowItem("first")
    let items = [prev, first]
    let frames = [
      CGRect(x: 0, y: 0, width: 440, height: 500),
      CGRect(x: 0, y: 500, width: 440, height: 512),
    ]
    // 80% of `prev` (400 pt) is still visible.
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: frames, visibleTop: 100, preferRowsOnly: true))
    #expect(visual.itemID == prev)
    #expect(abs(visual.intraRowOffset - 100) <= 0.5)
    #expect(
      !TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: frames[0], visibleTop: 100, wasPreviouslyMeasured: true))
  }

  @Test func mostlyOffscreenMeasuredRowSelfSizingCompensatesAboveTop() {
    let frame = CGRect(x: 0, y: 0, width: 440, height: 522)
    // 60 pt visible (~11.5% < 50%): translating `prev` from 522 -> 500 must keep rows below pinned.
    #expect(
      TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: frame, visibleTop: 462, wasPreviouslyMeasured: true))
    // 20 pt visible (~3.8% < 50%): also compensates.
    #expect(
      TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: frame, visibleTop: 502, wasPreviouslyMeasured: true))
  }

  @Test func mediaGridSideBySideItemsDoNotShiftAnchorToSameRowSibling() throws {
    let a = rowItem("a")
    let b = rowItem("b")
    let items = [a, b]
    let frames = [
      CGRect(x: 0, y: 0, width: 145, height: 145),
      CGRect(x: 147, y: 0, width: 145, height: 145),
    ]
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: frames, visibleTop: 130, preferRowsOnly: true))
    #expect(visual.itemID == a)
    #expect(abs(visual.intraRowOffset - 130) <= 0.5)
  }

  @Test func tallPartiallyVisibleRowExceedingHalfViewportKeepsSelfAnchor() throws {
    let tall = rowItem("tall")
    let next = rowItem("next")
    let items = [tall, next]
    let frames = [
      CGRect(x: 0, y: 0, width: 440, height: 2000),
      CGRect(x: 0, y: 2000, width: 440, height: 400),
    ]
    // 600 pt of `tall` (30% of row, but 75% of an 800 pt viewport) is still on screen.
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: frames, visibleTop: 1400, viewportHeight: 800, preferRowsOnly: true))
    #expect(visual.itemID == tall)
    #expect(abs(visual.intraRowOffset - 1400) <= 0.5)
    #expect(
      !TimelineAnchorCalculator.shouldCompensateAboveTopSelfSizing(
        originalFrame: frames[0], visibleTop: 1400, wasPreviouslyMeasured: true,
        viewportHeight: 800))
  }

  @Test func negativeOffsetRoundTripsThroughJSONAndTriggersFarRestore() throws {
    let first = rowItem("first")
    let anchor = ViewportAnchor(entryID: "first", offset: -16.7)
    let encoded = try JSONEncoder().encode(anchor)
    let decoded = try JSONDecoder().decode(ViewportAnchor.self, from: encoded)
    #expect(decoded == anchor)

    let target = TimelineVisualAnchor(itemID: first, intraRowOffset: -16.7)
    let decision = TimelineInitialRestorePolicy.resolve(
      projected: decoded, firstRowEntryID: "prev", target: target,
      preApplyAnchor: nil, newItems: [rowItem("prev"), first])
    #expect(decision == .farRestore(target))

    // If the preceding row disappeared so `first` is now row 0, clamping stays at top.
    let atTopDecision = TimelineInitialRestorePolicy.resolve(
      projected: decoded, firstRowEntryID: "first", target: target,
      preApplyAnchor: nil, newItems: [first])
    #expect(atTopDecision == .stayAtTop)
  }

  @Test func splitArticleDoesNotSkipToNextBlock() throws {
    let focal: TimelineRowRenderingIdentity = .focal(query, account)
    let header = TimelineListItemID.row(focal)
    let block = TimelineListItemID.articleBlock(row: focal, articleID: "a1", blockID: "b1")
    let items = [header, block]
    let frames = [
      CGRect(x: 0, y: 0, width: 440, height: 200),
      CGRect(x: 0, y: 200, width: 440, height: 300),
    ]
    let visual = try #require(
      TimelineAnchorCalculator.captureAnchor(
        items: items, frames: frames, visibleTop: 180, viewportHeight: 800, preferRowsOnly: true))
    #expect(visual.itemID == header)
    #expect(abs(visual.intraRowOffset - 180) <= 0.5)
  }
}

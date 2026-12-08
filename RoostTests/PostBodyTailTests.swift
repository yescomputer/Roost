import CoreGraphics
import Testing

@testable import RoostUI

struct PostBodyTailTests {
  private let metrics = PostBodyTail.Metrics(link: 60, ellipsis: 12, gap: 4)
  /// Ten glyphs of 20 pt from the line's start, in reading order.
  private func glyphs(from start: CGFloat, step: CGFloat) -> [ClosedRange<CGFloat>] {
    (0..<10).map { index in
      let edge = start + CGFloat(index) * step
      return min(edge, edge + step)...max(edge, edge + step)
    }
  }

  @Test func theLinkFollowsALineThatLeavesRoomForIt() {
    let tail = PostBodyTail.resolve(
      line: 0...200, glyphs: glyphs(from: 0, step: 20), bounds: 0...300, metrics: metrics,
      rightToLeft: false)
    #expect(tail == PostBodyTail(cut: nil, ellipsis: nil, link: 204))
  }

  @Test func aFullLineIsCutAtAGlyphAndEndsInAnEllipsisBeforeTheLink() {
    let tail = PostBodyTail.resolve(
      line: 0...200, glyphs: glyphs(from: 0, step: 20), bounds: 0...210, metrics: metrics,
      rightToLeft: false)
    // 210 − 60 − 4 − 12 leaves 134 pt, which holds six whole glyphs.
    #expect(tail == PostBodyTail(cut: 120, ellipsis: 120, link: 136))
    #expect(tail.link + metrics.link <= 210)
    #expect(PostBodyTail.keeps(100...120, cut: 120, rightToLeft: false))
    #expect(!PostBodyTail.keeps(120...140, cut: 120, rightToLeft: false))
  }

  @Test func aLineTooNarrowForAnyGlyphKeepsOnlyTheEllipsisAndTheLink() {
    let tail = PostBodyTail.resolve(
      line: 0...200, glyphs: glyphs(from: 0, step: 20), bounds: 0...90, metrics: metrics,
      rightToLeft: false)
    #expect(tail == PostBodyTail(cut: 0, ellipsis: 0, link: 16))
  }

  @Test func rightToLeftLinesMirrorBothCases() {
    let fits = PostBodyTail.resolve(
      line: 100...300, glyphs: glyphs(from: 300, step: -20), bounds: 0...300, metrics: metrics,
      rightToLeft: true)
    #expect(fits == PostBodyTail(cut: nil, ellipsis: nil, link: 36))
    let cut = PostBodyTail.resolve(
      line: 100...300, glyphs: glyphs(from: 300, step: -20), bounds: 90...300, metrics: metrics,
      rightToLeft: true)
    // The link, the gap and the ellipsis take 76 pt from the column's left edge at 90.
    #expect(cut == PostBodyTail(cut: 180, ellipsis: 168, link: 104))
    #expect(cut.link >= 90)
    #expect(PostBodyTail.keeps(180...200, cut: 180, rightToLeft: true))
    #expect(!PostBodyTail.keeps(160...180, cut: 180, rightToLeft: true))
  }
}

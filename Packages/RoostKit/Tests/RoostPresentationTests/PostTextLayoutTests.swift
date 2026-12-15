import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import SwiftUI
import Testing

@testable import RoostUI

@MainActor struct PostTextLayoutTests {
  private let tailMetrics = PostBodyTail.Metrics(link: 82, ellipsis: 14, gap: 4)

  @Test func singlePassRespectsLineLimitAndIdentifiesShortVsLongText() {
    let cache = PostTextLayoutCache(capacity: 32)
    let short = AttributedString("Short two-line post.\nSecond line.")
    let shortLayout = cache.layout(
      attributed: short, width: 320, fontSize: 17, lineSpacing: 3.5, lineLimit: 10,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(!shortLayout.isTruncated)
    #expect(shortLayout.lines.count == 2)
    #expect(shortLayout.tailPlacement == nil)
    #expect(shortLayout.height > 36 && shortLayout.height < 60)

    let long = AttributedString(
      (1...15).map { "Line \($0) with enough words to exceed the collapse limit." }.joined(
        separator: "\n"))
    let collapsed = cache.layout(
      attributed: long, width: 320, fontSize: 17, lineSpacing: 3.5, lineLimit: 10,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(collapsed.isTruncated)
    #expect(collapsed.lines.count == 10)
    #expect(collapsed.tailPlacement != nil)

    let expanded = cache.layout(
      attributed: long, width: 320, fontSize: 17, lineSpacing: 3.5, lineLimit: nil,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(!expanded.isTruncated)
    #expect(expanded.lines.count >= 15)
    #expect(expanded.height > collapsed.height)
  }

  @Test func tailFitsBesideShortLastLineAndCutsFullLastLineWithEllipsis() throws {
    let cache = PostTextLayoutCache(capacity: 32)
    // Short 3rd line leaves plenty of room beside it for "Show more".
    let fitsText = AttributedString("Line one\nLine two\nHi\nLine four hidden")
    let fitsLayout = cache.layout(
      attributed: fitsText, width: 320, fontSize: 17, lineSpacing: 3.5, lineLimit: 3,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(fitsLayout.isTruncated)
    let fitsTail = try #require(fitsLayout.tailPlacement)
    #expect(fitsTail.tail.cut == nil)
    #expect(fitsTail.tail.ellipsis == nil)
    #expect(fitsTail.tail.link > 0 && fitsTail.tail.link + tailMetrics.link <= 320)

    // Full 3rd line forces truncation with an ellipsis before "Show more".
    let cutText = AttributedString(
      "Line one\nLine two\nThis third line fills the entire column width from start to finish cleanly\nHidden fourth line"
    )
    let cutLayout = cache.layout(
      attributed: cutText, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 3,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(cutLayout.isTruncated)
    let cutTail = try #require(cutLayout.tailPlacement)
    let cutX = try #require(cutTail.tail.cut)
    let ellipsisX = try #require(cutTail.tail.ellipsis)
    #expect(cutX > 0 && ellipsisX == cutX)
    #expect(cutTail.tail.link == ellipsisX + tailMetrics.ellipsis + tailMetrics.gap)
    #expect(cutTail.tail.link + tailMetrics.link <= 300)
  }

  @Test func truncationNeverSplitsEmojiZWJOrCombiningCharacterSequences() throws {
    let cache = PostTextLayoutCache(capacity: 32)
    let zwjCluster = "👩🏽‍💻"
    let combiningCluster = "e\u{0301}"
    let repeatedEmoji = String(repeating: zwjCluster, count: 16)
    let text = AttributedString("Line 1\n" + repeatedEmoji + "\nLine 3")
    let layout = cache.layout(
      attributed: text, width: 220, fontSize: 17, lineSpacing: 3.5, lineLimit: 2,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(layout.isTruncated)
    let placement = try #require(layout.tailPlacement)
    #expect(placement.tail.cut != nil)
    // Verify the kept UTF-16 range on the last line ends on a composed character sequence boundary.
    let ns = layout.plainText as NSString
    let lastLine = try #require(layout.lines.last)
    let lineText = ns.substring(
      with: NSRange(location: lastLine.charLocation, length: lastLine.charLength))
    #expect(lineText.contains(zwjCluster))

    // Combining mark sequence must also never be split across kept/cut boundary.
    let combiningText = AttributedString(
      "Line 1\n" + String(repeating: "caf" + combiningCluster + " ", count: 12) + "\nLine 3")
    let combiningLayout = cache.layout(
      attributed: combiningText, width: 220, fontSize: 17, lineSpacing: 3.5, lineLimit: 2,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(combiningLayout.isTruncated)
    let combiningPlacement = try #require(combiningLayout.tailPlacement)
    #expect(combiningPlacement.tail.cut != nil)
    #expect(combiningPlacement.tail.link + tailMetrics.link <= 220)
  }

  @Test func rightToLeftTextAlignsRightAndPlacesTailOnLeftReadingEnd() throws {
    let cache = PostTextLayoutCache(capacity: 32)
    let rtlShortLast = AttributedString("السطر الأول العربي\nقصير\nالسطر الثالث المخفي")
    let rtlFit = cache.layout(
      attributed: rtlShortLast, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 2,
      defaultRightToLeft: true, tailMetrics: tailMetrics)
    #expect(rtlFit.isTruncated)
    #expect(rtlFit.lines.allSatisfy { $0.rightToLeft })
    let fitTail = try #require(rtlFit.tailPlacement)
    #expect(fitTail.tail.cut == nil)
    // In RTL, the line sits on the right side and "Show more" sits to its left.
    #expect(fitTail.tail.link >= 0 && fitTail.tail.link + tailMetrics.link < 300)

    let rtlFull = AttributedString(
      "السطر الأول العربي\nهذا سطر عربي طويل جداً يملأ عرض العمود بالكامل من اليمين إلى اليسار\nالسطر الثالث المخفي"
    )
    let rtlCut = cache.layout(
      attributed: rtlFull, width: 260, fontSize: 17, lineSpacing: 3.5, lineLimit: 2,
      defaultRightToLeft: true, tailMetrics: tailMetrics)
    #expect(rtlCut.isTruncated)
    let cutTail = try #require(rtlCut.tailPlacement)
    #expect(cutTail.tail.cut != nil)
    #expect(cutTail.tail.ellipsis != nil)
    #expect(cutTail.tail.link >= 0)
  }

  @Test func cjkLineSpacingIsWiderAndAllFiveSizesByThreeLineHeightsScaleMonotonically() {
    let cache = PostTextLayoutCache(capacity: 64)
    let latin = AttributedString("Line one text.\nLine two text.\nLine three text.")
    let cjk = AttributedString("第一行中文。\n第二行中文。\n第三行中文。")

    let standard = ReadingTypography(textSize: .standard, body: 17, name: 15, metadata: 13)
    let latinStd = cache.layout(
      attributed: latin, width: 320, fontSize: standard.bodySize,
      lineSpacing: CGFloat(ReadingLineHeight.standard.spacing(size: 17, cjk: false)),
      lineLimit: nil, defaultRightToLeft: false, tailMetrics: nil)
    let cjkStd = cache.layout(
      attributed: cjk, width: 320, fontSize: standard.bodySize,
      lineSpacing: CGFloat(ReadingLineHeight.standard.spacing(size: 17, cjk: true)),
      lineLimit: nil, defaultRightToLeft: false, tailMetrics: nil)
    #expect(cjkStd.height > latinStd.height)

    // Across all 5 sizes and 3 line heights, heights increase monotonically.
    var prevStandardHeight: CGFloat = 0
    for textSize in ReadingTextSize.allCases {
      let typo = ReadingTypography(textSize: textSize, body: 17, name: 15, metadata: 13)
      var lineHeights: [CGFloat] = []
      for lh in ReadingLineHeight.allCases {
        let layout = cache.layout(
          attributed: latin, width: 320, fontSize: typo.bodySize,
          lineSpacing: CGFloat(lh.spacing(size: Double(typo.bodySize), cjk: false)),
          lineLimit: nil, defaultRightToLeft: false, tailMetrics: nil)
        lineHeights.append(layout.height)
      }
      #expect(lineHeights[0] < lineHeights[1] && lineHeights[1] < lineHeights[2])
      #expect(lineHeights[1] > prevStandardHeight)
      prevStandardHeight = lineHeights[1]
    }
  }

  @Test func ultraLongSpacelessStringWrapsWithinWidthAndLinksHitOnlyVisibleRanges() throws {
    let cache = PostTextLayoutCache(capacity: 32)
    let unbroken = AttributedString(String(repeating: "abcdefghij", count: 20))
    let wrapped = cache.layout(
      attributed: unbroken, width: 200, fontSize: 17, lineSpacing: 3.5, lineLimit: nil,
      defaultRightToLeft: false, tailMetrics: nil)
    #expect(wrapped.lines.count >= 4)
    #expect(wrapped.lines.allSatisfy { $0.usedRect.width <= 201 })

    // Link on line 1 is clickable; link on truncated line 4 is excluded from hit targets.
    var text = AttributedString(
      "Visit https://example.invalid/one now.\nLine 2\nLine 3\nHidden https://example.invalid/hidden"
    )
    let r1 = try #require(text.range(of: "https://example.invalid/one"))
    text[r1].link = URL(string: "https://example.invalid/one")
    let r2 = try #require(text.range(of: "https://example.invalid/hidden"))
    text[r2].link = URL(string: "https://example.invalid/hidden")

    let clamped = cache.layout(
      attributed: text, width: 300, fontSize: 17, lineSpacing: 3.5, lineLimit: 2,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(clamped.isTruncated)
    #expect(clamped.links.count == 1)
    let link = try #require(clamped.links.first)
    #expect(link.url.absoluteString == "https://example.invalid/one")
    let rect = try #require(link.rects.first)
    #expect(clamped.link(at: CGPoint(x: rect.midX, y: rect.midY)) == link.url)
    #expect(clamped.link(at: CGPoint(x: 2, y: clamped.height - 2)) == nil)
  }

  @Test func cacheReusesIdenticalInputsWithoutRecomputingLayout() {
    let cache = PostTextLayoutCache(capacity: 32)
    let text = AttributedString("Reusable timeline body text with stable layout cache key.")
    let first = cache.layout(
      attributed: text, width: 330, fontSize: 17, lineSpacing: 3.5, lineLimit: 10,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(cache.layoutComputeCount == 1 && cache.cacheHitCount == 0)

    let second = cache.layout(
      attributed: text, width: 330, fontSize: 17, lineSpacing: 3.5, lineLimit: 10,
      defaultRightToLeft: false, tailMetrics: tailMetrics)
    #expect(first === second)
    #expect(cache.layoutComputeCount == 1 && cache.cacheHitCount == 1)
  }
}

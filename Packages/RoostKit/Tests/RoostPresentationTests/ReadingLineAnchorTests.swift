import CoreGraphics
import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

@MainActor struct ReadingLineAnchorTests {
  @Test(arguments: [false, true])
  func sameCharacterStaysAtItsBaselineAfterReflow(rtl: Bool) throws {
    let post = PostIdentity(postID: "long")
    let text = String(repeating: rtl ? "مرحبا بالعالم 🌍 读 " : "阅读 👨‍👩‍👦 with emoji 和标点。", count: 28)
    func layout(_ width: CGFloat, _ size: CGFloat, _ limit: Int? = nil) -> PostTextLayout {
      PostTextLayout(
        key: .init(
          plainText: text, runs: [], width: width, fontSize: size, lineSpacing: 3, lineLimit: limit,
          defaultRightToLeft: rtl, tailMetrics: nil))
    }
    let before = layout(240, 17)
    let old = before.lines[6]
    let line = try #require(
      ReadingLineAnchor.capture(post: post, text: text, lines: before.lines, top: old.rect.minY - 1)
    )
    #expect(line.character == old.charLocation)
    let after = layout(360, 23)
    let offset = try #require(line.offset(post: post, text: text, lines: after.lines))
    let hit = try #require(
      after.lines.first {
        $0.charLocation <= old.charLocation && old.charLocation < $0.charLocation + $0.charLength
      })
    #expect(abs(hit.baselineY - offset - line.baseline) < 0.5)
    #expect(line.offset(post: post, text: "edited", lines: after.lines) == nil)
    #expect(line.offset(post: post, text: text, lines: layout(220, 17, 2).lines) == nil)
    #expect(line.offset(post: .init(postID: "other"), text: text, lines: after.lines) == nil)
  }
}

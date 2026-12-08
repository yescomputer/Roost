import Foundation
import RoostText
import Testing

/// The caret queries look only at the text around the caret; they must answer as the whole-text
/// rules did.
struct ComposerQueryEquivalenceTests {
  private static func coveredByURL(_ text: String, start: Int, end: Int) -> Bool {
    let document = TextDocument(rawText: text, textRevision: "editor", indexUnit: .utf16)
    return TextRenderer.render(document).runs.contains {
      $0.kind == .url && $0.utf16Range.start <= start && $0.utf16Range.end >= end
    }
  }

  private static func referenceMention(_ text: String, caret: Int) -> String? {
    let raw = text as NSString
    let before = raw.substring(to: caret)
    guard
      let expression = try? NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}_])[@＠]([A-Za-z0-9_]{0,15})$"#),
      let match = expression.firstMatch(
        in: before, range: NSRange(location: 0, length: (before as NSString).length)),
      NSMaxRange(match.range) == caret,
      !coveredByURL(text, start: match.range.location, end: caret)
    else { return nil }
    return (before as NSString).substring(with: match.range(at: 1))
  }

  @Test func seededTextsGiveTheSameQueriesAsWholeTextRendering() {
    let alphabet = Array(
      "ab_Z09@＠#＃ :/.?=\nhttps://x.co/@é😀中\u{3000}\u{A0}-".map(String.init))
    var state: UInt64 = 0xC0FFEE
    func next(_ bound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % UInt64(bound))
    }
    var samples = [
      "see https://example.test/@reader", "https://example.test/a#tag", "x https://t.co/a @me",
      "@abc https://x.co/@d", "mail a@b.c", "#tag @user", "😀@abc",
    ]
    for _ in 0..<1_500 {
      samples.append((0..<next(40)).map { _ in alphabet[next(alphabet.count)] }.joined())
    }
    for text in samples {
      let length = text.utf16.count
      for caret in 0...length {
        let selection = TextOffsets(caret, caret)
        guard TextCoordinates.utf16(selection, in: text, unit: .utf16) != nil else { continue }
        let mention = ComposerText.mentionQuery(in: text, selection: selection)
        #expect(mention?.prefix == Self.referenceMention(text, caret: caret), "\(text) @\(caret)")
        if let hashtag = ComposerText.hashtagQuery(in: text, selection: selection) {
          #expect(
            !Self.coveredByURL(text, start: hashtag.range.start, end: caret), "\(text) #\(caret)")
        }
      }
    }
  }
}

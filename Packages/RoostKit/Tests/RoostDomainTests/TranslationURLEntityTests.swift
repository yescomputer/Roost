import Foundation
import RoostLinks
import RoostText
import Testing

@testable import RoostDomain

struct TranslationURLEntityTests {
  private static func reference(_ text: String, raw: String) -> [TextOffsets] {
    guard
      let expression = try? NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_/?#%=&+-])" + NSRegularExpression.escapedPattern(for: raw)
          + "(?![A-Za-z0-9_/?#%=&+-])")
    else { return [] }
    return expression.matches(in: text, range: NSRange(location: 0, length: text.utf16.count))
      .map { TextOffsets($0.range.location, NSMaxRange($0.range)) }
  }

  @Test func standaloneOccurrencesMatchTheBoundaryRule() {
    let raws = ["https://t.co/a", "aa", "t.co/x?", "😀b"]
    let pieces = [
      "https://t.co/a", "https://t.co/ab", "x", " ", "/", "?", "😀", "aa", "aaa", "-", "\n",
      "t.co/x?", "😀b", "b",
    ]
    var state: UInt64 = 42
    func next(_ bound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % UInt64(bound))
    }
    for _ in 0..<2_000 {
      let text = (0..<next(8)).map { _ in pieces[next(pieces.count)] }.joined()
      for raw in raws {
        let found = Translation.urlEntities(
          in: text, raw: raw, expanded: nil, display: nil, revision: "r"
        ).map(\.range)
        #expect(found == Self.reference(text, raw: raw), "\(text) / \(raw)")
      }
    }
  }

  @Test func canonicalPostURLsMatchTheParsedRoundTrip() {
    let cases: [(String, String?)] = [
      ("1790000000000000001", "reader"), ("1", nil), ("1", ""), ("12", "i"), ("12", "bad name"),
      ("12a", "reader"), ("", "reader"), ("12", "home"), ("12", "averyveryverylongname"),
    ]
    for (id, username) in cases {
      let built = LinkGrammar.canonicalPostURL(id: id, username: username)
      if let built {
        guard case .target(.post(let parsed, .none)) = LinkGrammar.parse(built) else {
          Issue.record("\(built) does not parse back")
          continue
        }
        #expect(parsed == id)
      }
    }
    #expect(
      LinkGrammar.canonicalPostURL(id: "1790000000000000001", username: "reader")?.absoluteString
        == "https://x.com/reader/status/1790000000000000001")
    #expect(
      LinkGrammar.canonicalPostURL(id: "12", username: "bad name")?.absoluteString
        == "https://x.com/i/status/12")
  }
}

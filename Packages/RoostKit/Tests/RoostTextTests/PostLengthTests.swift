import Testing

@testable import RoostText

/// X's counting rules (twitter-text configuration 3), checked against the examples X's own
/// counting library documents: Latin once, CJK and emoji twice, links as 23.
struct PostLengthTests {
  @Test func charactersCountByTheirWeight() {
    #expect(PostLength.weighted("") == 0)
    #expect(PostLength.weighted("Hello") == 5)
    #expect(PostLength.weighted("今日は") == 6)
    #expect(PostLength.weighted("你好 world") == 10)
    #expect(PostLength.weighted("Café") == 4)
    // An emoji, with or without a joined sequence, counts as two.
    #expect(PostLength.weighted("🙂") == 2)
    #expect(PostLength.weighted("👩‍💻") == 2)
    #expect(PostLength.weighted("❤️") == 2)
    // Punctuation in the light ranges (en dash, curly quotes) counts once.
    #expect(PostLength.weighted("a–b “c”") == 7)
  }

  @Test func linksCountAsTwentyThreeWhateverTheirLength() {
    #expect(PostLength.weighted("https://example.com") == 23)
    #expect(
      PostLength.weighted("See https://example.com/a/very/long/path/that/keeps/going?q=1 now")
        == 4 + 23 + 4)
    let manyLinks = (0..<200).map { "https://example.com/item/\($0)" }.joined(separator: " ")
    #expect(PostLength.weighted(manyLinks) == 200 * 23 + 199)
  }

  @Test func theLimitIsTwoHundredEightyCharacters() {
    #expect(PostLength.remaining(String(repeating: "a", count: 280)) == 0)
    #expect(PostLength.remaining(String(repeating: "a", count: 281)) == -1)
    #expect(PostLength.remaining(String(repeating: "字", count: 140)) == 0)
    #expect(PostLength.remaining(String(repeating: "字", count: 141)) == -2)
  }
}

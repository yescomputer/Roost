import Foundation
import RoostDomain
import Testing

struct KeywordMatcherTests {
  private func legacy(_ list: KeywordFilterList) throws -> FilterRuleSet {
    try FilterRuleSet.compile(
      list.keywords.enumerated().map { index, word in
        FilterRule(
          id: String(index), order: index,
          expression: FilterExpression(kind: .keyword, source: word, caseInsensitive: true))
      }
    ).get()
  }

  @Test func emptyListNeverMatchesAndLiteralKeywordsMatchAtBothBoundaries() throws {
    #expect(KeywordFilterList.empty.makeMatcher().isEmpty)
    #expect(!KeywordFilterList.empty.makeMatcher().matches("anything"))
    let list = try KeywordFilterList(text: ".*\n汉字\nend")
    let matcher = list.makeMatcher()
    let reference = try legacy(list)
    for text in [
      "", "anything", ".*", ".*tail", "head.*", "汉字tail", "head汉字", "END", "the end", "endless",
    ] {
      #expect(
        matcher.matches(text) == (reference.decision(FilterSubject(text: text)) != nil),
        "Text: \(text)")
    }
  }

  @Test func unicodeCaseFoldingAndNormalizationAgreeWithTheExistingEngine() throws {
    let words = [
      "K", "k", "\u{212A}", "ſ", "s", "S", "ς", "σ", "Σ", "ß", "ẞ", "SS",
      "İ", "ı", "i", "I", "\u{13A0}", "\u{AB70}", "\u{13F0}", "\u{13F8}",
      "é", "e\u{301}", "汉字", "中文关键词", "😀", "👩", "👩‍💻", "💻", "🧑🏽‍🚀", "🏽", "\u{200D}",
    ]
    let texts =
      words.flatMap { [$0, $0 + "尾部", "开头" + $0, "开头" + $0 + "尾部"] }
      + ["", "unrelated", "STRASSE", "i\u{307}", "👩💻", "🧑🚀", "\n汉字\n"]
    for word in words {
      let list = try KeywordFilterList(text: word)
      let matcher = list.makeMatcher()
      let reference = try legacy(list)
      for text in texts {
        #expect(
          matcher.matches(text) == (reference.decision(FilterSubject(text: text)) != nil),
          "Keyword: \(word); text: \(text)")
      }
    }
  }

  @Test func seededRandomListsAndTextsAgreeWithTheExistingEngine() throws {
    var random = Samples(state: 0x8A31_7449_10D2_62B5)
    for sample in 0..<96 {
      let words = (0..<(1 + random.next(16))).map { _ in random.string(1 + random.next(12)) }
      let list = try KeywordFilterList(text: words.joined(separator: "\n"))
      let matcher = list.makeMatcher()
      let reference = try legacy(list)
      let inserted = words[random.next(words.count)]
      let body = random.string(200)
      let texts = [
        body, random.string(32), inserted + body, body + inserted,
        body + inserted.uppercased() + body, body + inserted.decomposedStringWithCanonicalMapping,
      ]
      for (index, text) in texts.enumerated() {
        #expect(
          matcher.matches(text) == (reference.decision(FilterSubject(text: text)) != nil),
          "Seeded sample \(sample), text \(index)")
      }
    }
  }

  @Test func foldingIsIdempotentForEveryUnicodeScalar() {
    var checked = 0
    var mismatches: [UInt32] = []
    for value in UInt32(0)...0x10FFFF {
      guard let scalar = Unicode.Scalar(value) else { continue }
      checked += 1
      let folded = FilterCaseFolding.fold(scalar)
      if FilterCaseFolding.fold(folded) != folded { mismatches.append(value) }
    }
    #expect(checked == 1_112_064)
    #expect(mismatches.isEmpty)
  }

  private struct Samples {
    var state: UInt64
    private let alphabet = Array("aAzZKkKſsςσΣßẞİıiIᎠꭰᏰᏸée\u{301}中文汉字😀👩‍💻🧑🏽‍🚀.*".unicodeScalars)
    mutating func next(_ bound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 32) % UInt64(bound))
    }
    mutating func string(_ count: Int) -> String {
      var scalars = String.UnicodeScalarView()
      for _ in 0..<count { scalars.append(alphabet[next(alphabet.count)]) }
      return String(scalars)
    }
  }
}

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

  @Test func asciiFastFoldMatchesFilterCaseFolding() {
    for value in UInt32(0)..<0x80 {
      guard let scalar = Unicode.Scalar(value) else { continue }
      let expected = (value >= 0x41 && value <= 0x5A) ? (value + 32) : value
      #expect(FilterCaseFolding.fold(scalar).value == expected)
    }
  }

  @Test func prefixSuffixAndFailureChainOverlapsAgreeWithReference() throws {
    let cases: [([String], [String])] = [
      (
        ["a", "ab", "abc"],
        ["", "b", "bc", "a", "A", "ab", "xabc", "zzza"]
      ),
      (
        ["spam", "SPAM", "spammer", "spamming"],
        ["", "spa", "spax", "spam", "SPAM", "pre-spammer-post", "spaspam"]
      ),
      (
        ["ababac"],
        ["", "ababa", "abababax", "abababac", "ABABABAC", "ababababac", "ababc"]
      ),
      (
        ["bc", "abcd"],
        ["", "ab", "abx", "abcx", "xbc", "abcd", "ABCX", "aBc"]
      ),
      (
        ["b", "abc"],
        ["", "a", "ac", "axc", "abx", "xbx", "B", "abc"]
      ),
      (
        ["ababc", "babc", "abd", "cd"],
        ["", "abab", "abababx", "abababd", "abababc", "ababacd", "babx", "ABABABD", "abac"]
      ),
      (
        ["a", "ab", "bab", "bc", "bca", "c", "caa"],
        ["", "d", "dd", "b", "bb", "bc", "abccab", "caa", "xby", "xcy"]
      ),
      (
        ["he", "she", "his", "hers"],
        ["", "h", "sh", "shis", "ushers", "HERS", "shes", "this", "hi"]
      ),
      (
        ["aaaaab", "aaab", "aab", "baaa", "aba"],
        ["", "a", "aa", "aaaa", "aaaaac", "aaaaaab", "baac", "baaa", "abac", "aaba"]
      ),
    ]
    for (words, texts) in cases {
      let list = try KeywordFilterList(text: words.joined(separator: "\n"))
      let matcher = list.makeMatcher()
      let reference = try legacy(list)
      for text in texts {
        let expected = referenceMatches(list, in: text)
        #expect(
          expected == (reference.decision(FilterSubject(text: text)) != nil),
          "Reference mismatch for \(words) on \(text)")
        #expect(matcher.matches(text) == expected, "Keywords: \(words); text: \(text)")
      }
    }
  }

  @Test func asciiFastPathRespectsNFCCombiningMarksAndLiteralRegexMetacharacters() throws {
    let cases: [([String], [String])] = [
      (
        ["e"],
        ["", "x", "e", "E", "e\u{301}", "E\u{301}", "e\u{301}e", "ee\u{301}", "ae\u{301}"]
      ),
      (
        ["cafe"],
        [
          "", "caf", "cafe", "CAFE", "cafe\u{301}", "CAFE\u{301}", "cafe\u{301} cafe",
          "cafe cafe\u{301}", "cafe\u{301}x",
        ]
      ),
      (
        ["cafe", "tea"],
        [
          "", "cafe\u{301}", "tea\u{301}", "cafe\u{301} and tea", "cafe and tea\u{301}",
          "plain ascii text", "TEA",
        ]
      ),
      (
        ["café", "汉字"],
        [
          "", "cafe and plain ascii", "cafe\u{301}", "CAFE\u{301}", "prefix 汉字 suffix",
          "prefix 汉", "字",
        ]
      ),
      (
        ["\u{212A}", "ſ"],
        ["", "k", "K", "s", "S", "plain k text", "plain \u{212A} text", "plain ſ text", "no hit"]
      ),
      (
        [".*", "[a-z]+", "(foo|bar)", "^start$", "\\d{2,4}", "a?b*c+"],
        [
          "", "anything", "hello", "foo", "bar", "start", "1234", "ac",
          ".*", "[A-Z]+", "(FOO|bar)", "x^START$y", "\\D{2,4}", "A?B*C+",
        ]
      ),
    ]
    for (words, texts) in cases {
      let list = try KeywordFilterList(text: words.joined(separator: "\n"))
      let matcher = list.makeMatcher()
      let reference = try legacy(list)
      for text in texts {
        let expected = referenceMatches(list, in: text)
        #expect(
          expected == (reference.decision(FilterSubject(text: text)) != nil),
          "Reference mismatch for \(words) on \(text)")
        #expect(matcher.matches(text) == expected, "Keywords: \(words); text: \(text)")
      }
    }
  }

  @Test func upperBoundMaximumKeywordsAndScalarsAgreeWithReference() throws {
    // 1. 500 shared-prefix keywords mirroring the reported hot-bucket workload.
    let sponsoredWords = (0..<KeywordFilterList.maximumKeywords).map { "sponsored\($0)tag" }
    let sponsoredList = try KeywordFilterList(text: sponsoredWords.joined(separator: "\n"))
    #expect(sponsoredList.keywords.count == KeywordFilterList.maximumKeywords)
    let sponsoredMatcher = sponsoredList.makeMatcher()
    let normalEnglish =
      "Some simple sentences share starting symbols smoothly so scanners see several similar "
      + "strings spread steadily across standard social status streams without signaling "
      + "suspicious matches since such snippets stay strictly separate from synthetic tags."
    let sponsoredTexts = [
      "",
      normalEnglish,
      String(repeating: "sponsored", count: 32),
      "sponsored500tag sponsored0ta sponsored499ta",
      "sponsored0ta\u{301}g",
      "sponsored0tag",
      "prefix SPONSORED250TAG suffix",
      "sponsoredsponsored499tag",
      "前缀 sponsored123tag 后缀",
    ]
    for text in sponsoredTexts {
      #expect(
        sponsoredMatcher.matches(text) == referenceMatches(sponsoredList, in: text),
        "Sponsored upper bound mismatch on: \(text)")
    }

    // 2. 500 maximum-length (128-scalar) keywords sharing a 124-scalar prefix.
    let sharedPrefix = String(repeating: "a", count: KeywordFilterList.maximumKeywordScalars - 4)
    let sharedLongWords = (0..<KeywordFilterList.maximumKeywords).map { index in
      sharedPrefix
        + "\(index / 1000)\((index / 100) % 10)\((index / 10) % 10)\(index % 10)"
    }
    let sharedLongList = try KeywordFilterList(text: sharedLongWords.joined(separator: "\n"))
    #expect(sharedLongList.keywords.count == KeywordFilterList.maximumKeywords)
    #expect(
      sharedLongList.keywords.allSatisfy {
        $0.unicodeScalars.count == KeywordFilterList.maximumKeywordScalars
      })
    let sharedLongMatcher = sharedLongList.makeMatcher()
    let sharedLongTexts = [
      "",
      sharedPrefix,
      sharedPrefix + "049",
      sharedPrefix + "0500",
      sharedPrefix + "0000",
      "head " + sharedPrefix.uppercased() + "0250 tail",
      String(repeating: "a", count: 200) + "0499",
      "中文" + sharedPrefix + "0499",
    ]
    for text in sharedLongTexts {
      #expect(
        sharedLongMatcher.matches(text) == referenceMatches(sharedLongList, in: text),
        "Shared-prefix 500x128 mismatch")
    }

    // 3. 500 maximum-length (128-scalar) keywords with disjoint suffixes (~63k trie states).
    let longTail = String(repeating: "x", count: KeywordFilterList.maximumKeywordScalars - 3)
    let wideLongWords = (0..<KeywordFilterList.maximumKeywords).map { index in
      "\(index % 10)\((index / 10) % 10)\((index / 100) % 10)" + longTail
    }
    let wideLongList = try KeywordFilterList(text: wideLongWords.joined(separator: "\n"))
    #expect(wideLongList.keywords.count == KeywordFilterList.maximumKeywords)
    let wideLongMatcher = wideLongList.makeMatcher()
    let wideLongTexts = [
      "",
      "000" + String(repeating: "x", count: KeywordFilterList.maximumKeywordScalars - 4),
      "005" + longTail,
      "000" + longTail,
      "prefix 994" + longTail.uppercased() + " suffix",
      "前缀 520" + longTail + " 后缀",
    ]
    for text in wideLongTexts {
      #expect(
        wideLongMatcher.matches(text) == referenceMatches(wideLongList, in: text),
        "Wide 500x128 mismatch")
    }

    // 4. 500 CJK keywords exercising the non-ASCII root table and pure-ASCII fast reject.
    let cjkWords = (0..<KeywordFilterList.maximumKeywords).map { "广告\($0)标签" }
    let cjkList = try KeywordFilterList(text: cjkWords.joined(separator: "\n"))
    #expect(cjkList.keywords.count == KeywordFilterList.maximumKeywords)
    let cjkMatcher = cjkList.makeMatcher()
    let cjkTexts = [
      "",
      normalEnglish,
      String(repeating: "广告", count: 40),
      "广告500标签 广告0标 广告499标",
      "这是一条广告0标签内容",
      "前缀 广告499标签 后缀",
      "广告广告250标签",
    ]
    for text in cjkTexts {
      #expect(
        cjkMatcher.matches(text) == referenceMatches(cjkList, in: text),
        "CJK 500 mismatch on: \(text)")
    }
  }

  private func referenceMatches(_ list: KeywordFilterList, in text: String) -> Bool {
    let haystack = text.precomposedStringWithCanonicalMapping.unicodeScalars.map {
      FilterCaseFolding.fold($0).value
    }
    for keyword in list.keywords {
      let needle = keyword.precomposedStringWithCanonicalMapping.unicodeScalars.map {
        FilterCaseFolding.fold($0).value
      }
      guard !needle.isEmpty, needle.count <= haystack.count else { continue }
      for start in 0...(haystack.count - needle.count) {
        if haystack[start..<(start + needle.count)].elementsEqual(needle) {
          return true
        }
      }
    }
    return false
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

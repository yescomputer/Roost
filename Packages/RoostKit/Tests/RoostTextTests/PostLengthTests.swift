import Foundation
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

  @Test func matchesOracleAcrossScriptsNormalizationAndComplexClusters() throws {
    let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    var cases: [String] = [
      "",
      "plain ascii 0123456789 #*!?",
      "\r",
      "\n",
      "\r\n",
      "line1\r\nline2\r\n",
      "Cafe\u{0301}",
      "か\u{3099}き\u{309A}",
      "x\u{0301}y\u{0308}",
      "\u{037E}",
      "\u{F900}\u{4E00}\u{9FFF}",
      "\u{1100}\u{1161}\u{11A8}",
      "中字\u{0301}文",
      "字\u{E0100}a",
      "汉字\r\nABC\r\n日本語、全角！０１２３",
      "Привет Αθήνα مرحبا שלום สวัสดี გამარჯობა 가나다",
      "क्ष\u{094D}त्र",
      "❤",
      "❤️",
      "1️⃣",
      "1\u{20E3}",
      "#️⃣",
      "*️⃣",
      "©",
      "©️",
      "👍🏽",
      "🏳️‍🌈",
      "👨‍👩‍👧‍👦",
      "🇺🇸🇯🇵",
      "a\u{FE0F}",
      "a\u{200D}b",
      "\u{200D}",
      "\u{FE0F}",
    ]

    let boundaryValues: [UInt32] = [
      0, 127, 128, 4351, 4352, 8191, 8192, 8205, 8206, 8207, 8208, 8223, 8224, 8241, 8242, 8247,
      8248,
    ]
    for value in boundaryValues {
      guard let scalar = Unicode.Scalar(value) else { continue }
      let piece = String(scalar)
      cases.append(piece)
      cases.append("a\(piece)中\(piece)\u{0301}")
    }

    for sample in cases {
      let expected = oracleWeighted(sample, detector: detector)
      #expect(PostLength.weighted(sample) == expected)
      #expect(PostLength.remaining(sample) == PostLength.limit - expected)
    }
  }

  @Test func matchesOracleAcrossLinksAndUnicodeBoundaries() throws {
    let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let cases: [String] = [
      "example.com",
      "check example.com/mac now",
      "mail user@example.com.",
      "https://example.com\r\nnext",
      "a\r\nhttps://example.com\r\nb",
      "https://例え.jp/路径?q=你好",
      "看https://example.com，谢谢！",
      "（https://example.com）与user@example.org。",
      "https://example.com\u{0301}",
      "中\u{0301}👩‍💻#user@example.net\u{0301}",
      "か\u{200D}，https://example.com/p\u{200D}",
      "prefix https://example.com\u{0301} and https://valid.example/ok",
      "字\u{0301}https://example.com\u{0301} middle https://a.co",
      "👨‍👩‍👧‍👦https://example.com🙂",
      "🇺🇸 https://example.com 👩‍💻 https://example.org/path#frag",
      "https://a.co https://b.co\r\nhttps://c.co",
      "Part1-你好 https://sub-domain.example.com/a-b 今日は 안녕하세요",
      "コーヒー.jp と 한글-테스트.kr の確認",
      "か\u{3099}https://例え.jp/テスト-1\u{3099}",
      "가\u{11A8} https://example.com/p-1 힣",
    ]

    for sample in cases {
      let expected = oracleWeighted(sample, detector: detector)
      #expect(PostLength.weighted(sample) == expected)
    }
  }

  @Test func matchesOracleOnDeterministicSyntheticInputs() throws {
    let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let tokens = [
      "a", "Z", "0", "#", "*", " ", "\r", "\n", "\r\n",
      "一", "中", "字", "鿿", "か", "、", "，", "！",
      "\u{0301}", "\u{FE0F}", "\u{200D}", "❤", "🙂", "👩‍💻", "1️⃣",
      "https://example.com/p", "example.org", "user@example.net", "https://例え.jp/路径",
    ]
    var state: UInt64 = 0x5EED_CAFE_1234_5678
    func nextInt(_ upperBound: Int) -> Int {
      state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
      return Int((state >> 33) % UInt64(upperBound))
    }

    for count in [1, 2, 5, 16, 48, 128] {
      for _ in 0..<4 {
        var sample = ""
        for _ in 0..<count {
          sample += tokens[nextInt(tokens.count)]
        }
        #expect(PostLength.weighted(sample) == oracleWeighted(sample, detector: detector))
      }
    }
  }

  @Test func plainTextFastPathMatchesOracleForEligiblePlainText() throws {
    let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let cases: [String] = [
      "a",
      "z",
      "A",
      "Z",
      "0",
      "9",
      "-",
      " ",
      "\t",
      "\n",
      "\r",
      "\r\n",
      "a-b",
      "\u{3041}",
      "\u{3096}",
      "\u{30A1}",
      "\u{30FA}",
      "\u{30FC}",
      "\u{4E00}",
      "\u{9FFF}",
      "\u{AC00}",
      "\u{D7A3}",
      "中",
      "你好世界",
      "今日は",
      "あいうえおがぎぐげごぱぴぷぺぽゔゕゖ",
      "カタカナコーヒーユーザーヴヵヶヷヸヹヺ",
      "안녕하세요 한글 테스트 가나다힣",
      "今天 天气\t很好\n明天\r\n继续",
      "Hello world 2026",
      "你好 world 2026\n测试 ABC 123\r\n结束",
      "Part1-你好世界",
      "Part25-" + String(repeating: "字", count: 140),
      "Part1-你好 今日は コーヒー 안녕하세요 2026\r\nPart2-テスト 한글",
      "一aZ0 \t\r\n鿿",
      "一aZ0- \t\r\nぁゖァヺー가힣鿿",
      "0123456789 2025550101 2025550102",
      "2026-04-01 800-555-0199 03-1234-5678",
      "http https www ftp mailto tel localhost com org net cn jp",
      "www example com https example org user example net",
      "https-example-com www-example-org user-example-net xn--bcher-kva",
      "中文 中国 2026年4月1日",
      "UA123 1Z999AA10123456784",
      String(repeating: "字", count: 140),
      String(repeating: "a", count: 280),
    ]

    for sample in cases {
      let expected = oracleWeighted(sample, detector: detector)
      #expect(PostLength.plainTextWeight(of: sample) == expected)
      #expect(PostLength.weighted(sample) == expected)
    }
  }

  @Test func plainTextFastPathFallsBackAndMatchesOracleAtBoundaries() throws {
    let detector = try NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    let cases: [String] = [
      "https://example.com",
      "http://localhost",
      "roost://post/123",
      "mailto:user@example.com",
      "tel:123456",
      "custom:value",
      "example.com",
      "apple.com/mac",
      "user@example.com",
      "中文.中国",
      "例え.jp",
      "看中文.中国吧",
      "看example.com吧",
      "联系user@例え.jp谢谢",
      "https://例え.jp/路径",
      "你好，世界",
      "你好。",
      "中文。中国",
      "中文．com",
      "中文：测试",
      "中文／测试",
      "用户＠example.com",
      "a.b",
      "a:b",
      "a/b",
      "a@b",
      "a_b",
      "a?b",
      "a#b",
      "sub-domain.example.com",
      "https://sub-domain.example.com/a-b",
      "https://例え-テスト.jp/パス-1",
      "https://한글-도메인.kr/경로-1",
      "Part1-你好 https://example.com/a-b 今日は 안녕하세요",
      "コーヒー.jp",
      "한글.kr",
      "user-name@example.com",
      "全角！０１２３ＡＢＣ",
      "a\u{0000}b",
      "\u{0008}",
      "\u{000B}",
      "\u{000C}",
      "\u{000E}",
      "\u{001F}",
      "\u{0021}",
      "\u{002C}",
      "\u{002E}",
      "\u{002F}",
      "\u{003A}",
      "\u{0040}",
      "\u{005B}",
      "\u{0060}",
      "\u{007B}",
      "\u{007F}",
      "你好\u{00A0}世界",
      "a\u{2010}b",
      "a\u{2013}b",
      "你好\u{200B}世界",
      "你好\u{3000}世界",
      "\u{3040}",
      "\u{3097}",
      "か\u{3099}",
      "は\u{309A}",
      "\u{309B}",
      "\u{309C}",
      "\u{309D}",
      "\u{309E}",
      "\u{309F}",
      "\u{30A0}",
      "\u{30FB}",
      "\u{30FD}",
      "\u{30FE}",
      "\u{30FF}",
      "\u{3400}",
      "\u{4DFF}",
      "\u{A000}",
      "\u{ABFF}",
      "\u{D7A4}",
      "\u{1100}\u{1161}",
      "\u{AC00}\u{11A8}",
      "ㄱㄴㄷㅏㅓㅗ",
      "\u{A960}",
      "\u{D7B0}",
      "\u{F900}",
      "ｶﾀｶﾅ",
      "ｶ\u{FF9E}",
      "ﾊ\u{FF9F}",
      "\u{FF70}",
      "example\u{FF61}com",
      "ｶﾀｶﾅ\u{FF61}jp",
      "字\u{0301}",
      "1\u{FE0F}\u{20E3}",
      "a\u{200D}b",
      "Café",
    ]

    for sample in cases {
      let expected = oracleWeighted(sample, detector: detector)
      #expect(PostLength.plainTextWeight(of: sample) == nil)
      #expect(PostLength.weighted(sample) == expected)
    }
  }

  private func oracleWeighted(_ text: String, detector: NSDataDetector) -> Int {
    let scale = 100
    let defaultWeight = 200
    let linkLength = 23
    let lightRanges: [ClosedRange<UInt32>] = [
      0...4351, 8192...8205, 8208...8223, 8242...8247,
    ]
    let normalized = text.precomposedStringWithCanonicalMapping
    let links =
      detector.matches(in: normalized, range: NSRange(normalized.startIndex..., in: normalized))
      .compactMap { Range($0.range, in: normalized) }
      .sorted { $0.lowerBound < $1.lowerBound }
    var total = links.count * linkLength * scale
    var index = normalized.startIndex
    var linkCursor = 0
    while index < normalized.endIndex {
      while linkCursor < links.count, links[linkCursor].upperBound <= index {
        linkCursor += 1
      }
      if linkCursor < links.count, links[linkCursor].contains(index) {
        index = links[linkCursor].upperBound
        linkCursor += 1
        continue
      }
      let next = normalized.index(after: index)
      let cluster = normalized[index..<next]
      let isEmoji: Bool
      if let first = cluster.unicodeScalars.first {
        if first.properties.isEmojiPresentation {
          isEmoji = true
        } else {
          isEmoji =
            first.properties.isEmoji
            && cluster.unicodeScalars.contains { $0.value == 0xFE0F || $0.value == 0x200D }
        }
      } else {
        isEmoji = false
      }
      if isEmoji {
        total += defaultWeight
      } else {
        for scalar in cluster.unicodeScalars {
          total += lightRanges.contains { $0.contains(scalar.value) } ? scale : defaultWeight
        }
      }
      index = next
    }
    return (total + scale - 1) / scale
  }
}

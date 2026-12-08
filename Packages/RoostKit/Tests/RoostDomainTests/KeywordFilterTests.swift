import Foundation
import RoostDomain
import Testing

struct KeywordFilterTests {
  @Test func linesAreTrimmedNormalizedAndDeduplicatedInFirstOccurrenceOrder() throws {
    let list = try KeywordFilterList(text: "  剧透  \r\n\n CAFÉ\ncafe\u{301}\n\t广告\t\n剧透\n.*\n")
    #expect(list.keywords == ["剧透", "CAFÉ", "广告", ".*"])
    #expect(list.text == "剧透\nCAFÉ\n广告\n.*")
    #expect(try KeywordFilterList(text: " \n\t").keywords.isEmpty)
    let matcher = list.makeMatcher()
    #expect(matcher.matches("这段有剧透"))
    #expect(matcher.matches("a cafe\u{301}"))
    #expect(matcher.matches("literal .* here"))
    #expect(!matcher.matches("ordinary text"))
    #expect(!matcher.matches("anything"))
  }

  @Test func limitsRejectTheWholeEditAndAllowTheirExactBoundaries() throws {
    let words = (0..<500).map { "keyword-\($0)" }
    #expect(try KeywordFilterList(text: words.joined(separator: "\n")).keywords.count == 500)
    #expect(throws: KeywordFilterValidationError.tooManyKeywords(limit: 500)) {
      try KeywordFilterList(text: (words + ["extra"]).joined(separator: "\n"))
    }
    #expect(try KeywordFilterList(text: String(repeating: "中", count: 128)).keywords.count == 1)
    #expect(throws: KeywordFilterValidationError.keywordTooLong(line: 3, limit: 128)) {
      try KeywordFilterList(text: "fine\n\n" + String(repeating: "中", count: 129))
    }
    #expect(
      try KeywordFilterList(text: Array(repeating: "same", count: 501).joined(separator: "\n"))
        .keywords == ["same"])
  }
}

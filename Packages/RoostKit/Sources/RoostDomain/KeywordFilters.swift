import Foundation

public enum KeywordFilterScope: String, Sendable, CaseIterable, Codable {
  case feed, replies

  public static let sourcePrefix = "keywords:"

  /// Reserved rows use a format the original global-rule reader refuses to read or mutate.
  public var sourceID: String { Self.sourcePrefix + rawValue }
}

public enum KeywordFilterValidationError: Error, Sendable, Equatable {
  case tooManyKeywords(limit: Int)
  /// Line numbers refer to the original editor text, including blank lines.
  case keywordTooLong(line: Int, limit: Int)
}

/// A bounded, canonical list with the same literal semantics as FilterExpression keywords.
public struct KeywordFilterList: Sendable, Equatable, Codable {
  public static let maximumKeywords = 500
  public static let maximumKeywordScalars = 128
  public static let empty = KeywordFilterList(keywords: [])
  public let keywords: [String]
  public var text: String { keywords.joined(separator: "\n") }

  private init(keywords: [String]) { self.keywords = keywords }

  public init(text: String) throws(KeywordFilterValidationError) {
    var words: [String] = []
    var seen: Set<String> = []
    // Enumerating Characters keeps CRLF as one newline and accepts Unicode line separators.
    for (index, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .enumerated()
    {
      let word = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
        .precomposedStringWithCanonicalMapping
      guard !word.isEmpty else { continue }
      guard word.unicodeScalars.count <= Self.maximumKeywordScalars else {
        throw .keywordTooLong(line: index + 1, limit: Self.maximumKeywordScalars)
      }
      let key = String(String.UnicodeScalarView(word.unicodeScalars.map(FilterCaseFolding.fold)))
      guard seen.insert(key).inserted else { continue }
      guard words.count < Self.maximumKeywords else {
        throw .tooManyKeywords(limit: Self.maximumKeywords)
      }
      words.append(word)
    }
    self.init(keywords: words)
  }

  private enum CodingKeys: CodingKey { case keywords }
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let words = try container.decode([String].self, forKey: .keywords)
    let parsed = try Self(text: words.joined(separator: "\n"))
    guard parsed.keywords == words else {
      throw DecodingError.dataCorruptedError(
        forKey: .keywords, in: container, debugDescription: "Noncanonical keyword list")
    }
    self = parsed
  }

  /// Build once when a scope is loaded or saved; pages reuse the immutable matcher.
  public func makeMatcher() -> KeywordMatcher { KeywordMatcher(keywords: keywords) }
}

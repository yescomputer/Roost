import Foundation
import RoostUI
import Testing

struct AdvancedSearchInputTests {
  enum Field: CaseIterable, Sendable {
    case term, exact, any, excluded, hashtags, from, to, mention, language, replies, faves,
      retweets, since, until
  }
  enum Input: CaseIterable, Sendable {
    case normal, empty, quote, backslash, parentheses, or, minus, colonOperator, combinedInjection,
      unicodeNewline, boundaryInvalid
  }
  @Test(arguments: Field.allCases, Input.allCases)
  func allFormFieldsRejectOrContainLiteralInput(_ field: Field, _ input: Input) throws {
    let words = [Field.term, .exact, .any, .excluded].contains(field)
    let account = [Field.from, .to, .mention].contains(field)
    let value: String
    switch input {
    case .normal:
      value =
        field == .language
        ? "en"
        : [Field.since, .until].contains(field)
          ? "2024-02-29"
          : [Field.replies, .faves, .retweets].contains(field) ? "2" : "coffee"
    case .empty: value = ""
    case .quote: value = "a\"b"
    case .backslash: value = "a\\b"
    case .parentheses: value = "(foo)"
    case .or: value = "OR"
    case .minus: value = "-foo"
    case .colonOperator: value = "from:x"
    case .combinedInjection: value = "foo) OR from:x"
    case .unicodeNewline: value = "中文\nfrom:x"
    case .boundaryInvalid:
      value =
        words
        ? String(repeating: "x", count: 4097)
        : account ? String(repeating: "a", count: 16) : "invalid!"
    }
    var form = SearchRefinement(term: field == .term ? "" : "base")
    switch field {
    case .term: form.term = value
    case .exact: form.exactPhrase = value
    case .any: form.anyWords = value
    case .excluded: form.excludedWords = value
    case .hashtags: form.hashtags = value
    case .from: form.author = value
    case .to: form.recipient = value
    case .mention: form.mentioning = value
    case .language: form.languageCode = value
    case .replies: form.minimumReplies = value
    case .faves: form.minimumLikes = value
    case .retweets: form.minimumReposts = value
    case .since: form.sinceInput = value
    case .until: form.untilInput = value
    }
    let accepted =
      input == .normal || (input == .empty && field != .term)
      || (words
        && [Input.parentheses, .or, .minus, .colonOperator, .combinedInjection].contains(input))
      || (words && field != .exact && input == .unicodeNewline)
      || ((account || field == .hashtags) && input == .or)
    if !accepted {
      #expect(throws: (any Error).self) { try form.query(availableLanguages: ["en"]) }
      return
    }
    let query = try form.query(availableLanguages: ["en"])
    let ast = try parse(query)
    #expect(ast.depth == 0)
    if words && input != .normal && input != .empty {
      // Inspect only unquoted syntax. Injected operators must never enter this AST.
      #expect(!ast.unquoted.contains("from:x"))
      #expect(!ast.unquoted.contains("-foo"))
      let generatedORs =
        field == .any ? (input == .combinedInjection ? 2 : input == .unicodeNewline ? 1 : 0) : 0
      #expect(ast.unquoted.filter { $0 == "OR" }.count == generatedORs)
    }
    if account && input == .or {
      #expect(query.contains(field == .from ? "(from:OR)" : field == .to ? "(to:OR)" : "(@OR)"))
    }
    if field == .hashtags && input == .or { #expect(query.contains("(#OR)")) }
    #expect(!query.contains("\\"))
  }
  private func parse(_ query: String) throws -> (unquoted: [String], depth: Int) {
    var quoted = false
    var depth = 0
    var token = ""
    var tokens: [String] = []
    for char in query {
      if char == "\"" {
        if !token.isEmpty {
          tokens.append(token)
          token = ""
        }
        quoted.toggle()
        continue
      }
      if quoted { continue }
      if char == "(" {
        depth += 1
      } else if char == ")" {
        depth -= 1
        #expect(depth >= 0)
      }
      if char.isWhitespace || char == "(" || char == ")" {
        if !token.isEmpty {
          tokens.append(token)
          token = ""
        }
      } else {
        token.append(char)
      }
    }
    if !token.isEmpty { tokens.append(token) }
    #expect(!quoted)
    return (tokens, depth)
  }
}

import Foundation
import Testing

@testable import RoostDomain

/// A second implementation of the portable subset: a backtracking matcher over Unicode scalars
/// that reads the tree directly. Only the folding definition is shared with the ICU path.
private struct ReferenceMatcher {
  let text: [Unicode.Scalar]
  let caseInsensitive: Bool

  func matchesAnywhere(_ tree: FilterRegex) -> Bool {
    (0...text.count).contains { start in match(tree, start) { _ in true } }
  }

  private func same(_ lhs: Unicode.Scalar, _ rhs: Unicode.Scalar) -> Bool {
    caseInsensitive
      ? FilterCaseFolding.fold(lhs) == FilterCaseFolding.fold(rhs) : lhs == rhs
  }

  private func member(_ scalar: Unicode.Scalar, _ set: FilterScalarSet) -> Bool {
    let candidates = caseInsensitive ? FilterCaseFolding.equivalents(of: scalar) : [scalar.value]
    return candidates.contains { set.containsExactly($0) } != set.negated
  }

  private func match(_ tree: FilterRegex, _ i: Int, _ next: (Int) -> Bool) -> Bool {
    switch tree {
    case .scalar(let scalar): return i < text.count && same(text[i], scalar) && next(i + 1)
    case .any:
      return i < text.count && !FilterScalarSet.lineTerminators.contains(text[i].value)
        && next(i + 1)
    case .set(let set): return i < text.count && member(text[i], set) && next(i + 1)
    case .start: return i == 0 && next(i)
    case .end: return i == text.count && next(i)
    case .sequence(let items):
      func run(_ index: Int, _ position: Int) -> Bool {
        index == items.count
          ? next(position) : match(items[index], position) { run(index + 1, $0) }
      }
      return run(0, i)
    case .choice(let options): return options.contains { match($0, i, next) }
    case .repeating(let child, let minimum, let maximum):
      func repeatFrom(_ count: Int, _ position: Int) -> Bool {
        if count >= minimum, next(position) { return true }
        if let maximum, count >= maximum { return false }
        return match(child, position) { end in
          // A repetition that consumed nothing cannot make progress.
          end > position || count < minimum ? repeatFrom(count + 1, end) : false
        }
      }
      return repeatFrom(0, i)
    }
  }
}

struct FilterRuleTests {
  private func pattern(_ source: String, caseInsensitive: Bool = true)
    throws(FilterRuleRejection) -> FilterPattern
  {
    try FilterPattern(
      FilterExpression(kind: .pattern, source: source, caseInsensitive: caseInsensitive))
  }

  private func rejection(_ source: String) -> FilterRuleRejection? {
    do {
      _ = try pattern(source)
      return nil
    } catch { return error }
  }

  @Test func test_TEXT_10_icuAndTheReferenceMatcherAgreeOnTheSourceCorpus() throws {
    let patterns: [(String, Bool)] = [
      ("k", true), ("s", true), ("K", false), ("[a-z]+", true), ("[^k]", true), ("ss", true),
      ("ß", true), ("[ß]", true), ("σ", true), ("Σ", false), ("^.$", true), ("a.b", true),
      ("a\\nb", false), ("^a", true), ("b$", true), ("(foo|bar)baz", true), ("colou?r", true),
      ("x{2,3}", false), ("x{2}y", false), ("[^abc]", false), ("\\d+", true), ("\\w+", true),
      ("\\W", true), ("\\s", false), ("😀", false), ("^😀$", false), ("x.y", false),
      ("\\u00e9", true), ("é", true), ("[α-ω]", true), ("(?:ab)+c", true), ("a[\\-b]c", false),
      ("\\.", false), ("[\\d_]+x", true), ("[^\\s]+", false), ("a*?b", true),
    ]
    let texts = [
      "", "k", "K", "\u{212A}", "s", "S", "\u{017F}", "ß", "ẞ", "SS", "ss", "Σ", "σ", "ς",
      "a\nb", "a\rb", "a\u{2028}b", "a\u{0085}b", "a\tb", "a b", "😀", "x😀y", "😀😁",
      "colour", "color", "COLOR", "x", "xx", "xxx", "xxy", "foobaz", "BARBAZ", "e\u{0301}",
      "É", "ΑΒΓ", "ababc", "a-c", "abc", "12_x", "   ", "b", "a", "A.b", "\u{212A}elvin",
    ]
    var compared = 0
    for (source, caseInsensitive) in patterns {
      let compiled = try pattern(source, caseInsensitive: caseInsensitive)
      for text in texts {
        let normalized = text.precomposedStringWithCanonicalMapping
        let reference = ReferenceMatcher(
          text: Array(normalized.unicodeScalars), caseInsensitive: caseInsensitive
        ).matchesAnywhere(compiled.tree)
        #expect(
          compiled.matches(text) == reference,
          "\(source) / \(caseInsensitive) on \(text.unicodeScalars.map { $0.value })")
        compared += 1
      }
    }
    #expect(compared == patterns.count * texts.count)
  }

  /// The example shown under the pattern field must behave as it says.
  @Test func theEditorsPatternExampleMatchesBothSpellings() throws {
    let example = try pattern("colou?r")
    #expect(example.matches("A color photo"))
    #expect(example.matches("Colour film"))
    #expect(!example.matches("colr"))
  }

  @Test func caseFoldingIsSingleScalarAndLineTerminatorsAreExplicit() throws {
    // K KELVIN SIGN and LONG S fold into ASCII; sharp s never matches "ss" as ICU's own
    // ignore-case mode would allow.
    #expect(try pattern("k").matches("\u{212A}"))
    #expect(try pattern("S").matches("\u{017F}"))
    #expect(try !pattern("ss").matches("ß"))
    #expect(try !pattern("ß").matches("ss"))
    #expect(try pattern("ß").matches("ẞ"))
    #expect(try pattern("σ").matches("ς"))
    #expect(try !pattern("k", caseInsensitive: false).matches("K"))
    for terminator in ["\n", "\r", "\u{85}", "\u{2028}", "\u{2029}"] {
      #expect(try !pattern("a.b").matches("a" + terminator + "b"))
    }
    #expect(try pattern("a.b").matches("a\u{0B}b"))
    // A supplementary scalar is one `.`, never two UTF-16 halves.
    #expect(try pattern("^.$").matches("😀"))
    #expect(try !pattern("^..$").matches("😀"))
    // `$` ends the text; it does not also match before a final newline.
    #expect(try !pattern("a$").matches("a\n"))
    // Literals and text are both compared in NFC.
    #expect(try pattern("é").matches("e\u{0301}"))
    #expect(try !pattern("ss").icuPattern.contains("(?i)"))
  }

  @Test func test_TEXT_10_constructsWithoutAPortableMeaningAreRefusedWithAReason() {
    let refused: [(String, FilterRuleRejection)] = [
      ("(?i)abc", .unsupported(construct: "group option", offset: 0)),
      ("a(?=b)", .unsupported(construct: "group option", offset: 1)),
      ("\\bword", .unsupported(construct: "\\b", offset: 0)),
      ("(a)\\1", .unsupported(construct: "backreference", offset: 3)),
      ("\\p{L}", .unsupported(construct: "\\p", offset: 0)),
      ("[[:alpha:]]", .unsupported(construct: "nested class", offset: 1)),
      ("[a&&b]", .unsupported(construct: "class intersection", offset: 2)),
      ("a*+", .unsupported(construct: "possessive quantifier", offset: 2)),
      ("[]a]", .unsupported(construct: "empty or leading ] class", offset: 0)),
      ("x{", .unsupported(construct: "literal brace", offset: 1)),
      ("\\ud83d", .unsupported(construct: "surrogate escape", offset: 0)),
      ("(a+)+b", .tooComplex),
      ("x{1,1000}", .tooComplex),
      ("a**", .invalidSyntax(offset: 2)),
      ("(ab", .invalidSyntax(offset: 3)),
      ("[z-a]", .invalidSyntax(offset: 3)),
    ]
    for (source, reason) in refused {
      #expect(rejection(source) == reason, "\(source)")
    }
    #expect(rejection(String(repeating: "a", count: 513)) == .tooComplex)
  }

  @Test func test_TEXT_11_rulesThatMatchEmptyTextNeverReplaceTheActiveSet() throws {
    for source in [".*", "a*", "^$", "(|a)", "x?", "(?:a|b?)", "^"] {
      #expect(rejection(source) == .matchesEmptyText, "\(source)")
    }
    #expect(throws: FilterRuleRejection.empty) {
      _ = try FilterPattern(FilterExpression(kind: .keyword, source: "  \n "))
    }
    let spoiler = FilterRule(
      id: "spoiler", order: 0, expression: FilterExpression(kind: .keyword, source: "spoiler"))
    let subject = FilterSubject(text: "Big SPOILER ahead")
    #expect(try FilterRuleSet.compile([spoiler]).get().decision(subject)?.rule.id == "spoiler")
    // One invalid rule rejects the whole proposal.
    let everything = FilterRule(
      id: "everything", order: 1, expression: FilterExpression(kind: .pattern, source: ".*"))
    let ok = FilterRule(
      id: "ok", order: 2, expression: FilterExpression(kind: .keyword, source: "other"))
    guard case .failure(let rejected) = FilterRuleSet.compile([spoiler, everything, ok]) else {
      Issue.record("A rule matching empty text was accepted")
      return
    }
    #expect(
      rejected.reports
        == [
          FilterRuleRejectionReport(source: "local", rule: "everything", reason: .matchesEmptyText)
        ])
    // Duplicate identities inside one source are rejected, not silently merged.
    guard case .failure(let duplicated) = FilterRuleSet.compile([spoiler, spoiler]) else {
      Issue.record("Duplicate rules were merged")
      return
    }
    #expect(duplicated.reports.first?.reason == .duplicateIdentity)
  }

  @Test func test_SETTINGS_07_shuffledLoadOrderGivesTheSameDecisionAndReasons() throws {
    let listA = FilterRuleSource(id: "list-a", ordinal: 2)
    let listB = FilterRuleSource(id: "list-b", ordinal: 2)
    let rules = [
      FilterRule(
        id: "local-warn", order: 0, priority: 0,
        expression: FilterExpression(kind: .keyword, source: "launch"), action: .warn),
      FilterRule(
        id: "a-1", source: listA, order: 1, priority: 5,
        expression: FilterExpression(kind: .pattern, source: "laun?ch"), fields: .all),
      FilterRule(
        id: "a-0", source: listA, order: 0, priority: 5,
        expression: FilterExpression(kind: .keyword, source: "LAUNCH")),
      FilterRule(
        id: "b-0", source: listB, order: 0, priority: 5,
        expression: FilterExpression(kind: .keyword, source: "launch")),
      FilterRule(
        id: "handle", source: listB, order: 1, priority: 9,
        expression: FilterExpression(kind: .keyword, source: "spam_bot"),
        fields: .authorHandle),
    ]
    let subject = FilterSubject(
      text: "Launch day", authorName: "Someone", authorHandle: "spam_bot")
    var generator = SystemRandomNumberGenerator()
    var outputs: Set<[String]> = []
    for _ in 0..<25 {
      let set = try FilterRuleSet.compile(rules.shuffled(using: &generator)).get()
      outputs.insert(
        set.matches(subject).map { "\($0.rule.source.id)/\($0.rule.id)/\($0.field.rawValue)" })
    }
    #expect(outputs.count == 1)
    #expect(
      outputs.first
        == [
          "list-b/handle/4", "list-a/a-0/1", "list-a/a-1/1", "list-b/b-0/1", "local/local-warn/1",
        ])
    // The canonical order survives encoding, as it only uses stored fields.
    let decoded = try JSONDecoder().decode(
      [FilterRule].self, from: JSONEncoder().encode(rules.reversed()))
    #expect(
      try FilterRuleSet.compile(decoded).get().rules.map(\.id)
        == ["handle", "a-0", "a-1", "b-0", "local-warn"])
  }
}

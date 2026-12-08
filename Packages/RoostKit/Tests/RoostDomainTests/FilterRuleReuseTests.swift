import Foundation
import RoostDomain
import Testing

struct FilterRuleReuseTests {
  private func rule(_ id: String, _ source: String, kind: FilterExpression.Kind = .keyword)
    -> FilterRule
  {
    FilterRule(
      id: id, order: Int(id) ?? 0, expression: FilterExpression(kind: kind, source: source),
      fields: .all)
  }

  @Test func reusingCompiledPatternsGivesTheSameSetAndDecisions() throws {
    let first = [rule("1", "apple"), rule("2", "^b.r$", kind: .pattern)]
    let previous = try FilterRuleSet.compile(first).get()
    let next = first + [rule("3", "Cherry"), rule("4", "apple")]
    let reused = try FilterRuleSet.compile(next, reusing: previous).get()
    let fresh = try FilterRuleSet.compile(next).get()
    #expect(reused.rules == fresh.rules)
    for text in ["an APPLE", "bar", "cherry pie", "nothing", "b\nr"] {
      let subject = FilterSubject(text: text, authorName: "Bar", authorHandle: "cherry")
      #expect(reused.matches(subject) == fresh.matches(subject))
      #expect(reused.decision(subject) == fresh.matches(subject).first)
    }
    #expect(FilterRuleSet.empty.decision(FilterSubject(text: "apple")) == nil)
    let rejected = FilterRuleSet.compile([rule("5", "")], reusing: previous)
    #expect(throws: FilterActivationFailure.self) { try rejected.get() }
  }

  @Test func backgroundCompilationMatchesSynchronousCompilation() async throws {
    let rules = (0..<200).map { rule(String($0), "word\($0)") }
    let background = try await FilterRuleSet.compileInBackground(rules).get()
    #expect(background.rules == (try FilterRuleSet.compile(rules).get()).rules)
  }
}

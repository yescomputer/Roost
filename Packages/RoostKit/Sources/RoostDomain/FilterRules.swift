import Foundation
import Synchronization

private let nextFilterRuleSetRevision = Atomic<UInt64>(0)

/// Where a rule came from. `ordinal` is the person's order of sources (local rules first); the
/// identifier breaks ties by its UTF-8 bytes, which every runtime orders the same way.
public struct FilterRuleSource: Sendable, Codable, Hashable {
  public let id: String
  public let ordinal: Int
  public init(id: String, ordinal: Int) {
    self.id = id
    self.ordinal = ordinal
  }
  public static let local = FilterRuleSource(id: "local", ordinal: 0)
}

public struct FilterFields: OptionSet, Sendable, Codable, Hashable {
  public let rawValue: Int
  public init(rawValue: Int) { self.rawValue = rawValue }
  public static let text = FilterFields(rawValue: 1 << 0)
  public static let authorName = FilterFields(rawValue: 1 << 1)
  public static let authorHandle = FilterFields(rawValue: 1 << 2)
  public static let all: FilterFields = [.text, .authorName, .authorHandle]
}

public enum FilterAction: String, Sendable, Codable {
  /// Removed from the page.
  case hide
  /// Collapsed behind a notice naming the rule.
  case warn
}

public struct FilterRule: Sendable, Codable, Hashable, Identifiable {
  public let id: String
  public let source: FilterRuleSource
  /// Position within its source; kept explicitly rather than inferred from load order.
  public let order: Int
  /// Higher wins.
  public let priority: Int
  public let expression: FilterExpression
  public let fields: FilterFields
  public let action: FilterAction

  public init(
    id: String, source: FilterRuleSource = .local, order: Int, priority: Int = 0,
    expression: FilterExpression, fields: FilterFields = .text, action: FilterAction = .hide
  ) {
    self.id = id
    self.source = source
    self.order = order
    self.priority = priority
    self.expression = expression
    self.fields = fields
    self.action = action
  }

  /// The canonical order: priority, source ordinal, source identifier, order within the source,
  /// rule identifier. It depends on no hash, address or load order (SETTINGS-07).
  public static func precedes(_ lhs: FilterRule, _ rhs: FilterRule) -> Bool {
    if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
    if lhs.source.ordinal != rhs.source.ordinal { return lhs.source.ordinal < rhs.source.ordinal }
    if lhs.source.id != rhs.source.id {
      return lhs.source.id.utf8.lexicographicallyPrecedes(rhs.source.id.utf8)
    }
    if lhs.order != rhs.order { return lhs.order < rhs.order }
    return lhs.id.utf8.lexicographicallyPrecedes(rhs.id.utf8)
  }
}

public struct FilterRuleRejectionReport: Sendable, Equatable, Codable {
  public let source: String
  public let rule: String
  public let reason: FilterRuleRejection
  public init(source: String, rule: String, reason: FilterRuleRejection) {
    self.source = source
    self.rule = rule
    self.reason = reason
  }
}

/// What a rule is checked against; every field is compared in NFC.
public struct FilterSubject: Sendable, Equatable {
  public let text: String?
  public let authorName: String?
  public let authorHandle: String?
  public init(text: String?, authorName: String? = nil, authorHandle: String? = nil) {
    self.text = text
    self.authorName = authorName
    self.authorHandle = authorHandle
  }
}

public struct FilterMatch: Sendable, Equatable {
  public let rule: FilterRule
  public let field: FilterFields
}

/// A validated set of rules in canonical order. It is only built when every rule compiles.
public struct FilterRuleSet: Sendable {
  private struct Entry: Sendable {
    let rule: FilterRule
    let pattern: FilterPattern
  }
  private let entries: [Entry]
  /// Unique non-zero token for each compiled rule set (0 for `.empty`), used to invalidate
  /// projection-side filter decision caches whenever rules change.
  public let revision: UInt64
  public var rules: [FilterRule] { entries.map(\.rule) }
  public var isEmpty: Bool { entries.isEmpty }
  public static let empty = FilterRuleSet(entries: [], revision: 0)

  private init(entries: [Entry], revision: UInt64) {
    self.entries = entries
    self.revision = revision
  }

  /// Compiles every rule; any rejection returns the reports and no set. Patterns already
  /// compiled in `previous` for the same expression are reused rather than compiled again.
  public static func compile(_ rules: [FilterRule], reusing previous: FilterRuleSet? = nil)
    -> Result<FilterRuleSet, FilterActivationFailure>
  {
    var reusable: [FilterExpression: FilterPattern] = [:]
    if let previous, !previous.entries.isEmpty {
      reusable.reserveCapacity(previous.entries.count)
      for entry in previous.entries { reusable[entry.rule.expression] = entry.pattern }
    }
    var entries: [Entry] = []
    entries.reserveCapacity(rules.count)
    var reports: [FilterRuleRejectionReport] = []
    var seen: Set<[String]> = []
    for rule in rules {
      guard seen.insert([rule.source.id, rule.id]).inserted else {
        reports.append(
          FilterRuleRejectionReport(
            source: rule.source.id, rule: rule.id, reason: .duplicateIdentity))
        continue
      }
      if let pattern = reusable[rule.expression] {
        entries.append(Entry(rule: rule, pattern: pattern))
        continue
      }
      do {
        entries.append(Entry(rule: rule, pattern: try FilterPattern(rule.expression)))
      } catch {
        reports.append(
          FilterRuleRejectionReport(source: rule.source.id, rule: rule.id, reason: error))
      }
    }
    guard reports.isEmpty else { return .failure(FilterActivationFailure(reports: reports)) }
    let sorted = entries.sorted { FilterRule.precedes($0.rule, $1.rule) }
    guard !sorted.isEmpty else { return .success(.empty) }
    var revision = nextFilterRuleSetRevision.wrappingAdd(1, ordering: .relaxed).newValue
    if revision == 0 {
      revision = nextFilterRuleSetRevision.wrappingAdd(1, ordering: .relaxed).newValue
    }
    return .success(FilterRuleSet(entries: sorted, revision: revision))
  }

  /// `compile` away from the caller's actor, for rule lists that can hold thousands of patterns.
  @concurrent public static func compileInBackground(
    _ rules: [FilterRule], reusing previous: FilterRuleSet? = nil
  ) async -> Result<FilterRuleSet, FilterActivationFailure> {
    compile(rules, reusing: previous)
  }

  /// Every matching rule in canonical order; the first decides what the page shows.
  public func matches(_ subject: FilterSubject) -> [FilterMatch] {
    var result: [FilterMatch] = []
    forEachMatch(subject) {
      result.append($0)
      return true
    }
    return result
  }

  /// The first match in canonical order; later rules are not evaluated.
  public func decision(_ subject: FilterSubject) -> FilterMatch? {
    var found: FilterMatch?
    forEachMatch(subject) {
      found = $0
      return false
    }
    return found
  }

  private static let fieldOrder: [FilterFields] = [.text, .authorName, .authorHandle]

  /// Calls `body` for each matching rule until it returns false. Fields are normalized to NFC
  /// only when a rule first needs them.
  private func forEachMatch(_ subject: FilterSubject, _ body: (FilterMatch) -> Bool) {
    guard !entries.isEmpty else { return }
    var fields = NormalizedFields(subject)
    for entry in entries {
      for field in Self.fieldOrder where entry.rule.fields.contains(field) {
        guard let value = fields.value(field), entry.pattern.matches(normalized: value) else {
          continue
        }
        guard body(FilterMatch(rule: entry.rule, field: field)) else { return }
        break
      }
    }
  }

  private struct NormalizedFields {
    let subject: FilterSubject
    var text: String??
    var authorName: String??
    var authorHandle: String??

    init(_ subject: FilterSubject) { self.subject = subject }

    mutating func value(_ field: FilterFields) -> String? {
      switch field {
      case .text: Self.cached(&text, subject.text)
      case .authorName: Self.cached(&authorName, subject.authorName)
      default: Self.cached(&authorHandle, subject.authorHandle)
      }
    }

    private static func cached(_ slot: inout String??, _ raw: String?) -> String? {
      if let slot { return slot }
      let normalized = raw?.precomposedStringWithCanonicalMapping
      slot = .some(normalized)
      return normalized
    }
  }
}

public struct FilterActivationFailure: Error, Sendable, Equatable {
  public let reports: [FilterRuleRejectionReport]
}

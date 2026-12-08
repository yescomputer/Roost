public import Foundation

/// A filter rule's text. Keywords match literally; patterns use a portable regular expression
/// subset. Case-insensitive matching uses single-scalar case folding (below), never an engine's
/// own ignore-case mode.
public struct FilterExpression: Sendable, Codable, Hashable {
  public enum Kind: String, Sendable, Codable { case keyword, pattern }
  public let kind: Kind
  public let source: String
  public let caseInsensitive: Bool

  public init(kind: Kind, source: String, caseInsensitive: Bool = true) {
    self.kind = kind
    self.source = source
    self.caseInsensitive = caseInsensitive
  }
}

/// Why a rule cannot be activated. Each case names what the person should change.
public enum FilterRuleRejection: Error, Sendable, Equatable, Codable {
  case empty
  /// It could match empty text and would therefore hide everything (TEXT-11).
  case matchesEmptyText
  /// A construct whose meaning differs between regular expression engines, or that this subset
  /// does not define (TEXT-10). `offset` counts Unicode scalars in the source.
  case unsupported(construct: String, offset: Int)
  case invalidSyntax(offset: Int)
  /// Too long, too deeply nested, or a repetition inside a repetition.
  case tooComplex
  /// Another rule in the same source already uses this identifier.
  case duplicateIdentity
}

/// The portable pattern as a tree over Unicode scalars. Its meaning is fixed here rather than
/// borrowed from any engine: `.` excludes line terminators (LF, CR, NEL, LS, PS), `^` and `$`
/// anchor the whole text, `\d` `\w` `\s` are ASCII classes.
public indirect enum FilterRegex: Sendable, Equatable {
  case scalar(Unicode.Scalar)
  case set(FilterScalarSet)
  case any
  case start
  case end
  case sequence([FilterRegex])
  case choice([FilterRegex])
  case repeating(FilterRegex, min: Int, max: Int?)

  /// Whether it can match without consuming a scalar; such a rule would match every text.
  public var nullable: Bool {
    switch self {
    case .scalar, .set, .any: false
    case .start, .end: true
    case .sequence(let items): items.allSatisfy(\.nullable)
    case .choice(let options): options.contains(where: \.nullable)
    case .repeating(let child, let min, _): min == 0 || child.nullable
    }
  }
}

public struct FilterScalarSet: Sendable, Equatable {
  public let ranges: [ClosedRange<UInt32>]
  public let negatedMembers: [[ClosedRange<UInt32>]]
  public let negated: Bool
  public init(
    ranges: [ClosedRange<UInt32>], negatedMembers: [[ClosedRange<UInt32>]] = [], negated: Bool
  ) {
    self.ranges = FilterScalarSet.merge(ranges)
    self.negatedMembers = negatedMembers.map(FilterScalarSet.merge)
    self.negated = negated
  }

  public func containsExactly(_ value: UInt32) -> Bool {
    ranges.contains { $0.contains(value) }
  }

  static func merge(_ ranges: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
    var merged: [ClosedRange<UInt32>] = []
    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
      if let last = merged.last, range.lowerBound <= last.upperBound &+ 1 {
        merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
      } else {
        merged.append(range)
      }
    }
    return merged
  }

  static let digits: [ClosedRange<UInt32>] = [0x30...0x39]
  static let word: [ClosedRange<UInt32>] = [0x30...0x39, 0x41...0x5A, 0x5F...0x5F, 0x61...0x7A]
  static let space: [ClosedRange<UInt32>] = [0x09...0x0D, 0x20...0x20]
  /// LF, CR, NEL, LINE SEPARATOR and PARAGRAPH SEPARATOR end a line for `.`.
  public static let lineTerminators: Set<UInt32> = [0x0A, 0x0D, 0x85, 0x2028, 0x2029]

  static func complement(_ ranges: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
    var result: [ClosedRange<UInt32>] = []
    var next: UInt32 = 0
    for range in merge(ranges) {
      if range.lowerBound > next { result.append(next...(range.lowerBound - 1)) }
      next = range.upperBound &+ 1
    }
    if next <= 0x10FFFF { result.append(next...0x10FFFF) }
    return result
  }
}

/// Single-scalar case folding: Unicode's folding where it yields one scalar (K KELVIN SIGN to k,
/// LONG S to s, final sigma to sigma), otherwise a one-scalar lowercase mapping (CAPITAL SHARP S
/// to sharp s); a scalar whose folding needs several scalars matches only itself. Multi-scalar
/// folds such as "SS" to "ß" are deliberately not applied, as Java, JavaScript and Python do not.
public enum FilterCaseFolding {
  public static func fold(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
    table.fold[scalar.value].flatMap(Unicode.Scalar.init) ?? scalar
  }

  /// Every scalar with the same folding, including the scalar itself.
  public static func equivalents(of scalar: Unicode.Scalar) -> [UInt32] {
    let target = fold(scalar).value
    return [target] + (table.members[target] ?? [])
  }

  /// Each folding target with the scalars that fold to it.
  static var groups: [[UInt32]] { table.members.map { [$0.key] + $0.value } }

  private struct Table: Sendable {
    let fold: [UInt32: UInt32]
    let members: [UInt32: [UInt32]]
  }

  /// Built from the precomputed runs in `FilterCaseFoldingTable`, about 1,500 mappings, rather
  /// than by asking Foundation about every one of the 1.1 million scalars at first use.
  private static let table: Table = {
    var fold: [UInt32: UInt32] = [:]
    var members: [UInt32: [UInt32]] = [:]
    fold.reserveCapacity(FilterCaseFoldingTable.mappingCount)
    let runs = FilterCaseFoldingTable.runs
    for index in stride(from: 0, to: runs.count, by: 4) {
      let start = runs[index]
      let count = runs[index + 1]
      let step = runs[index + 2]
      let delta = runs[index + 3]
      for offset in 0..<count {
        let value = UInt32(start + offset * step)
        let target = UInt32(Int32(value) + delta)
        fold[value] = target
        members[target, default: []].append(value)
      }
    }
    return Table(fold: fold, members: members)
  }()
}

/// A validated, compiled expression. Text and literals are compared in NFC.
public struct FilterPattern: Sendable {
  public let expression: FilterExpression
  public let tree: FilterRegex
  /// The ICU form actually evaluated: explicit classes, `\A` / `\z`, and no engine options.
  public let icuPattern: String
  private let regex: NSRegularExpression

  static let maximumScalars = 512
  static let maximumDepth = 16
  static let maximumCount = 100

  public init(_ expression: FilterExpression) throws(FilterRuleRejection) {
    let source = expression.source.precomposedStringWithCanonicalMapping
    let tree: FilterRegex
    switch expression.kind {
    case .keyword:
      let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { throw .empty }
      guard text.unicodeScalars.count <= Self.maximumScalars else { throw .tooComplex }
      tree = .sequence(text.unicodeScalars.map { .scalar($0) })
    case .pattern:
      guard !source.isEmpty else { throw .empty }
      guard source.unicodeScalars.count <= Self.maximumScalars else { throw .tooComplex }
      var parser = FilterRegexParser(Array(source.unicodeScalars))
      tree = try parser.parse()
    }
    guard !tree.nullable else { throw .matchesEmptyText }
    guard Self.depth(tree) <= Self.maximumDepth, !Self.nestsRepetition(tree, inside: false) else {
      throw .tooComplex
    }
    let icu = FilterICUWriter(caseInsensitive: expression.caseInsensitive).write(tree)
    guard let regex = try? NSRegularExpression(pattern: icu) else { throw .tooComplex }
    self.expression = expression
    self.tree = tree
    self.icuPattern = icu
    self.regex = regex
  }

  public func matches(_ text: String) -> Bool {
    matches(normalized: text.precomposedStringWithCanonicalMapping)
  }

  func matches(normalized text: String) -> Bool {
    regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
  }

  private static func depth(_ tree: FilterRegex) -> Int {
    switch tree {
    case .scalar, .set, .any, .start, .end: 1
    case .sequence(let items): 1 + (items.map(depth).max() ?? 0)
    case .choice(let options): 1 + (options.map(depth).max() ?? 0)
    case .repeating(let child, _, _): 1 + depth(child)
    }
  }

  /// A repetition of more than one inside another invites exponential backtracking, and ICU
  /// offers no time limit through Foundation, so it is refused.
  private static func nestsRepetition(_ tree: FilterRegex, inside: Bool) -> Bool {
    switch tree {
    case .scalar, .set, .any, .start, .end: false
    case .sequence(let items): items.contains { nestsRepetition($0, inside: inside) }
    case .choice(let options): options.contains { nestsRepetition($0, inside: inside) }
    case .repeating(let child, _, let max):
      if max == nil || max! > 1 {
        inside || nestsRepetition(child, inside: true)
      } else {
        nestsRepetition(child, inside: inside)
      }
    }
  }
}

/// Parses the portable subset: literals, `.`, `^`, `$`, `[...]` with ranges and negation, `\d`
/// `\w` `\s` (and their negations), `\n` `\r` `\t` `\f` `\v`, `\uXXXX`, escaped punctuation,
/// `(...)` and `(?:...)`, `|`, and `*` `+` `?` `{n}` `{n,}` `{n,m}` with an optional lazy `?`.
struct FilterRegexParser {
  private let scalars: [Unicode.Scalar]
  private var index = 0

  init(_ scalars: [Unicode.Scalar]) { self.scalars = scalars }

  mutating func parse() throws(FilterRuleRejection) -> FilterRegex {
    let tree = try alternation(depth: 0)
    guard index == scalars.count else { throw .invalidSyntax(offset: index) }
    return tree
  }

  private var current: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

  private mutating func alternation(depth: Int) throws(FilterRuleRejection) -> FilterRegex {
    guard depth <= FilterPattern.maximumDepth else { throw .tooComplex }
    var options = [try sequence(depth: depth)]
    while current == "|" {
      index += 1
      options.append(try sequence(depth: depth))
    }
    return options.count == 1 ? options[0] : .choice(options)
  }

  private mutating func sequence(depth: Int) throws(FilterRuleRejection) -> FilterRegex {
    var items: [FilterRegex] = []
    while let scalar = current, scalar != "|", scalar != ")" {
      let start = index
      var atom = try self.atom(depth: depth)
      if let quantified = try quantifier(for: atom, start: start) { atom = quantified }
      items.append(atom)
    }
    return items.count == 1 ? items[0] : .sequence(items)
  }

  private mutating func quantifier(for atom: FilterRegex, start: Int)
    throws(FilterRuleRejection) -> FilterRegex?
  {
    guard let scalar = current else { return nil }
    let bounds: (Int, Int?)
    switch scalar {
    case "*": bounds = (0, nil)
    case "+": bounds = (1, nil)
    case "?": bounds = (0, 1)
    case "{":
      guard let counted = try counted() else { return nil }
      bounds = counted
    default: return nil
    }
    if scalar != "{" { index += 1 }
    if atom == .start || atom == .end { throw .invalidSyntax(offset: start) }
    if current == "?" {
      index += 1  // Lazy and greedy agree on whether a text matches.
    } else if current == "+" {
      throw .unsupported(construct: "possessive quantifier", offset: index)
    }
    if let next = current, ["*", "+", "?", "{"].contains(next) {
      throw .invalidSyntax(offset: index)
    }
    return .repeating(atom, min: bounds.0, max: bounds.1)
  }

  /// `{n}`, `{n,}` or `{n,m}`; any other brace is refused, since engines disagree on literals.
  private mutating func counted() throws(FilterRuleRejection) -> (Int, Int?)? {
    let start = index
    index += 1
    func number(_ parser: inout FilterRegexParser) -> Int? {
      var digits = ""
      while let scalar = parser.current, ("0"..."9").contains(scalar) {
        digits.unicodeScalars.append(scalar)
        parser.index += 1
      }
      return digits.isEmpty ? nil : Int(digits)
    }
    guard let minimum = number(&self) else {
      throw .unsupported(construct: "literal brace", offset: start)
    }
    var maximum: Int? = minimum
    if current == "," {
      index += 1
      maximum = number(&self)
    }
    guard current == "}" else { throw .unsupported(construct: "literal brace", offset: start) }
    index += 1
    guard minimum <= FilterPattern.maximumCount, (maximum ?? 0) <= FilterPattern.maximumCount,
      maximum.map({ $0 >= minimum }) ?? true
    else { throw .tooComplex }
    return (minimum, maximum)
  }

  private mutating func atom(depth: Int) throws(FilterRuleRejection) -> FilterRegex {
    guard let scalar = current else { throw .invalidSyntax(offset: index) }
    let start = index
    switch scalar {
    case ".":
      index += 1
      return .any
    case "^":
      index += 1
      return .start
    case "$":
      index += 1
      return .end
    case "(":
      index += 1
      if current == "?" {
        guard index + 1 < scalars.count, scalars[index + 1] == ":" else {
          throw .unsupported(construct: "group option", offset: start)
        }
        index += 2
      }
      let inner = try alternation(depth: depth + 1)
      guard current == ")" else { throw .invalidSyntax(offset: index) }
      index += 1
      return inner
    case "[":
      return .set(try set())
    case "\\":
      return try escape(inSet: false)
    case "*", "+", "?":
      throw .invalidSyntax(offset: start)
    case "{", "}":
      throw .unsupported(construct: "literal brace", offset: start)
    case "]":
      throw .unsupported(construct: "literal bracket", offset: start)
    default:
      index += 1
      return .scalar(scalar)
    }
  }

  private mutating func set() throws(FilterRuleRejection) -> FilterScalarSet {
    let start = index
    index += 1
    var negated = false
    if current == "^" {
      negated = true
      index += 1
    }
    if current == "]" { throw .unsupported(construct: "empty or leading ] class", offset: start) }
    var ranges: [ClosedRange<UInt32>] = []
    var negatedMembers: [[ClosedRange<UInt32>]] = []
    while let scalar = current, scalar != "]" {
      if scalar == "[" { throw .unsupported(construct: "nested class", offset: index) }
      if scalar == "&", index + 1 < scalars.count, scalars[index + 1] == "&" {
        throw .unsupported(construct: "class intersection", offset: index)
      }
      let low: UInt32
      if scalar == "\\" {
        switch try escape(inSet: true) {
        case .scalar(let value): low = value.value
        case .set(let member):
          if member.negated {
            negatedMembers.append(member.ranges)
          } else {
            ranges += member.ranges
          }
          continue
        default: throw .invalidSyntax(offset: index)
        }
      } else {
        index += 1
        low = scalar.value
      }
      if current == "-", index + 1 < scalars.count, scalars[index + 1] != "]" {
        index += 1
        let rangeStart = index
        guard let next = current else { throw .invalidSyntax(offset: index) }
        let high: UInt32
        if next == "\\" {
          guard case .scalar(let value) = try escape(inSet: true) else {
            throw .invalidSyntax(offset: rangeStart)
          }
          high = value.value
        } else {
          index += 1
          high = next.value
        }
        guard low <= high else { throw .invalidSyntax(offset: rangeStart) }
        ranges.append(low...high)
      } else {
        ranges.append(low...low)
      }
    }
    guard current == "]" else { throw .invalidSyntax(offset: start) }
    index += 1
    return FilterScalarSet(ranges: ranges, negatedMembers: negatedMembers, negated: negated)
  }

  private mutating func escape(inSet: Bool) throws(FilterRuleRejection) -> FilterRegex {
    let start = index
    index += 1
    guard let scalar = current else { throw .invalidSyntax(offset: start) }
    index += 1
    switch scalar {
    case "d": return .set(FilterScalarSet(ranges: FilterScalarSet.digits, negated: false))
    case "D": return .set(FilterScalarSet(ranges: FilterScalarSet.digits, negated: true))
    case "w": return .set(FilterScalarSet(ranges: FilterScalarSet.word, negated: false))
    case "W": return .set(FilterScalarSet(ranges: FilterScalarSet.word, negated: true))
    case "s": return .set(FilterScalarSet(ranges: FilterScalarSet.space, negated: false))
    case "S": return .set(FilterScalarSet(ranges: FilterScalarSet.space, negated: true))
    case "n": return .scalar("\n")
    case "r": return .scalar("\r")
    case "t": return .scalar("\t")
    case "f": return .scalar("\u{0C}")
    case "v": return .scalar("\u{0B}")
    case "u":
      guard index + 4 <= scalars.count else { throw .invalidSyntax(offset: start) }
      var digits = String.UnicodeScalarView()
      digits.append(contentsOf: scalars[index..<index + 4])
      let hex = String(digits)
      guard hex.unicodeScalars.allSatisfy({ $0.properties.isASCIIHexDigit }),
        let value = UInt32(hex, radix: 16)
      else { throw .unsupported(construct: "\\u escape", offset: start) }
      guard let decoded = Unicode.Scalar(value) else {
        throw .unsupported(construct: "surrogate escape", offset: start)
      }
      index += 4
      return .scalar(decoded)
    case "1"..."9":
      throw .unsupported(construct: "backreference", offset: start)
    default:
      // Only punctuation escapes to itself everywhere; letter escapes differ between engines.
      if scalar.isASCII, !scalar.properties.isAlphabetic, !("0"..."9").contains(scalar),
        scalar.value > 0x20
      {
        return .scalar(scalar)
      }
      throw .unsupported(construct: "\\" + String(scalar), offset: start)
    }
  }
}

/// Writes the tree as an ICU pattern with every meaning spelled out, so ICU's own options,
/// including its full case folding, never apply.
struct FilterICUWriter {
  let caseInsensitive: Bool

  func write(_ tree: FilterRegex) -> String {
    switch tree {
    case .scalar(let scalar):
      caseInsensitive
        ? klass(FilterCaseFolding.equivalents(of: scalar).map { $0...$0 }, negated: false)
        : literal(scalar.value)
    case .set(let set):
      writeSet(set)
    case .any:
      klass(FilterScalarSet.lineTerminators.map { $0...$0 }, negated: true)
    case .start: "\\A"
    case .end: "\\z"
    case .sequence(let items): items.map { "(?:" + write($0) + ")" }.joined()
    case .choice(let options): "(?:" + options.map(write).joined(separator: "|") + ")"
    case .repeating(let child, let min, let max):
      "(?:" + write(child) + ")" + "{\(min)," + (max.map(String.init) ?? "") + "}"
    }
  }

  private func writeSet(_ set: FilterScalarSet) -> String {
    let positive = caseInsensitive ? closure(set.ranges) : set.ranges
    let combined = set.negatedMembers.reduce(positive) { partial, member in
      let base = caseInsensitive ? closure(member) : member
      return partial + FilterScalarSet.complement(base)
    }
    return klass(combined, negated: set.negated)
  }

  /// Adds every scalar whose folding matches a member, so the class keeps its meaning under
  /// case-insensitive matching.
  private func closure(_ ranges: [ClosedRange<UInt32>]) -> [ClosedRange<UInt32>] {
    var result = ranges
    for group in FilterCaseFolding.groups
    where group.contains(where: { value in ranges.contains { $0.contains(value) } }) {
      result += group.map { $0...$0 }
    }
    return FilterScalarSet.merge(result)
  }

  private func klass(_ ranges: [ClosedRange<UInt32>], negated: Bool) -> String {
    let merged = FilterScalarSet.merge(ranges)
    guard !merged.isEmpty else { return negated ? "[\\x{0}-\\x{10FFFF}]" : "(?!)" }
    let body = merged.map {
      $0.lowerBound == $0.upperBound
        ? literal($0.lowerBound) : literal($0.lowerBound) + "-" + literal($0.upperBound)
    }.joined()
    return "[" + (negated ? "^" : "") + body + "]"
  }

  private func literal(_ value: UInt32) -> String { "\\x{" + String(value, radix: 16) + "}" }
}

public import Foundation
import RoostDomain
import Synchronization

/// The advanced form accepts literal values. The ordinary search box does not use this builder.
public nonisolated struct SearchRefinement: Sendable, Equatable {
  public enum Validation: Error, Equatable {
    case invalidAuthor, invalidDates, conflictingOperators, empty
    case invalidLiteral, invalidHashtag, invalidLanguage, invalidNumber
  }
  public var term: String
  public var exactPhrase = ""
  public var anyWords = ""
  public var excludedWords = ""
  public var hashtags = ""
  public var languageCode = ""
  public var author = ""
  public var recipient = ""
  public var mentioning = ""
  public var repliesOnly = false
  public var linksOnly = false
  public var minimumReplies = ""
  public var minimumLikes = ""
  public var minimumReposts = ""
  public var peopleYouFollow = false
  public var sinceInput = ""
  public var untilInput = ""
  public var since: Date? {
    get { try? Self.day(sinceInput) }
    set { sinceInput = newValue.map(Self.dayString) ?? "" }
  }
  public var until: Date? {
    get { try? Self.day(untilInput) }
    set { untilInput = newValue.map(Self.dayString) ?? "" }
  }
  public init(term: String = "") { self.term = term }

  /// The form for what is already in the search box: a quoted phrase there, such as a trend
  /// with a space in its name, belongs in "This exact phrase" rather than among the words.
  public init(typed: String) {
    self.init(term: typed)
    guard typed.count(where: { $0 == "\"" }) == 2,
      let start = typed.firstIndex(of: "\""), let end = typed.lastIndex(of: "\""),
      start == typed.startIndex || typed[typed.index(before: start)].isWhitespace,
      typed.index(after: end) == typed.endIndex || typed[typed.index(after: end)].isWhitespace
    else { return }
    let phrase = typed[typed.index(after: start)..<end]
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !phrase.isEmpty else { return }
    exactPhrase = phrase
    term = (typed[..<start] + typed[typed.index(after: end)...])
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// The free-text fields, so a refusal can say which one it is about.
  public enum Field: CaseIterable, Sendable {
    case term, exactPhrase, anyWords, excludedWords, hashtags
    case author, recipient, mentioning, minimumReplies, minimumLikes, minimumReposts

    var path: WritableKeyPath<SearchRefinement, String> {
      switch self {
      case .term: \.term
      case .exactPhrase: \.exactPhrase
      case .anyWords: \.anyWords
      case .excludedWords: \.excludedWords
      case .hashtags: \.hashtags
      case .author: \.author
      case .recipient: \.recipient
      case .mentioning: \.mentioning
      case .minimumReplies: \.minimumReplies
      case .minimumLikes: \.minimumLikes
      case .minimumReposts: \.minimumReposts
      }
    }
  }
  /// The first field that fails with `failure` on its own.
  public func field(of failure: Validation) -> Field? {
    guard failure != .empty else { return nil }
    return Field.allCases.first { field in
      var alone = SearchRefinement()
      alone[keyPath: field.path] = self[keyPath: field.path]
      do {
        _ = try alone.query()
        return false
      } catch { return (error as? Validation) == failure }
    }
  }

  public func query(availableLanguages: Set<String> = []) throws -> String {
    let inputs = [
      term, exactPhrase, anyWords, excludedWords, hashtags, author, recipient, mentioning,
      languageCode, minimumReplies, minimumLikes, minimumReposts, sinceInput, untilInput,
    ]
    guard inputs.allSatisfy({ $0.utf8.count <= 4096 }) else { throw Validation.invalidLiteral }
    func words(_ value: String) -> [String] {
      value.split(whereSeparator: \.isWhitespace).map(String.init)
    }
    func literal(_ word: String) throws -> String {
      guard !word.contains("\""), !word.contains("\\"),
        !word.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
      else { throw Validation.invalidLiteral }
      let syntax =
        word.contains(where: { "():".contains($0) })
        || word.first.map({ "-#@$".contains($0) }) == true
        || ["OR", "AND"].contains(word.uppercased())
      return syntax ? "\"" + word + "\"" : word
    }
    func group(_ values: [String]) -> String? {
      values.isEmpty ? nil : "(" + values.joined(separator: " OR ") + ")"
    }
    func accounts(_ text: String, prefix: String) throws -> String? {
      let values = try words(text).map { token in
        // A leading @ is how people write a username; it is dropped as # is for hashtags. The
        // profile's author search checks its username the same way (`SearchAuthor`).
        guard let value = SearchAuthor.username(token) else { throw Validation.invalidAuthor }
        return prefix + value
      }
      return group(values)
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let since = try Self.day(sinceInput)
    let until = try Self.day(untilInput)
    for date in [since, until].compactMap({ $0 }) {
      guard date.timeIntervalSince1970.isFinite,
        (1...9999).contains(calendar.component(.year, from: date))
      else { throw Validation.invalidDates }
    }
    if let since, let until, calendar.startOfDay(for: since) >= calendar.startOfDay(for: until) {
      throw Validation.invalidDates
    }
    var parts: [String] = []
    parts += try words(term).map(literal)
    let exact = exactPhrase.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !exact.contains(where: { $0.isWhitespace && $0 != " " }) else {
      throw Validation.invalidLiteral
    }
    for word in words(exact) { _ = try literal(word) }
    if !exact.isEmpty { parts.append("\"" + exact + "\"") }
    if let any = group(try words(anyWords).map(literal)) { parts.append(any) }
    parts += try words(excludedWords).map { "-" + (try literal($0)) }
    let tags = try words(hashtags).map { token in
      let value = token.hasPrefix("#") ? String(token.dropFirst()) : token
      guard value.range(of: #"^[\p{L}\p{M}\p{N}_]+$"#, options: .regularExpression) != nil else {
        throw Validation.invalidHashtag
      }
      return "#" + value
    }
    if let tags = group(tags) { parts.append(tags) }
    let language = languageCode.trimmingCharacters(in: .whitespacesAndNewlines)
    if !language.isEmpty {
      guard availableLanguages.contains(language),
        language.range(of: #"^[a-z]{2,3}(?:-[a-z0-9]{1,8}){0,2}$"#, options: .regularExpression)
          != nil
      else { throw Validation.invalidLanguage }
      parts.append("lang:" + language)
    }
    if let value = try accounts(author, prefix: "from:") { parts.append(value) }
    if let value = try accounts(recipient, prefix: "to:") { parts.append(value) }
    if let value = try accounts(mentioning, prefix: "@") { parts.append(value) }
    for (text, name) in [
      (minimumReplies, "min_replies"), (minimumLikes, "min_faves"),
      (minimumReposts, "min_retweets"),
    ] {
      let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !value.isEmpty {
        guard value.utf8.count <= 20, value.utf8.allSatisfy({ (48...57).contains($0) }),
          let count = Int64(value), count >= 0
        else { throw Validation.invalidNumber }
        parts.append(name + ":" + String(count))
      }
    }
    if let until { parts.append("until:" + Self.dayFormatter.withLock { $0.string(from: until) }) }
    if let since { parts.append("since:" + Self.dayFormatter.withLock { $0.string(from: since) }) }
    if linksOnly { parts.append("filter:links") }
    if repliesOnly { parts.append("filter:replies") }
    if peopleYouFollow { parts.append("filter:follows") }
    guard !parts.isEmpty else { throw Validation.empty }
    return parts.joined(separator: " ")
  }
  /// One formatter for every field and query; making one per read showed on each keystroke.
  private static let dayFormatter: Mutex<DateFormatter> = {
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.isLenient = false
    return Mutex(formatter)
  }()
  private static func day(_ input: String) throws -> Date? {
    guard !input.isEmpty else { return nil }
    guard input.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
      !input.hasPrefix("0000"),
      let value = dayFormatter.withLock({ $0.date(from: input) }),
      dayFormatter.withLock({ $0.string(from: value) }) == input
    else { throw Validation.invalidDates }
    return value
  }
  private static func dayString(_ value: Date) -> String {
    guard value.timeIntervalSince1970.isFinite,
      (-62_135_596_800...253_402_300_799).contains(value.timeIntervalSince1970)
    else { return "invalid-date" }
    let text = dayFormatter.withLock { $0.string(from: value) }
    return text.utf8.count == 10 ? text : "invalid-date"
  }
}

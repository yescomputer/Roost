public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostText

public enum NormalizationError: TimelineDecodingError, Sendable {
  case invalidProfile, missingTimeline, malformedInstructions, unexpectedIdentity
}

public struct NormalizationProfile: Sendable {
  public let name: String
  public let version: Int
  public let timelinePath: [String]
  public let indexUnit: TextIndexUnit
  public let maximumDepth: Int
  public let maximumEntries: Int

  public init(
    name: String, version: Int, timelinePath: [String], indexUnit: TextIndexUnit,
    maximumDepth: Int = 6, maximumEntries: Int = 10_000
  ) throws {
    guard !name.isEmpty, version > 0, maximumDepth > 0, maximumEntries > 0 else {
      throw NormalizationError.invalidProfile
    }
    self.name = name
    self.version = version
    self.timelinePath = timelinePath
    self.indexUnit = indexUnit
    self.maximumDepth = maximumDepth
    self.maximumEntries = maximumEntries
  }
}

public struct NormalizationContext: Sendable {
  public let query: QueryIdentity
  public let direction: LoadDirection
  public let responseRevision: String
  public let fetchedAt: Date
  public init(
    query: QueryIdentity, direction: LoadDirection, responseRevision: String,
    fetchedAt: Date = Date()
  ) {
    self.query = query
    self.direction = direction
    self.responseRevision = responseRevision
    self.fetchedAt = fetchedAt
  }
}

struct NormalizationState {
  let profile: NormalizationProfile
  let context: NormalizationContext
  var entities = EntityDelta()
  var issues: [DecodeIssue] = []
  var cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
  var consumedEntries = 0
  /// The response's feedback actions, parsed once for every entry that refers to them.
  var timelineFeedback = TimelineFeedbackTable(nil)
  var trendFeedback = TrendFeedbackTable(nil)
  /// Posts whose visibility wrapper carried any restriction in this response. A later
  /// media-only occurrence must not make them visible again.
  var restrictedPosts: Set<PostIdentity> = []
  var dateParser = NormalizationDateParser()
  var isoDateParser = NormalizationISO8601DateParser()

  mutating func issue(_ reason: DecodeIssue.Reason, _ path: [String]) {
    issues.append(DecodeIssue(path: path, reason: reason))
  }

  /// Resolves field aliases in priority order: modern fields win and `legacy` paths only backfill
  /// absent fields. Records an `.aliasConflict` decode issue when two present aliases disagree.
  mutating func pick(_ value: JSONValue, _ paths: [[String]], diagnoseConflict: Bool = true)
    -> JSONValue?
  {
    var first: (path: [String], value: JSONValue)?
    for path in paths {
      guard let candidate = value.at(path) else { continue }
      guard let existing = first else {
        if !diagnoseConflict { return candidate }
        first = (path, candidate)
        continue
      }
      if candidate != existing.value {
        issue(.aliasConflict, existing.path)
        return existing.value
      }
    }
    return first?.value
  }

  /// Distinguishes absent keys (`.missing`), explicit JSON `null` (`.null`) and valid values
  /// (`.value`) so merging never overwrites known data with omitted fields. Malformed values are
  /// isolated as `.missing` with a decode issue rather than failing the whole batch.
  mutating func field<Value: Sendable>(
    _ raw: JSONValue?, path: [String], transform: (JSONValue) -> Value?
  ) -> FieldInput<Value> {
    guard let raw else { return .missing }
    if raw == .null { return .null }
    guard let value = transform(raw) else {
      issue(.invalidItem, path)
      return .missing
    }
    return .value(value)
  }

  mutating func dateField(
    _ raw: JSONValue?, path: [String], millisecondRange: ClosedRange<Int64>? = nil
  ) -> FieldInput<Date> {
    guard let raw else { return .missing }
    if raw == .null { return .null }
    if let milliseconds = raw.integerValue {
      if let millisecondRange, !millisecondRange.contains(milliseconds) {
        issue(.invalidItem, path)
        return .missing
      }
      return .value(Date(timeIntervalSince1970: Double(milliseconds) / 1000))
    }
    guard let text = raw.stringValue, let parsed = dateParser.parse(text) else {
      issue(.invalidItem, path)
      return .missing
    }
    return .value(parsed)
  }

  mutating func string(_ raw: JSONValue?, path: [String]) -> FieldInput<String> {
    field(raw, path: path) { $0.stringValue }
  }
  mutating func boolean(_ raw: JSONValue?, path: [String]) -> FieldInput<Bool> {
    field(raw, path: path) { $0.boolValue }
  }
  mutating func count(_ raw: JSONValue?, path: [String]) -> FieldInput<Int> {
    field(raw, path: path) { value in
      let number =
        value.integerValue.flatMap(Int.init(exactly:)) ?? value.stringValue.flatMap(Int.init)
      return number.flatMap { $0 >= 0 ? $0 : nil }
    }
  }

  func type(_ value: JSONValue) -> String? {
    value.at(["__typename"])?.stringValue ?? value.at(["entryType"])?.stringValue ?? value.at([
      "itemType"
    ])?.stringValue ?? value.at(["type"])?.stringValue
  }

  mutating func identifier(_ value: JSONValue, fallback: String? = nil) -> String? {
    let raw = pick(value, WirePaths.remoteID)
    if raw == nil { return fallback.flatMap { $0.isEmpty ? nil : $0 } }
    guard let id = raw?.stringValue, !id.isEmpty else {
      issue(.missingIdentity, ["rest_id"])
      return nil
    }
    return id
  }
}

/// Parses X's POSIX English timestamps (`EEE MMM dd HH:mm:ss Z yyyy`) with a strict byte-level
/// UTC fast path backed by Foundation `Calendar` and lazy `DateFormatter` fallback for offsets,
/// historical dates, alternate shapes and invalid inputs. All reuse stays local to one batch.
struct NormalizationDateParser {
  private static let cacheLimit = 128
  private static let months = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
  ]
  private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
  private static let utcGregorian: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
  }()

  private var fallbackFormatter: DateFormatter?
  private var cachedDates: [String: Date?] = [:]

  mutating func parse(_ text: String) -> Date? {
    guard text.utf8.count == 30 else { return fallbackDate(from: text) }
    if let cached = cachedDates[text] { return cached }
    let parsed = parseCanonicalUTC(text) ?? fallbackDate(from: text)
    if cachedDates.count < Self.cacheLimit {
      cachedDates.updateValue(parsed, forKey: text)
    }
    return parsed
  }

  private mutating func fallbackDate(from text: String) -> Date? {
    let formatter: DateFormatter
    if let existing = fallbackFormatter {
      formatter = existing
    } else {
      let created = DateFormatter()
      created.locale = Locale(identifier: "en_US_POSIX")
      created.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
      fallbackFormatter = created
      formatter = created
    }
    return formatter.date(from: text)
  }

  /// The caller has checked the exact byte length. Limit calendar arithmetic to Gregorian
  /// UTC, and let the original formatter decide any other spelling or inconsistent date.
  private func parseCanonicalUTC(_ text: String) -> Date? {
    let bytes = Array(text.utf8)
    func digits(_ start: Int) -> Int? {
      let a = bytes[start]
      let b = bytes[start + 1]
      guard (48...57).contains(a), (48...57).contains(b) else { return nil }
      return Int(a - 48) * 10 + Int(b - 48)
    }
    guard bytes[3] == 32, bytes[7] == 32, bytes[10] == 32,
      bytes[13] == 58, bytes[16] == 58,
      bytes[19...25].elementsEqual(" +0000 ".utf8),
      let weekday = Self.weekdays.firstIndex(of: String(decoding: bytes[0...2], as: UTF8.self)),
      let month = Self.months.firstIndex(of: String(decoding: bytes[4...6], as: UTF8.self)),
      let day = digits(8), (1...31).contains(day),
      let hour = digits(11), hour < 24, let minute = digits(14), minute < 60,
      let second = digits(17), second < 60,
      let century = digits(26), let yearPart = digits(28)
    else { return nil }

    let year = century * 100 + yearPart
    let calendar = Self.utcGregorian
    guard year >= 1970,
      let date = calendar.date(
        from: DateComponents(
          year: year, month: month + 1, day: day, hour: hour, minute: minute, second: second))
    else { return nil }
    let actual = calendar.dateComponents([.day, .weekday], from: date)
    guard actual.day == day, actual.weekday == weekday + 1 else { return nil }
    return date
  }
}

/// Reuse the two Foundation parsers within a single response. Keep the fractional-first
/// fallback for offsets, historical dates and subsecond precision.
struct NormalizationISO8601DateParser {
  private lazy var fractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  private lazy var whole = ISO8601DateFormatter()

  mutating func parse(_ text: String) -> Date? {
    Self.canonicalUTCSeconds(text) ?? fractional.date(from: text) ?? whole.date(from: text)
  }

  mutating func parseStrictUTCSeconds(_ text: String) -> Date? {
    guard text.utf8.count == 20 else { return nil }
    if let date = Self.canonicalUTCSeconds(text) { return date }
    guard let date = whole.date(from: text), whole.string(from: date) == text else { return nil }
    return date
  }

  /// Only accept modern whole-second UTC strings that round-trip exactly. The legacy
  /// formatters still decide whether a different spelling or calendar date is valid.
  private static func canonicalUTCSeconds(_ text: String) -> Date? {
    let style = Date.ISO8601FormatStyle()
    guard text.utf8.count == 20, let date = try? style.parse(text),
      date.timeIntervalSince1970 >= 0, style.format(date) == text
    else { return nil }
    return date
  }
}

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
  let dateParser: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE MMM dd HH:mm:ss Z yyyy"
    return formatter
  }()

  mutating func issue(_ reason: DecodeIssue.Reason, _ path: [String]) {
    issues.append(DecodeIssue(path: path, reason: reason))
  }

  /// Resolves field aliases in priority order: modern fields win and `legacy` paths only backfill
  /// absent fields. Records an `.aliasConflict` decode issue when two present aliases disagree.
  mutating func pick(_ value: JSONValue, _ paths: [[String]], diagnoseConflict: Bool = true)
    -> JSONValue?
  {
    let found = paths.compactMap { path -> ([String], JSONValue)? in
      value.at(path).map { (path, $0) }
    }
    guard let first = found.first else { return nil }
    if diagnoseConflict, found.dropFirst().contains(where: { $0.1 != first.1 }) {
      issue(.aliasConflict, first.0)
    }
    return first.1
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

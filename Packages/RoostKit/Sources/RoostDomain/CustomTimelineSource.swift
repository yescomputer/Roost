public import Foundation
public import RoostIdentity

public enum CustomTimelineSourceError: Error, Sendable, Equatable {
  case invalidURL
  case unsupportedMethod
  case writeOperationForbidden
  case missingVariables
  case malformedJSONParameter(String)
  case parameterTooLarge(String)
  case emptyTitle
  case titleTooLong
  case sourceLimitReached
  case notFound
  case wrongAccount
}

/// Sanitized read-only GraphQL timeline candidate observed from the account's isolated WebView.
/// Contains only the GraphQL operation identifiers and canonicalized JSON query objects — never
/// cookies, bearer tokens, headers, or session-bound pagination cursors.
public nonisolated struct SniffedTimelineCandidate: Sendable, Hashable, Codable, Identifiable {
  public var id: String { fingerprint }
  public let fingerprint: String
  public let operationID: String
  public let operationName: String
  public let variablesJSON: String
  public let featuresJSON: String?
  public let fieldTogglesJSON: String?
  public let suggestedTitle: String
  public let parameterSummary: String

  public init(
    operationID: String, operationName: String, variablesJSON: String,
    featuresJSON: String?, fieldTogglesJSON: String?,
    suggestedTitle: String, parameterSummary: String
  ) {
    self.operationID = operationID
    self.operationName = operationName
    self.variablesJSON = variablesJSON
    self.featuresJSON = featuresJSON
    self.fieldTogglesJSON = fieldTogglesJSON
    self.suggestedTitle = suggestedTitle
    self.parameterSummary = parameterSummary
    self.fingerprint =
      "\(operationID)/\(operationName)?v=\(variablesJSON)&f=\(featuresJSON ?? "")&t=\(fieldTogglesJSON ?? "")"
  }

  /// Prioritizes timeline-like operations ahead of generic lookups in the sniffer drawer.
  public var looksLikeTimeline: Bool {
    let lower = operationName.lowercased()
    return lower.contains("timeline") || lower.contains("tweets") || lower.contains("search")
      || lower.contains("bookmarks") || lower.contains("likes") || lower.contains("explore")
  }
}

/// Account-owned custom timeline source persisted locally in SwiftData.
public nonisolated struct CustomTimelineSource: Sendable, Hashable, Codable, Identifiable {
  public static let maximumSourcesPerAccount = 24
  public static let maximumTitleScalarCount = 60
  public static let maximumParameterUTF8Bytes = 16_384

  public let id: UUID
  public let account: AccountID
  public var title: String
  public let operationID: String
  public let operationName: String
  public let variablesJSON: String
  public let featuresJSON: String?
  public let fieldTogglesJSON: String?
  public var pinnedToHome: Bool
  public let createdAt: Date
  public var updatedAt: Date

  public init(
    id: UUID = UUID(), account: AccountID, title: String,
    operationID: String, operationName: String,
    variablesJSON: String, featuresJSON: String? = nil, fieldTogglesJSON: String? = nil,
    pinnedToHome: Bool = true, createdAt: Date = Date(), updatedAt: Date? = nil
  ) throws {
    let cleanTitle = try CustomTimelineSourceValidator.validatedTitle(title)
    guard
      CustomTimelineOperationPolicy.isPermittedReadOperation(id: operationID, name: operationName)
    else {
      throw CustomTimelineSourceError.writeOperationForbidden
    }
    _ = try CustomTimelineSourceValidator.decodeObject(variablesJSON, name: "variables")
    if let featuresJSON {
      _ = try CustomTimelineSourceValidator.decodeObject(featuresJSON, name: "features")
    }
    if let fieldTogglesJSON {
      _ = try CustomTimelineSourceValidator.decodeObject(fieldTogglesJSON, name: "fieldToggles")
    }
    self.id = id
    self.account = account
    self.title = cleanTitle
    self.operationID = operationID
    self.operationName = operationName
    self.variablesJSON = variablesJSON
    self.featuresJSON = featuresJSON
    self.fieldTogglesJSON = fieldTogglesJSON
    self.pinnedToHome = pinnedToHome
    self.createdAt = createdAt
    self.updatedAt = updatedAt ?? createdAt
  }

  public init(
    id: UUID = UUID(), account: AccountID, title: String,
    candidate: SniffedTimelineCandidate, pinnedToHome: Bool = true,
    createdAt: Date = Date()
  ) throws {
    try self.init(
      id: id, account: account, title: title,
      operationID: candidate.operationID, operationName: candidate.operationName,
      variablesJSON: candidate.variablesJSON, featuresJSON: candidate.featuresJSON,
      fieldTogglesJSON: candidate.fieldTogglesJSON, pinnedToHome: pinnedToHome,
      createdAt: createdAt)
  }

  public var homePinID: String { "custom-" + id.uuidString }

  public func decodedVariables() throws -> [String: JSONValue] {
    try CustomTimelineSourceValidator.decodeObject(variablesJSON, name: "variables")
  }

  public func decodedFeatures() throws -> [String: JSONValue]? {
    try featuresJSON.map {
      try CustomTimelineSourceValidator.decodeObject($0, name: "features")
    }
  }

  public func decodedFieldToggles() throws -> [String: JSONValue]? {
    try fieldTogglesJSON.map {
      try CustomTimelineSourceValidator.decodeObject($0, name: "fieldToggles")
    }
  }
}

/// Summary returned by a single non-persisted test read before saving a custom timeline source.
public nonisolated struct SniffedTimelinePreview: Sendable, Equatable {
  public let postCount: Int
  public let entryCount: Int
  public let hasBottomCursor: Bool
  public let sampleAuthors: [String]
  public let sampleSnippets: [String]

  public init(
    postCount: Int, entryCount: Int, hasBottomCursor: Bool,
    sampleAuthors: [String] = [], sampleSnippets: [String] = []
  ) {
    self.postCount = postCount
    self.entryCount = entryCount
    self.hasBottomCursor = hasBottomCursor
    self.sampleAuthors = sampleAuthors
    self.sampleSnippets = sampleSnippets
  }
}

public protocol CustomTimelineSourceStoring: Sendable {
  func list(owner: AccountRef) async throws -> [CustomTimelineSource]
  func source(id: UUID, owner: AccountRef) async throws -> CustomTimelineSource?
  @discardableResult
  func save(_ source: CustomTimelineSource, owner: AccountRef) async throws -> CustomTimelineSource
  func setPinned(id: UUID, pinned: Bool, owner: AccountRef) async throws -> CustomTimelineSource
  func rename(id: UUID, title: String, owner: AccountRef) async throws -> CustomTimelineSource
  func delete(id: UUID, owner: AccountRef) async throws
}

public protocol CustomTimelinePreviewing: Sendable {
  func preview(_ candidate: SniffedTimelineCandidate, owner: AccountRef) async throws
    -> SniffedTimelinePreview
}

public enum CustomTimelineSourceValidator {
  private static let strippedEphemeralVariableKeys: Set<String> = [
    "seenTweetIds", "seen_tweet_ids",
  ]

  public static func validatedTitle(_ raw: String) throws -> String {
    let collapsed =
      raw
      .components(separatedBy: .whitespacesAndNewlines)
      .filter { !$0.isEmpty }
      .joined(separator: " ")
    guard !collapsed.isEmpty else { throw CustomTimelineSourceError.emptyTitle }
    guard collapsed.unicodeScalars.count <= CustomTimelineSource.maximumTitleScalarCount else {
      throw CustomTimelineSourceError.titleTooLong
    }
    return collapsed
  }

  public static func parseCandidate(method: String, url: URL) throws -> SniffedTimelineCandidate {
    guard method.uppercased() == "GET" else {
      throw CustomTimelineSourceError.unsupportedMethod
    }
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https",
      parts.host?.lowercased() == "x.com",
      parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil
    else {
      throw CustomTimelineSourceError.invalidURL
    }
    let segments = parts.path.split(separator: "/", omittingEmptySubsequences: true)
    guard segments.count == 5,
      segments[0] == "i", segments[1] == "api", segments[2] == "graphql"
    else {
      throw CustomTimelineSourceError.invalidURL
    }
    let operationID = String(segments[3])
    let operationName = String(segments[4])
    guard CustomTimelineOperationPolicy.isValidOperationID(operationID),
      CustomTimelineOperationPolicy.isValidOperationName(operationName)
    else {
      throw CustomTimelineSourceError.invalidURL
    }
    guard
      CustomTimelineOperationPolicy.isPermittedReadOperation(id: operationID, name: operationName)
    else {
      throw CustomTimelineSourceError.writeOperationForbidden
    }
    var rawValues: [String: String] = [:]
    for item in parts.queryItems ?? [] {
      guard let value = item.value else { continue }
      switch item.name {
      case "variables", "features", "fieldToggles":
        // Reject duplicate query keys rather than guessing precedence.
        guard rawValues[item.name] == nil else {
          throw CustomTimelineSourceError.malformedJSONParameter(item.name)
        }
        rawValues[item.name] = value
      default:
        // Strip any extraneous tracking or unknown query parameters.
        continue
      }
    }
    guard let rawVariables = rawValues["variables"] else {
      throw CustomTimelineSourceError.missingVariables
    }
    var variables = try decodeObject(rawVariables, name: "variables")
    // Strip concrete pagination cursors (preserving an empty initial cursor such as Explore's "")
    // and ephemeral exposure arrays so fresh loads always begin at page 1.
    if let cursor = variables["cursor"]?.stringValue, !cursor.isEmpty {
      variables.removeValue(forKey: "cursor")
    } else if variables["cursor"] != nil, variables["cursor"]?.stringValue == nil {
      variables.removeValue(forKey: "cursor")
    }
    for key in strippedEphemeralVariableKeys {
      variables.removeValue(forKey: key)
    }
    let canonicalVariables = try encodeCanonicalObject(variables, name: "variables")
    let canonicalFeatures = try rawValues["features"].map {
      try encodeCanonicalObject(decodeObject($0, name: "features"), name: "features")
    }
    let canonicalToggles = try rawValues["fieldToggles"].map {
      try encodeCanonicalObject(decodeObject($0, name: "fieldToggles"), name: "fieldToggles")
    }
    return SniffedTimelineCandidate(
      operationID: operationID,
      operationName: operationName,
      variablesJSON: canonicalVariables,
      featuresJSON: canonicalFeatures,
      fieldTogglesJSON: canonicalToggles,
      suggestedTitle: suggestedTitle(operationName: operationName, variables: variables),
      parameterSummary: summarizeVariables(variables))
  }

  public static func decodeObject(_ raw: String, name: String) throws -> [String: JSONValue] {
    let data = Data(raw.utf8)
    guard data.count <= CustomTimelineSource.maximumParameterUTF8Bytes else {
      throw CustomTimelineSourceError.parameterTooLarge(name)
    }
    guard let value = try? JSONDecoder().decode(JSONValue.self, from: data),
      let object = value.objectValue
    else {
      throw CustomTimelineSourceError.malformedJSONParameter(name)
    }
    return object
  }

  public static func encodeCanonicalObject(_ object: [String: JSONValue], name: String) throws
    -> String
  {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(JSONValue.object(object)),
      let text = String(data: data, encoding: .utf8)
    else {
      throw CustomTimelineSourceError.malformedJSONParameter(name)
    }
    guard data.count <= CustomTimelineSource.maximumParameterUTF8Bytes else {
      throw CustomTimelineSourceError.parameterTooLarge(name)
    }
    return text
  }

  private static func suggestedTitle(operationName: String, variables: [String: JSONValue])
    -> String
  {
    if let query = variables["rawQuery"]?.stringValue?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      !query.isEmpty
    {
      let prefix = String(query.unicodeScalars.prefix(36))
      return prefix
    }
    let words = CustomTimelineOperationPolicy.splitWords(operationName)
      .filter { $0 != "query" && $0 != "by" && $0 != "rest" && $0 != "id" }
      .map { $0.prefix(1).uppercased() + $0.dropFirst() }
    let base = words.isEmpty ? operationName : words.joined(separator: " ")
    for key in ["screen_name", "listId", "communityId", "topicId", "timelineId"] {
      if let value = variables[key]?.stringValue, !value.isEmpty {
        let short = String(value.unicodeScalars.prefix(18))
        let combined = "\(base) · \(short)"
        return String(combined.unicodeScalars.prefix(CustomTimelineSource.maximumTitleScalarCount))
      }
    }
    return String(base.unicodeScalars.prefix(CustomTimelineSource.maximumTitleScalarCount))
  }

  private static func summarizeVariables(_ variables: [String: JSONValue]) -> String {
    let priorityKeys = [
      "rawQuery", "product", "listId", "communityId", "topicId", "timelineId",
      "userId", "screen_name", "rankingMode", "count",
    ]
    var parts: [String] = []
    for key in priorityKeys {
      guard let value = variables[key] else { continue }
      if let summary = scalarSummary(value) {
        parts.append("\(key)=\(summary)")
      }
      if parts.count >= 4 { break }
    }
    if parts.isEmpty {
      for key in variables.keys.sorted() {
        guard let value = variables[key], let summary = scalarSummary(value) else { continue }
        parts.append("\(key)=\(summary)")
        if parts.count >= 3 { break }
      }
    }
    return parts.isEmpty ? "{}" : parts.joined(separator: ", ")
  }

  private static func scalarSummary(_ value: JSONValue) -> String? {
    switch value {
    case .string(let text):
      let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !clean.isEmpty else { return "\"\"" }
      return clean.unicodeScalars.count > 24
        ? String(clean.unicodeScalars.prefix(24)) + "…" : clean
    case .integer(let int):
      return String(int)
    case .bool(let flag):
      return flag ? "true" : "false"
    default:
      return nil
    }
  }
}

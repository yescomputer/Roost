public import Foundation
public import RoostIdentity

/// The four observed entry points of X's typeahead read. Each one fixes its own `src`,
/// `result_type` and optional `topic_type`; anything else is refused before a request exists.
public enum TypeaheadContext: String, Sendable, Equatable, Codable, CaseIterable {
  case mention
  case hashtag
  case searchBox
  case photoTagging

  /// The wire parameters observed for this entry point (2026-10-20).
  public struct Parameters: Sendable, Equatable {
    public let source: String
    public let resultType: String
    public let topicType: String?
    public let sendsContextText: Bool
    /// A mention keeps `@` out of the query; a hashtag keeps its leading `#`.
    public let stripsPrefix: Character?
    public init(
      source: String, resultType: String, topicType: String?, sendsContextText: Bool,
      stripsPrefix: Character?
    ) {
      self.source = source
      self.resultType = resultType
      self.topicType = topicType
      self.sendsContextText = sendsContextText
      self.stripsPrefix = stripsPrefix
    }
  }

  public var parameters: Parameters {
    switch self {
    case .mention:
      Parameters(
        source: "compose", resultType: "users", topicType: nil, sendsContextText: true,
        stripsPrefix: "@")
    case .hashtag:
      Parameters(
        source: "compose", resultType: "topics", topicType: "hashtag", sendsContextText: true,
        stripsPrefix: nil)
    case .searchBox:
      Parameters(
        source: "search_box", resultType: "cashtags,events,users,topics,lists", topicType: nil,
        sendsContextText: false, stripsPrefix: nil)
    case .photoTagging:
      Parameters(
        source: "compose_media_tagging", resultType: "users", topicType: nil,
        sendsContextText: false, stripsPrefix: "@")
    }
  }

  /// The exact query items this entry point sends besides the fixed `include_ext` flags.
  /// Nil for a query the observation did not cover (empty text, control characters, or a
  /// mention/hashtag prefix that does not match the entry point).
  public func query(for text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.utf8.count <= 64,
      !trimmed.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0)
      })
    else { return nil }
    let parameters = self.parameters
    if let prefix = parameters.stripsPrefix {
      guard trimmed.first == prefix, trimmed.count > 1 else { return nil }
      return String(trimmed.dropFirst())
    }
    if self == .hashtag, trimmed.first != "#" { return nil }
    return trimmed
  }
}

/// A user candidate. `mediaTagging` keeps X's three observed states apart: nil means the
/// response did not state the flag, so it is never treated as permission.
public struct TypeaheadUser: Sendable, Equatable, Codable, Identifiable {
  public let id: UserIdentity
  public let name: String
  public let username: String
  public let mediaTagging: Bool?
  public var avatarURL: URL? = nil
  public init?(
    id: UserIdentity, name: String?, username: String, mediaTagging: Bool?, avatarURL: URL? = nil
  ) {
    guard !id.userID.isEmpty, !username.isEmpty, username.count <= 15,
      username.utf8.allSatisfy({
        (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95
      })
    else { return nil }
    self.id = id
    let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.name = trimmed.isEmpty ? username : trimmed
    self.username = username
    self.mediaTagging = mediaTagging
    self.avatarURL = avatarURL
  }

  /// The conservative union of two observations: a refusal beats an unstated value, and an
  /// unstated value beats permission.
  public static func merge(_ earlier: Bool?, _ later: Bool?) -> Bool? {
    if earlier == false || later == false { return false }
    if earlier == true || later == true { return true }
    return nil
  }
}

/// A topic candidate. The observed key is `topic` and keeps the leading `#`.
public struct TypeaheadTopic: Sendable, Equatable, Codable, Identifiable {
  public var id: String { topic }
  public let topic: String
  public init?(topic: String) {
    let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.first == "#", trimmed.count > 1, trimmed.count <= 64,
      !trimmed.contains(where: { $0.isWhitespace })
    else { return nil }
    self.topic = trimmed
  }
}

/// One typeahead answer. Absent lists are empty; a malformed entry is dropped instead of being
/// shown as a different kind of candidate.
public struct TypeaheadResults: Sendable, Equatable, Codable {
  public let context: TypeaheadContext
  public let query: String
  public let users: [TypeaheadUser]
  public let topics: [TypeaheadTopic]
  public init(
    context: TypeaheadContext, query: String, users: [TypeaheadUser], topics: [TypeaheadTopic]
  ) {
    self.context = context
    self.query = query
    self.users = users
    self.topics = topics
  }
  public var isEmpty: Bool { users.isEmpty && topics.isEmpty }
}

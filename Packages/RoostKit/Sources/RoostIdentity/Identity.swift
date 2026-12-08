public import Foundation

/// Stable namespace for Roost's Keychain services, logs and test preferences.
public enum RoostAppIdentity {
  public static let namespace = "yes.computer.roost"

  public static func testNamespace(_ id: UUID) -> String {
    "\(namespace).tests.\(id.uuidString)"
  }
}

public enum Provider: String, Sendable, Codable { case x }

/// A stable storage identity. Session generations must never partition durable data.
public struct AccountID: Hashable, Sendable, Codable {
  public let provider: Provider
  public let userID: String

  public init(provider: Provider = .x, userID: String) {
    self.provider = provider
    self.userID = userID
  }
}

/// An account paired with its active session generation. Changing accounts or re-authenticating
/// advances `sessionGeneration` so in-flight page work and stale responses cannot commit into the
/// newer session.
public struct AccountRef: Hashable, Sendable, Codable {
  public let id: AccountID
  public let sessionGeneration: UInt64

  public init(id: AccountID, sessionGeneration: UInt64) {
    self.id = id
    self.sessionGeneration = sessionGeneration
  }
}

/// Logical trust domain for credentials. Credentials for one audience are never reused for another
/// even when requests share the same HTTP transport.
public enum Audience: String, Hashable, Sendable, Codable {
  case xWeb, xOAuth, xchat
}

public enum AuthMode: String, Hashable, Sendable, Codable {
  case cookie, bearerToken, anonymous
}

/// Handle to an account session's credential for a specific audience and auth mode. The revision
/// is the stored Cookie snapshot the session was granted at; Cookie rotations within the session
/// keep it, so request ownership is decided by the account's session generation. Cookies and the
/// CSRF token of one request still come from one consistent jar snapshot.
public struct CredentialRef: Hashable, Sendable, Codable {
  public let account: AccountRef
  public let audience: Audience
  public let mode: AuthMode
  public let revision: UInt64

  public init(account: AccountRef, audience: Audience, mode: AuthMode, revision: UInt64) {
    self.account = account
    self.audience = audience
    self.mode = mode
    self.revision = revision
  }
}

/// Complete cache, cursor and timeline scope. Changing account, timeline kind, owner, child tab,
/// sort order, filter, topic or topic exclusions creates a distinct identity that never shares
/// cursors or cached snapshots with another query.
public struct QueryIdentity: Hashable, Sendable, Codable {
  public let account: AccountID
  public let timeline: TimelineKind
  public let owner: String?
  public let child: String?
  public let sort: String
  public let filter: String
  public let topic: String?
  /// Opaque directory values before wire encoding. Order and repeated choices do not change
  /// the query; a different set must never share a timeline, cursor or cached snapshot.
  public let excludedTopicIDs: [String]
  public let version: Int

  public init(
    account: AccountID, timeline: TimelineKind, owner: String? = nil,
    child: String? = nil, sort: String = "latest", filter: String = "",
    topic: String? = nil, version: Int = 1, excludedTopicIDs: [String] = []
  ) {
    self.account = account
    self.timeline = timeline
    self.owner = owner
    self.child = child
    self.sort = sort
    self.filter = filter
    self.topic = topic
    self.excludedTopicIDs = Array(Set(excludedTopicIDs)).sorted()
    self.version = version
  }

  private enum CodingKeys: String, CodingKey {
    case account, timeline, owner, child, sort, filter, topic, version, excludedTopicIDs
  }

  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      account: try values.decode(AccountID.self, forKey: .account),
      timeline: try values.decode(TimelineKind.self, forKey: .timeline),
      owner: try values.decodeIfPresent(String.self, forKey: .owner),
      child: try values.decodeIfPresent(String.self, forKey: .child),
      sort: try values.decode(String.self, forKey: .sort),
      filter: try values.decode(String.self, forKey: .filter),
      topic: try values.decodeIfPresent(String.self, forKey: .topic),
      version: try values.decode(Int.self, forKey: .version),
      excludedTopicIDs: try values.decodeIfPresent([String].self, forKey: .excludedTopicIDs) ?? [])
  }

  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(account, forKey: .account)
    try values.encode(timeline, forKey: .timeline)
    try values.encodeIfPresent(owner, forKey: .owner)
    try values.encodeIfPresent(child, forKey: .child)
    try values.encode(sort, forKey: .sort)
    try values.encode(filter, forKey: .filter)
    try values.encodeIfPresent(topic, forKey: .topic)
    try values.encode(version, forKey: .version)
    // Queries without exclusions use the base identity.
    if !excludedTopicIDs.isEmpty { try values.encode(excludedTopicIDs, forKey: .excludedTopicIDs) }
  }
}

/// Opaque remote identity of a post. Kept distinct from timeline entries and screen occurrences so
/// the same post can appear multiple times across feeds without conflating mutations or seen state.
public struct PostIdentity: Hashable, Sendable, Codable {
  public let provider: Provider
  public let postID: String

  public init(provider: Provider = .x, postID: String) {
    self.provider = provider
    self.postID = postID
  }
}

/// Opaque remote identity of a user, independent of display name or handle.
public struct UserIdentity: Hashable, Sendable, Codable {
  public let provider: Provider
  public let userID: String
  public init(provider: Provider = .x, userID: String) {
    self.provider = provider
    self.userID = userID
  }
}

/// Identity of a timeline entry within a specific query.
public struct EntryIdentity: Hashable, Sendable, Codable {
  public let query: QueryIdentity
  public let entryID: String

  public init(query: QueryIdentity, entryID: String) {
    self.query = query
    self.entryID = entryID
  }
}

/// Identity of one post appearance at a specific timeline entry and sort position.
/// Separates content-level identity (`post`) from per-appearance exposure and seen tracking.
public struct OccurrenceIdentity: Hashable, Sendable, Codable {
  public let entry: EntryIdentity
  public let post: PostIdentity
  public let sortIndex: String
  public let childID: String?

  public init(entry: EntryIdentity, post: PostIdentity, sortIndex: String, childID: String? = nil) {
    self.entry = entry
    self.post = post
    self.sortIndex = sortIndex
    self.childID = childID
  }
}

public enum OwnershipError: Error, Sendable { case superseded }

/// Captured once before suspension; checked again immediately before committing.
public struct RequestLease: Hashable, Sendable, Codable {
  public let credential: CredentialRef
  public let queryGeneration: UInt64
  public let requestID: UUID

  public init(credential: CredentialRef, queryGeneration: UInt64, requestID: UUID = UUID()) {
    self.credential = credential
    self.queryGeneration = queryGeneration
    self.requestID = requestID
  }

  public func validate(current: CredentialRef, queryGeneration: UInt64) throws(OwnershipError) {
    guard credential == current, self.queryGeneration == queryGeneration else {
      throw .superseded
    }
  }
}

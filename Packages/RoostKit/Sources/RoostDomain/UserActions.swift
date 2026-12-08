public import RoostIdentity

public enum UserAction: String, Sendable, Codable, CaseIterable {
  case mute, unmute, block, unblock
  public var field: RelationshipField {
    switch self {
    case .mute, .unmute: .muted
    case .block, .unblock: .blocked
    }
  }
  public var desired: Bool { self == .mute || self == .block }
  public var contractID: String {
    switch self {
    case .block: "X-REST-05"
    case .unblock: "X-REST-06"
    case .mute: "X-REST-07"
    case .unmute: "X-REST-08"
    }
  }
}

public enum UserActionError: Error, Sendable { case unavailable, unconfirmed }

public struct UserActionResult: Sendable {
  public let relationship: UserRelationship
  public let cacheSaved: Bool
  public init(relationship: UserRelationship, cacheSaved: Bool) {
    self.relationship = relationship
    self.cacheSaved = cacheSaved
  }
}

/// A write is confirmed by X's identity-checked acknowledgement of the target user.
public protocol UserActionPerforming: Sendable {
  func change(_ action: UserAction, user: UserIdentity, owner: AccountRef) async throws
    -> UserActionResult
  /// Safe recovery after an ambiguous write: reads the current state without resending it.
  func refresh(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult
}

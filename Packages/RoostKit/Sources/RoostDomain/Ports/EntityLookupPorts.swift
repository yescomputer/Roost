import Foundation
public import RoostIdentity

/// Single-entity remote lookup that does not represent a paginated timeline.
public nonisolated enum EntityLookup: Hashable, Sendable {
  case userByID(UserIdentity)
  case userByUsername(String)
  case listHeader(String)
  case communityHeader(String)
  case replyCapabilities
  case card(PostIdentity)

  public init?(_ query: QueryIdentity) {
    guard query.version == 1, query.excludedTopicIDs.isEmpty, query.child == nil,
      query.sort == "latest", query.filter.isEmpty, query.topic == nil
    else { return nil }
    let owner = query.owner.flatMap { $0.isEmpty ? nil : $0 }
    switch query.timeline {
    case .userLookupID:
      guard let id = owner else { return nil }
      self = .userByID(UserIdentity(userID: id))
    case .userLookup:
      guard let username = owner else { return nil }
      self = .userByUsername(username)
    case .listHeader:
      guard let id = owner else { return nil }
      self = .listHeader(id)
    case .communityHeader:
      guard let id = owner else { return nil }
      self = .communityHeader(id)
    case .replyCapabilities:
      guard query.owner == nil else { return nil }
      self = .replyCapabilities
    case .card:
      guard let postID = owner else { return nil }
      self = .card(PostIdentity(postID: postID))
    default:
      return nil
    }
  }

  public func queryIdentity(account: AccountID) -> QueryIdentity {
    switch self {
    case .userByID(let user):
      QueryIdentity(account: account, timeline: .userLookupID, owner: user.userID)
    case .userByUsername(let username):
      QueryIdentity(account: account, timeline: .userLookup, owner: username)
    case .listHeader(let id):
      QueryIdentity(account: account, timeline: .listHeader, owner: id)
    case .communityHeader(let id):
      QueryIdentity(account: account, timeline: .communityHeader, owner: id)
    case .replyCapabilities:
      QueryIdentity(account: account, timeline: .replyCapabilities)
    case .card(let post):
      QueryIdentity(account: account, timeline: .card, owner: post.postID)
    }
  }
}

/// Executes a single-entity read directly without allocating a `TimelineStore` page slot.
public nonisolated protocol EntityLookupSource: Sendable {
  func lookup(_ target: EntityLookup, owner: AccountRef) async throws -> EntityDelta
}

extension TimelineLoadTicket {
  /// Constructs a single-shot refresh ticket for an out-of-band entity lookup without
  /// registering a `TimelineStore` slot.
  public nonisolated static func singleLookup(
    query: QueryIdentity, account: AccountRef
  ) throws -> TimelineLoadTicket {
    let binding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: query, account: account)
    return TimelineLoadTicket(
      binding: binding,
      requestID: UUID(),
      startedAt: .now,
      generation: 1,
      order: 1,
      conversationMuteObservation: try RequestObservationClock().begin(account),
      direction: .refresh,
      cursor: nil,
      target: nil,
      windowCheckpoint: nil,
      showLatest: false,
      replacesWindow: false)
  }
}

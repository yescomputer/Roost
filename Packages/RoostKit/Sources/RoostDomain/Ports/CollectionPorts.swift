public import Foundation
public import RoostIdentity

/// An observed Home pin. Topic tags use string identity in whole-set updates.
public nonisolated enum PinnedTimelineTarget: Sendable, Hashable, Codable {
  case community(String)
  case list(String)
  case tag(String)

  /// The `pinned_timeline_type` X's web client sends for this kind.
  public var pinnedType: String {
    switch self {
    case .community: "Community"
    case .list: "List"
    case .tag: "Tag"
    }
  }

  public var id: String {
    switch self {
    case .community(let id), .list(let id), .tag(let id): id
    }
  }
}

/// Pins a list or a community to the account's Home, or replaces the pinned set; returning
/// means X confirmed it.
public nonisolated protocol PinnedTimelinesChanging: Sendable {
  func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws
  /// The timelines that stay pinned, in order; the rest are unpinned.
  func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws
}

/// Follows or stops following a list; returning means X confirmed it. X unpins a list the
/// account stops following.
public nonisolated protocol ListFollowChanging: Sendable {
  func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws
}

/// Joins or leaves open communities, or requests moderator approval. Returning means X
/// confirmed the requested state; an approval request does not confer membership.
public nonisolated protocol CommunityMembershipChanging: Sendable {
  var requestsAvailable: Bool { get }
  func setMember(_ desired: Bool, community: String, owner: AccountRef) async throws
  func requestToJoin(answer: String, community: String, owner: AccountRef) async throws
}

extension CommunityMembershipChanging {
  public nonisolated var requestsAvailable: Bool { false }
  public nonisolated func requestToJoin(answer: String, community: String, owner: AccountRef)
    async throws
  {
    throw PublishingError.unavailable
  }
}

public struct ListAppearanceRead: Sendable, Equatable {
  public let value: ListAppearance
  public let observation: RequestObservation?
  public init(value: ListAppearance, observation: RequestObservation?) {
    self.value = value
    self.observation = observation
  }
}

public protocol ListAppearanceReading: Sendable {
  func read(_ listID: String, owner: AccountRef, fresh: Bool) async throws -> ListAppearanceRead
}

public protocol ListMuting: ListAppearanceReading {
  func changeMuting(_ enabled: Bool, listID: String, owner: AccountRef) async -> PostActionResult<
    ListAppearanceRead
  >
}

public protocol ListBannerChanging: ListAppearanceReading {
  func pending(listID: String, owner: AccountRef) async throws -> ListBannerReceipt?
  func changeBanner(_ file: URL?, listID: String, owner: AccountRef) async -> PostActionResult<
    ListAppearanceRead
  >
  /// An explicit user choice after a fresh read, never a replay of the saved intent.
  func useCurrent(listID: String, owner: AccountRef) async throws -> ListAppearanceRead
}

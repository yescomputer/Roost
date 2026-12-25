public import Foundation
public import RoostIdentity

public enum ActionConfirmationLevel: String, Sendable, Equatable { case ack, readBack }

public enum PostActionOutcome: Sendable, Equatable {
  case confirmed(ActionConfirmationLevel)
  case notSent(FailureCategory)
  case refused([Int])
  case unknown
}

public struct PostActionResult<Value: Sendable & Equatable>: Sendable, Equatable {
  public let attempt: UUID
  public let outcome: PostActionOutcome
  public let dispatched: Bool
  public let value: Value?
  public let observation: RequestObservation?
  /// A local scheduler delay before dispatch. It never authorizes an automatic retry.
  public let localRetryAfter: Duration?
  public init(
    attempt: UUID = UUID(), outcome: PostActionOutcome, dispatched: Bool, value: Value? = nil,
    observation: RequestObservation? = nil, localRetryAfter: Duration? = nil
  ) {
    self.attempt = attempt
    self.outcome = outcome
    self.dispatched = dispatched
    self.value = value
    self.observation = observation
    self.localRetryAfter = localRetryAfter
  }
}

public protocol ProfileDetailsReading: Sendable {
  func about(_ target: UserIdentity, username: String, owner: AccountRef) async throws
    -> AccountAbout
  func followingContext(_ target: UserIdentity, cursor: String?, owner: AccountRef) async throws
    -> FollowingContextPage
}

public protocol ConversationMuting: Sendable {
  func change(_ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef)
    async -> PostActionResult<Bool>
  func retry(_ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef)
    async -> PostActionResult<Bool>
  func muteState(_ conversation: PostIdentity, owner: AccountRef) async -> PostActionResult<Bool>?
}

extension ConversationMuting {
  public func retry(
    _ muted: Bool, post: PostIdentity, conversation: PostIdentity, owner: AccountRef
  ) async -> PostActionResult<Bool> {
    await change(muted, post: post, conversation: conversation, owner: owner)
  }
  public func muteState(_ conversation: PostIdentity, owner: AccountRef) async -> PostActionResult<
    Bool
  >? { nil }
}

public protocol PostAnalyticsReading: Sendable {
  /// `createdAt` is the post's known creation time, which bounds the analytics window; without
  /// it the post is read once to find it.
  func analytics(_ post: PostIdentity, createdAt: Date?, owner: AccountRef) async throws
    -> PostAnalytics
}

public struct ProfileRelationshipRead: Sendable, Equatable {
  public let value: ProfileRelationship
  public let observation: RequestObservation?
  public init(value: ProfileRelationship, observation: RequestObservation?) {
    self.value = value
    self.observation = observation
  }
}

public protocol ProfileRelationshipReading: Sendable {
  func relationship(_ target: UserIdentity, owner: AccountRef, fresh: Bool) async throws
    -> ProfileRelationshipRead
}

public protocol ProfileRelationshipChanging: ProfileRelationshipReading {
  func changeReposts(_ enabled: Bool, target: UserIdentity, owner: AccountRef) async
    -> PostActionResult<ProfileRelationshipRead>
}

public struct FeedbackPosition: Sendable, Hashable {
  public let binding: TimelineBinding
  public let generation: UInt64
  public let entryID: String
  public let childID: String?
  public init(binding: TimelineBinding, generation: UInt64, entryID: String, childID: String? = nil)
  {
    self.binding = binding
    self.generation = generation
    self.entryID = entryID
    self.childID = childID
  }
}

public struct FeedbackState: Sendable, Equatable {
  public let position: FeedbackPosition
  public let tree: TimelineFeedback
  public var stack: [String]
  public var result: PostActionResult<Bool>?
  public var uncertain = false
  public var restored: Bool? = nil
  public var lastConfirmation: String? = nil
  /// The post the confirmed feedback belongs to, independent of this page's entry IDs.
  public var subject: PostIdentity? = nil
  public init(
    position: FeedbackPosition, tree: TimelineFeedback, stack: [String] = [],
    result: PostActionResult<Bool>? = nil
  ) {
    self.position = position
    self.tree = tree
    self.stack = stack
    self.result = result
  }
  public var current: TimelineFeedback.Action? { stack.last.flatMap { tree.actions[$0] } }
  public var choices: [TimelineFeedback.Action] {
    (current?.childKeys ?? tree.roots).compactMap { tree.actions[$0] }
  }
}

public protocol TimelineFeedbackServing: Sendable {
  func state(_ position: FeedbackPosition) async -> FeedbackState?
  func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool)
    async -> FeedbackState?
  /// Whether `state(_:)` could return more than an untouched tree for this appearance. Answered
  /// without suspending so a row scrolling into view can skip the restore entirely.
  nonisolated func mayHaveState(_ position: FeedbackPosition) -> Bool
}

extension TimelineFeedbackServing {
  public nonisolated func mayHaveState(_ position: FeedbackPosition) -> Bool { true }
}

public nonisolated protocol PostReportPreparing: Sendable {
  func prepare(_ target: PostManagementTarget) async throws -> PostReportPage
}

/// Narrow execution-refresh port used by feedback adapters without depending on `RoostApplication`.
public nonisolated protocol TimelineExecutionRefreshing: Sendable {
  func refreshForExecution(_ binding: TimelineBinding) async throws
}

/// Narrow relationship-read port used by user-action adapters without depending on `RoostApplication`.
public nonisolated protocol UserRelationshipReading: Sendable {
  func relationship(
    user: UserIdentity, owner: AccountRef, notBefore: ContinuousClock.Instant?
  ) async throws -> UserActionResult
  /// Installs a field an acknowledged write confirmed, without reading the user again.
  func confirm(
    _ field: RelationshipField, value: Bool, user: UserIdentity, owner: AccountRef
  ) async throws -> UserActionResult
}

extension UserRelationshipReading {
  public func relationship(user: UserIdentity, owner: AccountRef) async throws -> UserActionResult {
    try await relationship(user: user, owner: owner, notBefore: nil)
  }
}

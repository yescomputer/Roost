public import Foundation
public import RoostIdentity

public struct ExploreRead<Value: Sendable & Equatable>: Sendable, Equatable {
  public let value: Value
  public let observation: RequestObservation?
  public let blocked: Bool
  public init(value: Value, observation: RequestObservation?, blocked: Bool = false) {
    self.value = value
    self.observation = observation
    self.blocked = blocked
  }
}

public protocol ExploreDiscovering: Sendable {
  func overview(owner: AccountRef) async throws -> ExploreRead<ExploreOverview>
  func story(_ id: String, owner: AccountRef) async throws -> ExploreRead<ExploreStory>
}

public enum ExploreSetting: String, Sendable, CaseIterable {
  case currentLocation = "use_current_location"
  case personalizedTrends = "use_personalized_trends"
}

public enum ExplorePlacesRecovery: Sendable, Equatable {
  case unavailable, awaitingRead, available, conflict
}

public protocol ExploreSettingsChanging: Sendable {
  var writableFields: Set<String> { get }
  func read(owner: AccountRef, fresh: Bool) async throws -> ExploreRead<ExploreSettings>
  func locations(prefix: String, owner: AccountRef) async throws -> ExploreLocationSelection
  func change(_ field: ExploreSetting, to value: Bool, owner: AccountRef) async -> PostActionResult<
    ExploreSettings
  >
  func select(
    _ location: ExploreLocation, from selection: ExploreLocationSelection, owner: AccountRef
  ) async -> PostActionResult<ExploreSettings>
  func clearPlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings>
  func restorePlaces(owner: AccountRef) async -> PostActionResult<ExploreSettings>
  func placesRecovery(owner: AccountRef, matching value: ExploreSettings?) async
    -> ExplorePlacesRecovery
  func retain(_ owners: Set<AccountRef>) async
}

public struct TrendFeedbackState: Sendable, Equatable {
  public let id: UUID
  public let owner: AccountRef
  public let identity: ExploreTrend.Identity
  public var position: FeedbackPosition
  public var menu: TrendFeedbackMenu
  public var selectedKey: String?
  public var hidden = false
  public var retired = false
  public var undoing = false
  public var restored: Bool?
  public var result: PostActionResult<Bool>?
  public init(
    id: UUID = UUID(), owner: AccountRef, identity: ExploreTrend.Identity,
    position: FeedbackPosition, menu: TrendFeedbackMenu
  ) {
    self.id = id
    self.owner = owner
    self.identity = identity
    self.position = position
    self.menu = menu
  }
}

public protocol TrendFeedbackServing: Sendable {
  var available: Bool { get }
  func prepare(_ position: FeedbackPosition) async -> TrendFeedbackState?
  func submit(_ id: UUID, key: String, owner: AccountRef) async -> TrendFeedbackState?
  func undo(_ id: UUID, owner: AccountRef) async -> TrendFeedbackState?
  func retry(_ id: UUID, owner: AccountRef) async -> TrendFeedbackState?
  func retain(_ owners: Set<AccountRef>) async
}

public nonisolated protocol SnoozeTopicSource: Sendable {
  func read(owner: AccountRef) async throws -> [SnoozeTopic]
}

/// Server completion through X-REST-24. The entry point fixes the parameters; a text the
/// observation did not cover is refused before a request exists.
public nonisolated protocol TypeaheadSearching: Sendable {
  func typeahead(context: TypeaheadContext, text: String, owner: AccountRef) async throws
    -> TypeaheadResults
}

/// X's own GIF search. Both reads are reviewed records; the cursor is passed back unchanged.
public nonisolated protocol GifSearching: Sendable {
  func category(_ category: GifCategory, owner: AccountRef) async throws -> GifPage
  func search(_ query: String, cursor: String?, owner: AccountRef) async throws -> GifPage
}

public nonisolated protocol MentionSuggesting: Sendable {
  /// Reads only the captured account's saved users. Implementations must not send a request.
  func mentionSuggestions(prefix: String, owner: AccountRef) async throws -> [MentionCandidate]
}

public protocol SearchLanguageReading: Sendable {
  func languages(owner: AccountRef) async throws -> [SupportedLanguage]
}

public struct SearchSafetyRead: Sendable, Equatable {
  public let value: SearchSafety
  public let observation: RequestObservation?
  public init(value: SearchSafety, observation: RequestObservation?) {
    self.value = value
    self.observation = observation
  }
}

public protocol SearchSafetyReading: Sendable {
  func read(owner: AccountRef, fresh: Bool) async throws -> SearchSafetyRead
}

public protocol SearchSafetyChanging: SearchSafetyReading {
  func change(_ setting: SearchSafetySetting, enabled: Bool, owner: AccountRef) async
    -> PostActionResult<SearchSafetyRead>
}

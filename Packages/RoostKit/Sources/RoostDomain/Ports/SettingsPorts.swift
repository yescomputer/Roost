public import Foundation
public import RoostIdentity

public struct NotificationFilterRead<Value: Sendable & Equatable>: Sendable, Equatable {
  public let value: Value
  public let observation: RequestObservation?
  public init(value: Value, observation: RequestObservation?) {
    self.value = value
    self.observation = observation
  }
}

public protocol NotificationSettingsChanging: Sendable {
  func quality(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<Bool>
  func advanced(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<
    AdvancedNotificationFilters
  >
  func joined(owner: AccountRef) async throws -> [JoinedCommunity]
  func community(_ id: String, owner: AccountRef) async throws -> CommunityNotificationSettings
  func changeQuality(_ value: Bool, owner: AccountRef) async -> PostActionResult<Bool>
  func changeAdvanced(_ field: AdvancedNotificationFilter, value: Bool, owner: AccountRef) async
    -> PostActionResult<AdvancedNotificationFilters>
}

public protocol MutedKeywordManaging: Sendable {
  func read(owner: AccountRef, fresh: Bool) async throws -> NotificationFilterRead<[MutedKeyword]>
  func discouraged(owner: AccountRef) async throws -> [String]
  func pending(owner: AccountRef) async throws -> MutedKeywordReceipt?
  func retiredIDs(owner: AccountRef) async throws -> Set<String>
  func needsReview(owner: AccountRef) async throws -> Bool
  func change(
    _ operation: MutedKeywordOperation, intent: MutedKeywordIntent,
    target: MutedKeyword?, owner: AccountRef
  ) async -> PostActionResult<[MutedKeyword]>
  func resolve(candidateID: String?, owner: AccountRef) async throws
}

public nonisolated protocol SensitiveMediaSettingsReading: Sendable {
  func read(owner: AccountRef) async throws -> SensitiveMediaSettings
}

public protocol SensitiveMediaSettingsChanging: SensitiveMediaSettingsReading {
  func change(_ enabled: Bool, owner: AccountRef) async -> PostActionResult<SensitiveMediaSettings>
  func pending(owner: AccountRef) async throws -> SensitiveSettingsAttempt?
}

extension SensitiveMediaSettingsChanging {
  public func pending(owner: AccountRef) async throws -> SensitiveSettingsAttempt? { nil }
}

public nonisolated protocol AppUpdateChecking: Sendable {
  func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome
}

/// Why a GitHub rule file could not be pinned to a commit.
public nonisolated enum GitHubLookupFailure: Error, Sendable, Equatable {
  case invalidFile
  /// The repository, ref or path does not exist, or the repository is private.
  case notFound
  /// The path names a folder, a symbolic link or a submodule.
  case notAFile
  case empty
  case tooLarge
  /// GitHub answered with a redirect, usually for a renamed repository; it is not followed.
  case moved
  case rateLimited
  case network
  case unexpectedResponse
  case cancelled
}

/// Why adding or updating a rule list left the previous rules in place.
public nonisolated enum RuleListFailure: Error, Sendable, Equatable {
  case lookup(GitHubLookupFailure)
  case verification(FilterBundleFailure)
}

public nonisolated protocol FilterRuleListFetching: Sendable {
  /// Resolves the file's ref to one commit and describes the file there as a pinned manifest.
  func pin(_ file: GitHubRuleFile, source: FilterRuleSource) async -> Result<
    FilterRuleBundleManifest, GitHubLookupFailure
  >
  /// Downloads the pinned resources and checks their size and Git hash before compiling them.
  func verify(_ manifest: FilterRuleBundleManifest, now: Date) async -> Result<
    VerifiedFilterBundle, FilterBundleFailure
  >
}

/// Why fetching the public hardlabor.ai handle list left the previous copy in place.
public nonisolated enum HardLaborFetchFailure: Error, Sendable, Equatable {
  case empty
  case tooLarge
  case rateLimited
  case network
  case unexpectedResponse
  case cancelled
}

public nonisolated protocol HardLaborListFetching: Sendable {
  /// Fetches the public list of hard-labor handles without sending any X account credentials.
  func fetchListed(now: Date) async -> Result<HardLaborListedSnapshot, HardLaborFetchFailure>
}

/// Allocated file bytes, measured independently. An unreadable component is unknown, not zero.
public nonisolated struct CacheStorageUsage: Sendable, Equatable {
  public let pagesBytes: Int?
  public let mediaBytes: Int?
  public let translationsBytes: Int?
  public init(pagesBytes: Int?, mediaBytes: Int?, translationsBytes: Int? = 0) {
    self.pagesBytes = pagesBytes.flatMap { $0 >= 0 ? $0 : nil }
    self.mediaBytes = mediaBytes.flatMap { $0 >= 0 ? $0 : nil }
    self.translationsBytes = translationsBytes.flatMap { $0 >= 0 ? $0 : nil }
  }
  public var totalBytes: Int? {
    guard let pagesBytes, let mediaBytes, let translationsBytes else { return nil }
    let first = pagesBytes.addingReportingOverflow(mediaBytes)
    guard !first.overflow else { return nil }
    let second = first.partialValue.addingReportingOverflow(translationsBytes)
    return second.overflow ? nil : second.partialValue
  }
}

/// What one maintenance pass removed. Each cache keeps its own interval; one that ran recently
/// reports itself skipped.
public nonisolated struct CacheMaintenanceReport: Sendable, Equatable {
  public let timelineFiles: Int?
  public let mediaEntries: Int?
  public let seenOccurrences: Int
  public let failures: Int
  public init(timelineFiles: Int?, mediaEntries: Int?, seenOccurrences: Int, failures: Int) {
    self.timelineFiles = timelineFiles
    self.mediaEntries = mediaEntries
    self.seenOccurrences = seenOccurrences
    self.failures = failures
  }
}

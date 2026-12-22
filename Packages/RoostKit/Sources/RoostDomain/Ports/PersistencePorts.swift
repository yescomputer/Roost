public import Foundation
public import RoostIdentity

// MARK: - Preferences

public enum PreferenceError: Error, Sendable {
  case wrongScope, invalidValue, superseded, unsupportedVersion, changed
}

public protocol PreferenceStoring: Sendable {
  func synchronize(_ owner: AccountRef) async
  func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot
  func write(_ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?)
    async throws -> PreferenceSnapshot
  func apply(_ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?)
    async throws -> PreferenceSnapshot
}

extension PreferenceStoring {
  public func apply(
    _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
  ) async throws -> PreferenceSnapshot {
    throw PreferenceError.unsupportedVersion
  }
}

// MARK: - Search History

public enum SearchHistoryError: Error, Sendable {
  case invalidTerm, superseded, unsupportedVersion, sequenceExhausted
}

public protocol SearchHistoryStoring: Sendable {
  func synchronize(_ owner: AccountRef) async
  func read(owner: AccountRef) async throws -> [RecentSearch]
  func record(_ term: String, filter: SearchResultFilter, owner: AccountRef) async throws
    -> [RecentSearch]
  func clear(owner: AccountRef) async throws
  /// Removes one recent search (with any older row for the same term) and returns the rest.
  func remove(_ id: UUID, owner: AccountRef) async throws -> [RecentSearch]
}

// MARK: - Filter Rules

public enum FilterRuleStoreError: Error, Sendable, Equatable {
  /// The row was written by a newer Roost; it is kept and never overwritten.
  case unsupportedVersion
  case invalidSource
}

/// An account's stored rules. Unreadable rows are listed by source so the rest still apply.
public struct StoredFilterRules: Sendable, Equatable {
  public let local: [FilterRule]
  public let bundles: [VerifiedFilterBundle]
  public let unreadableSources: [String]
  public let keywords: [KeywordFilterScope: KeywordFilterList]
  public let hardLabor: HardLaborFilterList
  public init(
    local: [FilterRule], bundles: [VerifiedFilterBundle], unreadableSources: [String],
    keywords: [KeywordFilterScope: KeywordFilterList] = [:],
    hardLabor: HardLaborFilterList = .initial
  ) {
    self.local = local
    self.bundles = bundles
    self.unreadableSources = unreadableSources
    self.keywords = keywords
    self.hardLabor = hardLabor
  }
}

public protocol FilterRuleStoring: Sendable {
  func read(owner: AccountRef) async throws -> StoredFilterRules
  func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws
  func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws
  func removeBundle(_ source: String, owner: AccountRef) async throws
  func saveKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef)
    async throws
  func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws
}

extension FilterRuleStoring {
  public func saveHardLabor(_ list: HardLaborFilterList, owner: AccountRef) async throws {}
}

// MARK: - Reading History & Exposure

public enum ReadingHistoryKind: String, Sendable, Codable, CaseIterable {
  case text, photo, gif, video, article, unknown
}

public enum ReadingHistoryStatus: String, Sendable, Codable {
  case saved, missing, unavailable, deleted
}

/// A local reading summary, without credentials, raw responses or media bytes/URLs.
public struct ReadingHistoryContent: Sendable, Codable, Equatable {
  public let text: String?
  public let authorName: String?
  public let authorHandle: String?
  public let kinds: Set<ReadingHistoryKind>
  public let language: String?
  public let isReply: Bool?
  /// What a post without words is about: its article's or link card's title, else the site.
  public let linkTitle: String?
  public init(
    text: String?, authorName: String?, authorHandle: String?, kinds: Set<ReadingHistoryKind>,
    language: String? = nil, isReply: Bool? = nil, linkTitle: String? = nil
  ) {
    self.text = text
    self.authorName = authorName
    self.authorHandle = authorHandle
    self.kinds = kinds
    self.language = language
    self.isReply = isReply
    self.linkTitle = linkTitle
  }
}

public struct ReadingHistoryEntry: Sendable, Equatable, Identifiable {
  public let id: PostIdentity
  public let lastObservedAt: Date
  public let observationOrder: Int64
  public let content: ReadingHistoryContent?
  public let status: ReadingHistoryStatus
  public init(
    id: PostIdentity, lastObservedAt: Date, observationOrder: Int64,
    content: ReadingHistoryContent?, status: ReadingHistoryStatus
  ) {
    self.id = id
    self.lastObservedAt = lastObservedAt
    self.observationOrder = observationOrder
    self.content = content
    self.status = status
  }
}

public struct ReadingHistoryQuery: Sendable, Equatable {
  public var text: String = ""
  public var kind: ReadingHistoryKind?
  public var since: Date?
  public init(text: String = "", kind: ReadingHistoryKind? = nil, since: Date? = nil) {
    self.text = text
    self.kind = kind
    self.since = since
  }
}

public struct ReadingHistoryTicket: Sendable {
  package let owner: AccountRef
  package let revision: UUID
  package let startedAt: Date
  package init(owner: AccountRef, revision: UUID, startedAt: Date) {
    self.owner = owner
    self.revision = revision
    self.startedAt = startedAt
  }
}

public struct ReadingHistoryCursor: Sendable {
  package let revision: UUID
  package let query: ReadingHistoryQuery
  package let order: Int64
  package let ceiling: Int64
  package init(revision: UUID, query: ReadingHistoryQuery, order: Int64, ceiling: Int64) {
    self.revision = revision
    self.query = query
    self.order = order
    self.ceiling = ceiling
  }
}

public struct ReadingHistoryPage: Sendable {
  public let entries: [ReadingHistoryEntry]
  public let next: ReadingHistoryCursor?
  public let retentionDays: Int
  public let unreadableCount: Int
  public init(
    entries: [ReadingHistoryEntry], next: ReadingHistoryCursor?, retentionDays: Int,
    unreadableCount: Int
  ) {
    self.entries = entries
    self.next = next
    self.retentionDays = retentionDays
    self.unreadableCount = unreadableCount
  }
}

public enum ReadingHistoryError: Error { case superseded, invalid, changed }

public protocol ReadingHistoryStoring: Sendable {
  func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) async throws
    -> [ReadingHistoryEntry]
  func read(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) async throws -> ReadingHistoryPage
  func delete(_ post: PostIdentity?, owner: AccountRef, now: Date) async throws
  func setRetention(days: Int, owner: AccountRef, now: Date) async throws
  func ticket(owner: AccountRef, startedAt: Date) async throws -> ReadingHistoryTicket?
  func updateStatuses(_ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef)
    async throws
}

extension ReadingHistoryStoring {
  public func ticket(owner: AccountRef, startedAt: Date = Date()) async throws
    -> ReadingHistoryTicket?
  {
    nil
  }

  public func updateStatuses(_ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef)
    async throws
  {}
}

public enum SeenError: Error, Sendable {
  case invalidPolicy, wrongOwner, superseded, corruptRecord, capacity, sequenceExhausted
}

public struct SeenPolicy: Sendable {
  /// Local durable truth has no remote freshness TTL; reads never update observation order.
  public let retention: TimeInterval
  public let cleanupInterval: TimeInterval
  public let maximumOccurrences: Int
  public let maximumEvents: Int
  public static let standard = SeenPolicy(
    retention: 90 * 86_400, cleanupInterval: 86_400,
    maximumOccurrences: 100_000, maximumEvents: 200_000)
  public init(
    retention: TimeInterval, cleanupInterval: TimeInterval,
    maximumOccurrences: Int, maximumEvents: Int
  ) {
    self.retention = retention
    self.cleanupInterval = cleanupInterval
    self.maximumOccurrences = maximumOccurrences
    self.maximumEvents = maximumEvents
  }
  package func validate() throws {
    guard [retention, cleanupInterval].allSatisfy({ $0.isFinite && $0 >= 0 }),
      maximumOccurrences > 0, maximumEvents > 0
    else { throw SeenError.invalidPolicy }
  }
}

public struct SeenOccurrence: Sendable, Equatable {
  public let identity: OccurrenceIdentity
  public let lastObservedAt: Date
  public let observationOrder: Int64
  public let exposures: Int64
  public init(
    identity: OccurrenceIdentity, lastObservedAt: Date, observationOrder: Int64, exposures: Int64
  ) {
    self.identity = identity
    self.lastObservedAt = lastObservedAt
    self.observationOrder = observationOrder
    self.exposures = exposures
  }
}

public struct SeenSnapshot: Sendable {
  public let occurrences: [SeenOccurrence]
  public let corruptRecords: Int
  public init(occurrences: [SeenOccurrence], corruptRecords: Int) {
    self.occurrences = occurrences
    self.corruptRecords = corruptRecords
  }
}

public struct SeenReceipt: Sendable, Equatable {
  public let observationID: UUID
  public let observationOrder: Int64
  public let duplicate: Bool
  public init(observationID: UUID, observationOrder: Int64, duplicate: Bool) {
    self.observationID = observationID
    self.observationOrder = observationOrder
    self.duplicate = duplicate
  }
}

public struct SeenCleanup: Sendable, Equatable {
  public let occurrences: Int
  public let events: Int
  public let skipped: Bool
  public init(occurrences: Int, events: Int, skipped: Bool) {
    self.occurrences = occurrences
    self.events = events
    self.skipped = skipped
  }
}

/// History is recorded only for an exposure that began after the last clear or retention
/// change: either a ticket captured when the exposure began, or just its start time, which the
/// store checks against the policy inside the batch transaction.
public struct SeenHistoryObservation: Sendable {
  public let event: SeenObservation
  public let content: ReadingHistoryContent?
  public let ticket: ReadingHistoryTicket?
  public let startedAt: Date?
  public init(
    event: SeenObservation, content: ReadingHistoryContent?, ticket: ReadingHistoryTicket?
  ) {
    self.event = event
    self.content = content
    self.ticket = ticket
    startedAt = ticket?.startedAt
  }
  public init(event: SeenObservation, content: ReadingHistoryContent?, startedAt: Date?) {
    self.event = event
    self.content = content
    ticket = nil
    self.startedAt = startedAt
  }
}

public protocol SeenStoring: Sendable {
  var readingHistoryStore: any ReadingHistoryStoring { get }
  func observe(_ batch: [SeenHistoryObservation]) async throws -> [SeenReceipt]
}

// MARK: - Drafts, Threads, Attachments & Unsent

public enum DraftError: Error, Sendable, Equatable {
  case superseded, changed, wrongOwner, unsupportedTarget, notFound
}

public protocol DraftStoring: Sendable {
  func validateOwner(_ owner: AccountRef) async throws
  func drafts(owner: AccountRef) async throws -> DraftBatch
  /// One ordinary post draft, or nil when absent, unreadable, or part of a thread.
  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft?
  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft
  @discardableResult
  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment]
}

public enum AttachmentError: Error, Sendable, Equatable {
  /// The picked file could not be read while access lasted; picking it again can recover.
  case sourceUnavailable
  case invalidReference
  case storageFailed
}

public protocol AttachmentStoring: Sendable {
  func importFile(from source: URL, owner: AccountID, contentType: String?) throws
    -> DraftAttachment
  func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  /// Takes a file the caller owns, such as a picker's temporary copy, by moving it into the
  /// account's directory instead of copying it again. The source is consumed either way.
  func importFile(movingFrom source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL
  func remove(_ attachment: DraftAttachment, owner: AccountID) throws
  func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws
  func removeAccount(_ owner: AccountID) throws
  func synchronize(_ owners: Set<AccountRef>)
  func synchronize(_ owners: Set<AccountRef>, revision: UInt64)
  func beginRemoval(_ owner: AccountID)
  func drainAndRemoveAccount(_ owner: AccountID) async throws
}

extension AttachmentStoring {
  public func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    try importFile(from: source, owner: owner.id, contentType: contentType)
  }

  public func importFile(movingFrom source: URL, owner: AccountRef, contentType: String?) throws
    -> DraftAttachment
  {
    defer { try? FileManager.default.removeItem(at: source) }
    return try importFile(from: source, owner: owner, contentType: contentType)
  }

  public func synchronize(_ owners: Set<AccountRef>) {}
  public func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
    synchronize(owners)
  }
  public func beginRemoval(_ owner: AccountID) {}
  public func drainAndRemoveAccount(_ owner: AccountID) async throws {
    try removeAccount(owner)
  }
}

/// Authoritatively gates, drains, and removes durable per-account receipt ledgers during account
/// removal.
public protocol AccountReceiptRemoving: Sendable {
  func removeAccount(_ owner: AccountID) throws
  func synchronize(_ owners: Set<AccountRef>, revision: UInt64)
  func beginRemoval(_ owner: AccountID)
  func drainAndRemoveAccount(_ owner: AccountID) async throws
}

extension AccountReceiptRemoving {
  public func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {}
  public func beginRemoval(_ owner: AccountID) {}
  public func drainAndRemoveAccount(_ owner: AccountID) async throws {
    try removeAccount(owner)
  }
}

public enum ThreadDraftError: Error, Sendable, Equatable {
  case linkedItem, invalid, busy, uncertain
}

/// A process lease held in the shared persistence actor. A caller cannot manufacture one.
/// The durable CreateTweet journal remains the authority after a process restart.
public struct ThreadRunGrant: Sendable, Equatable {
  public let groupID: UUID
  public let owner: AccountRef
  package let token: UUID
  package init(groupID: UUID, owner: AccountRef) {
    self.groupID = groupID
    self.owner = owner
    token = UUID()
  }
}

public protocol ThreadDraftStoring: Sendable {
  func read(_ id: UUID, owner: AccountRef) async throws -> ThreadDraft
  func save(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadDraft
  func save(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) async throws -> ThreadDraft
  func delete(_ draft: ThreadDraft, owner: AccountRef) async throws -> [DraftAttachment]
}

public protocol UnsentPublicationPersisting: Sendable {
  func stage(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws -> Draft
  func begin(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws -> Draft
  func update(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft
  func release(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft
  /// Revokes only an exact original claim when its caller proved zero dispatches.
  func releaseUndispatched(
    _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID?
  ) async throws -> Draft
  func prepareCleanup(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft
  func complete(_ receipt: UnsentPublication, owner: AccountRef) async throws
}

extension UnsentPublicationPersisting {
  public func stage(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws
    -> Draft
  {
    var ready = receipt
    ready.phase = .ready
    return try await begin(ready, draft: draft, owner: owner)
  }

  public func releaseUndispatched(
    _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID? = nil
  ) async throws -> Draft {
    try await release(receipt, owner: owner)
  }
}

// MARK: - Media Layout Lock & List Banner Files

public struct MediaLayoutDimensions: Codable, Sendable, Equatable {
  public let width: Int
  public let height: Int
  public let updatedAt: Date

  public init(width: Int, height: Int, updatedAt: Date = Date()) {
    self.width = width
    self.height = height
    self.updatedAt = updatedAt
  }

  public var aspectRatio: Double? {
    guard (1...65_535).contains(width), (1...65_535).contains(height) else { return nil }
    return Double(width) / Double(height)
  }
}

public enum MediaLayoutKey {
  public static func digest(for resourceKey: String) -> String {
    Data(resourceKey.utf8).sha256Hex
  }
}

public protocol MediaLayoutLockStoring: Sendable {
  func snapshot(account: AccountID?) async -> [String: Double]
  @discardableResult
  func record(width: Int, height: Int, for resourceKey: String, owner: AccountRef?, now: Date)
    async throws -> Double?
}

extension MediaLayoutLockStoring {
  @discardableResult
  public func record(
    width: Int, height: Int, for resourceKey: String, owner: AccountRef?
  ) async throws -> Double? {
    try await record(width: width, height: height, for: resourceKey, owner: owner, now: Date())
  }
}

public protocol ListBannerFileStoring: Sendable {
  func begin(owner: AccountRef) throws -> UUID
  func withDirectory<Value>(
    _ id: UUID, owner: AccountRef, operation: (URL) throws -> Value
  ) throws -> Value
  func discard(_ id: UUID, owner: AccountRef) throws
}

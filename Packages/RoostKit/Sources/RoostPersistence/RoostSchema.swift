import Foundation
import RoostDomain
import RoostIdentity
import SwiftData

/// The one SwiftData schema. Models are edited in place: SwiftData migrates added and removed
/// models and properties when the store opens. A change it cannot infer ships with a one-time
/// conversion in the same change, which is deleted once the stores it served have run it.
enum RoostSchema {
  static var models: [any PersistentModel.Type] {
    [
      AccountRecord.self, LoginJournalRecord.self, SeenRecord.self, SeenEventRecord.self,
      SeenSequenceRecord.self, MediaCacheEntry.self, MediaCacheSequence.self,
      PreferenceRecord.self, DraftRecord.self, FilterRuleRecord.self, UploadTaskRecord.self,
      SearchTokenRecord.self, ReadingHistoryRecord.self, ReadingHistoryPolicyRecord.self,
      CustomTimelineSourceRecord.self,
    ]
  }
}

@Model
final class AccountRecord {
  #Unique<AccountRecord>([\.key])
  var recordID: UUID
  var key: String
  var provider: String
  var userID: String
  var contextID: UUID
  var displayName: String?
  var username: String?
  var generation: String
  var cookieRevision: String
  var vaultRevision: String
  var vaultIncarnation: UUID
  var revision: UUID
  var pendingRemoval: Bool

  init(_ data: AccountRowData) {
    recordID = data.recordID
    key = data.key
    provider = data.provider
    userID = data.userID
    contextID = data.contextID
    displayName = data.displayName
    username = data.username
    generation = data.generation
    cookieRevision = data.cookieRevision
    vaultRevision = data.vaultRevision
    vaultIncarnation = data.vaultIncarnation
    revision = data.revision
    pendingRemoval = data.pendingRemoval
  }

  func apply(_ data: AccountRowData) {
    key = data.key
    provider = data.provider
    userID = data.userID
    contextID = data.contextID
    displayName = data.displayName
    username = data.username
    generation = data.generation
    cookieRevision = data.cookieRevision
    vaultRevision = data.vaultRevision
    vaultIncarnation = data.vaultIncarnation
    revision = data.revision
    pendingRemoval = data.pendingRemoval
  }
}

@Model
final class LoginJournalRecord {
  #Unique<LoginJournalRecord>([\.contextID])
  var contextID: UUID
  var accountKey: String
  var accountData: Data
  var previous: Data?
  var installedRevision: UUID?
  var phase: String

  init(contextID: UUID, accountKey: String, accountData: Data, previous: Data?) {
    self.contextID = contextID
    self.accountKey = accountKey
    self.accountData = accountData
    self.previous = previous
    phase = LoginCommitPhase.prepared.rawValue
  }
}

@Model
final class SeenRecord {
  #Unique<SeenRecord>([\.key])
  #Index<SeenRecord>([\.accountKey, \.observationOrder], [\.accountKey, \.postKey])
  var key: String
  var accountKey: String
  var postKey: String
  var occurrenceData: Data
  var lastObservedAt: Date
  var observationOrder: Int64
  var pendingThrough: Int64 = 0
  var acknowledgedThrough: Int64 = 0
  var exposures: Int64 = 1
  init(
    key: String, accountKey: String, postKey: String, occurrenceData: Data, date: Date,
    order: Int64
  ) {
    self.key = key
    self.accountKey = accountKey
    self.postKey = postKey
    self.occurrenceData = occurrenceData
    lastObservedAt = date
    observationOrder = order
  }
}

@Model
final class SeenEventRecord {
  #Unique<SeenEventRecord>([\.eventID])
  #Index<SeenEventRecord>([\.accountKey, \.observationOrder])
  var eventID: UUID
  var accountKey: String
  var occurrenceKey: String
  var observedAt: Date
  var observationOrder: Int64
  init(_ event: SeenObservation, key: String, order: Int64) {
    eventID = event.id
    accountKey = event.owner.id.storageKey
    occurrenceKey = key
    observedAt = event.observedAt
    observationOrder = order
  }
}

@Model
final class SeenSequenceRecord {
  #Unique<SeenSequenceRecord>([\.accountKey])
  var accountKey: String
  var value: Int64 = 0
  var lastCleanup: Date?
  init(accountKey: String) { self.accountKey = accountKey }
}

@Model
final class MediaCacheEntry {
  #Unique<MediaCacheEntry>([\.key])
  #Index<MediaCacheEntry>([\.namespace], [\.accessOrder])
  var key: String
  var namespace: String
  var blob: String
  var byteCount: Int64
  var storedAt: Date
  var expiresAt: Date
  var accessOrder: Int64
  init(
    key: String, namespace: String, blob: String, byteCount: Int64, storedAt: Date,
    expiresAt: Date, accessOrder: Int64
  ) {
    self.key = key
    self.namespace = namespace
    self.blob = blob
    self.byteCount = byteCount
    self.storedAt = storedAt
    self.expiresAt = expiresAt
    self.accessOrder = accessOrder
  }
}

@Model
final class MediaCacheSequence {
  #Unique<MediaCacheSequence>([\.key])
  var key: String = "media"
  var value: Int64 = 0
  var lastCleanup: Date?
  init() {}
}

@Model
final class PreferenceRecord {
  #Unique<PreferenceRecord>([\.key])
  #Index<PreferenceRecord>([\.scope])
  var key: String
  var scope: String
  var name: String
  var formatVersion: Int
  var payload: Data
  var revision: UUID
  init(key: String, scope: String, name: String, formatVersion: Int, payload: Data) {
    self.key = key
    self.scope = scope
    self.name = name
    self.formatVersion = formatVersion
    self.payload = payload
    revision = UUID()
  }
}

/// User data, not cache: nothing in cache cleanup or account removal deletes these rows.
@Model
final class DraftRecord {
  #Unique<DraftRecord>([\.draftID])
  #Index<DraftRecord>([\.accountKey])
  var draftID: UUID
  var accountKey: String
  var formatVersion: Int
  var payload: Data
  var updatedAt: Date
  var revision: UUID
  init(
    draftID: UUID, accountKey: String, formatVersion: Int, payload: Data, updatedAt: Date,
    revision: UUID
  ) {
    self.draftID = draftID
    self.accountKey = accountKey
    self.formatVersion = formatVersion
    self.payload = payload
    self.updatedAt = updatedAt
    self.revision = revision
  }
}

/// An account's filter rules: its local list, or one verified external bundle per source. They
/// are account preferences, so account removal deletes them in the same save.
@Model
final class FilterRuleRecord {
  #Unique<FilterRuleRecord>([\.key])
  #Index<FilterRuleRecord>([\.accountKey])
  var key: String
  var accountKey: String
  var sourceID: String
  var formatVersion: Int
  var payload: Data
  var revision: UUID
  var updatedAt: Date
  init(
    key: String, accountKey: String, sourceID: String, formatVersion: Int, payload: Data,
    revision: UUID, updatedAt: Date
  ) {
    self.key = key
    self.accountKey = accountKey
    self.sourceID = sourceID
    self.formatVersion = formatVersion
    self.payload = payload
    self.revision = revision
    self.updatedAt = updatedAt
  }
}

/// A resumable media upload (MEDIA-07). One row per account and task, updated after every step
/// the server confirmed. The manifest is a versioned value: a row this build cannot read is
/// treated as absent and replaced, never guessed at.
@Model
final class UploadTaskRecord {
  #Unique<UploadTaskRecord>([\.accountKey, \.taskID])
  #Index<UploadTaskRecord>([\.accountKey])
  var taskID: UUID
  var accountKey: String
  var formatVersion: Int
  var manifest: Data
  var createdAt: Date
  var updatedAt: Date
  init(
    taskID: UUID, accountKey: String, formatVersion: Int, manifest: Data, createdAt: Date,
    updatedAt: Date
  ) {
    self.taskID = taskID
    self.accountKey = accountKey
    self.formatVersion = formatVersion
    self.manifest = manifest
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }
}

/// A journal backup contains metadata only; no Cookie or token payload can enter this schema.
struct AccountRowData: Codable {
  let recordID: UUID
  let key: String
  let provider: String
  let userID: String
  let contextID: UUID
  let displayName: String?
  let username: String?
  let generation: String
  let cookieRevision: String
  let vaultRevision: String
  let vaultIncarnation: UUID
  var revision: UUID
  var pendingRemoval: Bool

  init(_ metadata: AccountMetadata) {
    recordID = UUID()
    key = metadata.registration.id.storageKey
    provider = metadata.registration.id.provider.rawValue
    userID = metadata.registration.id.userID
    contextID = metadata.registration.loginContextID
    displayName = metadata.registration.displayName
    username = metadata.registration.username
    generation = String(metadata.credential.account.sessionGeneration)
    cookieRevision = String(metadata.credential.revision)
    vaultRevision = String(metadata.vaultVersion.revision)
    vaultIncarnation = metadata.vaultVersion.incarnation
    revision = metadata.revision
    pendingRemoval = metadata.pendingRemoval
  }

  init(_ row: AccountRecord) {
    recordID = row.recordID
    key = row.key
    provider = row.provider
    userID = row.userID
    contextID = row.contextID
    displayName = row.displayName
    username = row.username
    generation = row.generation
    cookieRevision = row.cookieRevision
    vaultRevision = row.vaultRevision
    vaultIncarnation = row.vaultIncarnation
    revision = row.revision
    pendingRemoval = row.pendingRemoval
  }

  func metadata() throws -> AccountMetadata {
    guard let provider = Provider(rawValue: provider), !userID.isEmpty,
      let generation = UInt64(generation), let cookieRevision = UInt64(cookieRevision),
      cookieRevision > 0,
      let vaultRevision = UInt64(vaultRevision), vaultRevision > 0
    else { throw PersistenceError.corruptRecord }
    let id = AccountID(provider: provider, userID: userID)
    guard key == id.storageKey else { throw PersistenceError.corruptRecord }
    return AccountMetadata(
      registration: AccountRegistration(
        id: id, loginContextID: contextID, displayName: displayName, username: username),
      credential: CredentialRef(
        account: AccountRef(id: id, sessionGeneration: generation), audience: .xWeb, mode: .cookie,
        revision: cookieRevision),
      vaultVersion: CredentialVersion(incarnation: vaultIncarnation, revision: vaultRevision),
      revision: revision, pendingRemoval: pendingRemoval)
  }
}

@Model final class ReadingHistoryRecord {
  #Unique<ReadingHistoryRecord>([\.accountKey, \.postKey])
  #Index<ReadingHistoryRecord>([\.accountKey, \.observationOrder])
  var accountKey: String
  var postKey: String
  var identity: Data
  var content: Data?
  var searchText: String = ""
  var kinds: String = "|unknown|"
  var status: String = "missing"
  var observedAt: Date
  var observationOrder: Int64
  init(accountKey: String, postKey: String, identity: Data, date: Date, order: Int64) {
    self.accountKey = accountKey
    self.postKey = postKey
    self.identity = identity
    observedAt = date
    observationOrder = order
  }
}

@Model final class ReadingHistoryPolicyRecord {
  #Unique<ReadingHistoryPolicyRecord>([\.accountKey])
  var accountKey: String
  var retentionDays: Int = 90
  var revision: UUID = UUID()
  var changedAt: Date = Date.distantPast
  init(accountKey: String) { self.accountKey = accountKey }
}

@Model
final class CustomTimelineSourceRecord {
  #Unique<CustomTimelineSourceRecord>([\.accountKey, \.sourceID])
  #Index<CustomTimelineSourceRecord>([\.accountKey])
  var sourceID: UUID
  var accountKey: String
  var formatVersion: Int
  var payload: Data
  var createdAt: Date
  var updatedAt: Date
  init(
    sourceID: UUID, accountKey: String, formatVersion: Int, payload: Data,
    createdAt: Date, updatedAt: Date
  ) {
    self.sourceID = sourceID
    self.accountKey = accountKey
    self.formatVersion = formatVersion
    self.payload = payload
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }
}

public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Durable drafts, stored apart from every cache. Cache cleanup keeps them; removing an account
/// deletes that account's drafts and local attachments.
public struct DraftStore: DraftStoring {
  let persistence: PersistenceActor
  #if DEBUG
    var debugPublications: DebugPublicationObserver?
    public func observingPublications(_ observer: @escaping DebugPublicationObserver) -> Self {
      var copy = self
      copy.debugPublications = observer
      return copy
    }
    func notifyPublicationAcknowledged(_ receipt: DraftPublicationReceipt, post: PostIdentity)
      async throws
    {
      try await debugPublications?(.acknowledged(receipt, post))
    }
    func notifyPublicationCompleted(_ receipt: DraftPublicationReceipt) async throws {
      try await debugPublications?(.completed(receipt))
    }
  #else
    func notifyPublicationAcknowledged(_ receipt: DraftPublicationReceipt, post: PostIdentity)
      async throws
    {}
    func notifyPublicationCompleted(_ receipt: DraftPublicationReceipt) async throws {}
  #endif
  public init(persistence: PersistenceActor) { self.persistence = persistence }

  public func synchronize(_ owner: AccountRef) async { await persistence.synchronizeDrafts(owner) }
  /// Checks the captured session before accepting a file loaded outside the draft store.
  public func validateOwner(_ owner: AccountRef) async throws {
    try await persistence.validateDraftOwner(owner)
  }
  public func drafts(owner: AccountRef) async throws -> DraftBatch {
    try await persistence.readDrafts(owner: owner)
  }
  /// One ordinary post draft by identity, without decoding the account's other drafts. Thread
  /// items, unreadable rows, and another account's rows read as absent.
  public func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await persistence.readDraft(id, owner: owner)
  }
  /// `draft.revision` is the revision the editor started from; nil creates a new draft.
  public func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await persistence.saveDraft(draft, owner: owner)
  }
  @discardableResult
  public func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws
    -> [DraftAttachment]
  {
    try await persistence.deleteDraft(id, revision: revision, owner: owner)
  }
  /// Drops a pending attempt that provably never reached transport.
  public func abandonPublication(
    _ id: UUID, attempt: UUID, owner: AccountRef
  ) async throws -> Draft {
    try await persistence.abandonDraftPublication(id, attempt: attempt, owner: owner)
  }
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    try await persistence.retainDrafts(accounts)
  }
}

extension DraftRecord {
  /// `formatVersion` only tells the two row kinds apart: 7 is a thread's ordered manifest and
  /// every other value is a post draft payload. Writers store `draftFormat` for drafts.
  static let threadManifestFormat = 7
  static let draftFormat = 16
  var isThreadManifest: Bool { formatVersion == Self.threadManifestFormat }
}

/// One post draft. Optional fields are omitted when absent, so a payload without a newer field
/// still decodes; readers check only the invariants below, never a per-feature version.
struct DraftPayload: Codable {
  let target: DraftTarget
  let text: String
  let attachments: [DraftAttachment]
  var poll: DraftPoll? = nil
  var preparedPollCard: PreparedPollCard? = nil
  var publication: DraftPublicationReceipt? = nil
  var threadID: UUID? = nil
  var options: DraftPostOptions? = nil
  var videoSource: DraftVideoSource? = nil
  var unsent: UnsentPublication? = nil
  var effectiveOptions: DraftPostOptions { options ?? .default }
  var hasWarnings: Bool { allAttachments.contains { !$0.sensitiveWarnings.isEmpty } }

  var allAttachments: [DraftAttachment] { attachments + (poll?.choices.compactMap(\.image) ?? []) }
  /// The reviewed creation shape this payload records; the receipt scope depends on it.
  var mediaIntent: DraftCreationIntent {
    if videoSource != nil { return .sourceVideo }
    if allAttachments.contains(where: \.isRemote) { return .remoteGif }
    if allAttachments.contains(where: { !$0.tags.isEmpty }) { return .taggedPhotos }
    return .plain
  }
  var hasMediaEdits: Bool { allAttachments.contains { $0.edit != nil } }

  func validatePollIdentity() throws {
    if let community = target.communityDestination {
      guard community.isValid, threadID == nil, poll == nil else {
        throw PersistenceError.corruptRecord
      }
    }
    guard Set(allAttachments.map(\.id)).count == allAttachments.count else {
      throw PersistenceError.corruptRecord
    }
    // One remote GIF at most, exactly one creation intent, and no tags on media that cannot
    // carry them: a payload that says otherwise cannot be read back faithfully.
    guard allAttachments.filter(\.isRemote).count <= 1,
      allAttachments.allSatisfy({ attachment in
        attachment.isRemote || !attachment.relativePath.isEmpty
      }),
      allAttachments.allSatisfy({ attachment in
        attachment.tags.isEmpty || attachment.canTagPeople
      })
    else { throw PersistenceError.corruptRecord }
    let intentCount = [
      videoSource != nil, allAttachments.contains(where: \.isRemote),
      allAttachments.contains(where: { !$0.tags.isEmpty }),
    ].filter { $0 }.count
    // A thread item keeps a source through save and cold read; the thread preflight refuses
    // publishing it. Only mixing two creation intents in one payload is corrupt.
    guard intentCount <= 1 else { throw PersistenceError.corruptRecord }
    if let poll, Set(poll.choices.map(\.id)).count != poll.choices.count {
      throw PersistenceError.corruptRecord
    }
    guard allAttachments.allSatisfy({ $0.edit?.isValid(for: $0.contentType) ?? true }),
      poll?.choices.contains(where: { $0.image?.edit != nil }) != true
    else { throw PersistenceError.corruptRecord }
  }

  /// Invalidate cached successes atomically with the new intent. Even Undo clears an upload:
  /// the earlier media may represent an edited export rather than the original pixels.
  func changedMediaTasks(from previous: DraftPayload) throws -> Set<UUID> {
    var changed: Set<UUID> = []
    for next in allAttachments {
      if let old = previous.allAttachments.first(where: { $0.id == next.id }),
        old.edit != next.edit || old.relativePath != next.relativePath
          || old.sensitiveWarnings != next.sensitiveWarnings
      {
        guard next.upload == nil else { throw PersistenceError.corruptRecord }
        changed.insert(next.id)
      }
    }
    return changed
  }
}

extension PersistenceActor {
  func synchronizeDrafts(_ owner: AccountRef) {
    if owner.sessionGeneration > (draftGenerations[owner.id] ?? 0) {
      draftGenerations[owner.id] = owner.sessionGeneration
    }
  }

  func validateDraftOwner(_ owner: AccountRef) throws {
    try Task.checkCancellation()
    guard owner.sessionGeneration >= (draftGenerations[owner.id] ?? 0) else {
      throw DraftError.superseded
    }
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    guard let row = try modelContext.fetch(descriptor).first, !row.pendingRemoval,
      let generation = UInt64(row.generation), owner.sessionGeneration >= generation
    else {
      throw DraftError.superseded
    }
    synchronizeDrafts(owner)
  }

  func draftRow(_ id: UUID) throws -> DraftRecord? {
    var descriptor = FetchDescriptor<DraftRecord>(
      predicate: #Predicate { $0.draftID == id })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }

  /// Keep receipts still referenced by another draft. An unreadable neighboring draft cannot
  /// prove that an attachment is unreferenced, so cleanup is deliberately deferred in that case.
  func unreferencedAttachments(
    of row: DraftRecord, keeping: Set<UUID> = []
  ) throws -> Set<UUID> {
    guard let previous = try? storedDraftAttachments(row) else { return [] }
    var removed = Set(previous.map(\.id)).subtracting(keeping)
    guard !removed.isEmpty else { return [] }
    let key = row.accountKey
    let others = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
    for other in others where other.draftID != row.draftID {
      guard let attachments = try? storedDraftAttachments(other) else { return [] }
      removed.subtract(attachments.map(\.id))
    }
    return removed
  }

  private func decode(_ rows: [DraftRecord]) -> DraftBatch {
    var drafts: [Draft] = []
    var threads: [ThreadDraft] = []
    var unreadable: [UnreadableDraft] = []
    for row in rows {
      let owner = AccountID(storageKey: row.accountKey)
      if row.isThreadManifest {
        if let thread = try? readThreadRow(row) {
          threads.append(thread)
        } else {
          unreadable.append(UnreadableDraft(id: row.draftID, owner: owner))
        }
        continue
      }
      guard let owner, let body = try? draftPayload(row) else {
        unreadable.append(UnreadableDraft(id: row.draftID, owner: owner))
        continue
      }
      // Items stay inside their group, including orphaned groups. A broken link never
      // becomes an independent post in the ordinary composer.
      if let threadID = body.threadID {
        if !rows.contains(where: { $0.draftID == threadID && $0.isThreadManifest }) {
          unreadable.append(UnreadableDraft(id: row.draftID, owner: owner))
        }
        continue
      }
      drafts.append(
        Draft(
          id: row.draftID, owner: owner, target: body.target, text: body.text,
          attachments: body.attachments, poll: body.poll,
          updatedAt: row.updatedAt, revision: row.revision,
          options: body.effectiveOptions, videoSource: body.videoSource, unsent: body.unsent))
    }
    return DraftBatch(
      drafts: drafts.sorted {
        $0.updatedAt != $1.updatedAt
          ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
      },
      unreadable: unreadable.sorted { $0.id.uuidString < $1.id.uuidString },
      threads: threads.sorted { $0.updatedAt > $1.updatedAt })
  }

  func readDrafts(owner: AccountRef) throws -> DraftBatch {
    try validateDraftOwner(owner)
    let key = owner.id.storageKey
    return decode(
      try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key })))
  }

  func readDraft(_ id: UUID, owner: AccountRef) throws -> Draft? {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id), row.accountKey == owner.id.storageKey,
      !row.isThreadManifest, let body = try? draftPayload(row), body.threadID == nil
    else { return nil }
    return Draft(
      id: row.draftID, owner: owner.id, target: body.target, text: body.text,
      attachments: body.attachments, poll: body.poll,
      updatedAt: row.updatedAt, revision: row.revision,
      options: body.effectiveOptions, videoSource: body.videoSource, unsent: body.unsent)
  }

  func saveDraft(_ draft: Draft, owner: AccountRef) throws -> Draft {
    try validateDraftOwner(owner)
    guard draft.owner == owner.id else { throw DraftError.wrongOwner }
    guard draft.threadID == nil else { throw ThreadDraftError.linkedItem }
    // Community media and its metadata warning were not observed together.
    guard
      draft.target.communityDestination == nil
        || draft.allAttachments.allSatisfy({ $0.sensitiveWarnings.isEmpty })
    else { throw DraftError.unsupportedTarget }
    var body = DraftPayload(
      target: draft.target, text: draft.text, attachments: draft.attachments, poll: draft.poll,
      videoSource: draft.videoSource)
    try body.validatePollIdentity()
    let needsOptions = !draft.options.isDefault || body.hasWarnings
    body.options = needsOptions ? draft.options : nil
    let revision = UUID()
    do {
      if let row = try draftRow(draft.id) {
        guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
        // A row that does not read is never overwritten by an edit.
        let previous = try draftPayload(row)
        guard
          previous.unsent == nil
            || (previous.unsent?.phase == .ready && previous.unsent?.auxiliary == false)
        else { throw DraftPublicationError.uncertain }
        guard previous.threadID == nil else { throw ThreadDraftError.linkedItem }
        guard row.revision == draft.revision else { throw DraftError.changed }
        guard previous.publication?.verificationPending != true else {
          throw DraftPublicationError.unconfirmed
        }
        guard
          previous.publication == nil
            || (previous.target.communityDestination == nil
              && body.target.communityDestination == nil)
        else { throw DraftPublicationError.unconfirmed }
        // An ordinary edit never acknowledges an uncertain request or erases a confirmed post.
        body.publication = previous.publication
        body.preparedPollCard = body.poll != nil ? previous.preparedPollCard : nil
        let payload = try JSONEncoder().encode(body)
        let removed = try unreferencedAttachments(
          of: row, keeping: Set(draft.allAttachments.map(\.id)))
        try deleteUploadRows(
          forDraftAttachments: removed.union(body.changedMediaTasks(from: previous)), owner: owner)
        row.formatVersion = DraftRecord.draftFormat
        row.payload = payload
        row.updatedAt = draft.updatedAt
        row.revision = revision
      } else {
        guard draft.revision == nil else { throw DraftError.notFound }
        modelContext.insert(
          DraftRecord(
            draftID: draft.id, accountKey: owner.id.storageKey,
            formatVersion: DraftRecord.draftFormat,
            payload: try JSONEncoder().encode(body), updatedAt: draft.updatedAt,
            revision: revision))
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    var saved = draft
    saved.revision = revision
    return saved
  }

  func deleteDraft(_ id: UUID, revision: UUID, owner: AccountRef) throws -> [DraftAttachment] {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    guard row.revision == revision else { throw DraftError.changed }
    let body = try draftPayload(row)
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard body.unsent?.locksSending != true else { throw DraftPublicationError.uncertain }
    if let receipt = body.publication, receipt.post == nil {
      throw DraftPublicationError.uncertain
    }
    // Files still referenced by another row are never returned for deletion.
    let unreferenced = try unreferencedAttachments(of: row)
    let files = body.allAttachments.filter { unreferenced.contains($0.id) }
    do {
      try deleteUploadRows(forDraftAttachments: unreferenced, owner: owner)
      modelContext.delete(row)
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    return files
  }

  func deleteDraftRowsForRemovedAccount(_ account: AccountID) throws {
    let key = account.storageKey
    let rows = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
    for row in rows { modelContext.delete(row) }
    draftGenerations.removeValue(forKey: account)
  }

  func retainDrafts(_ accounts: Set<AccountID>) throws {
    let keys = Set(accounts.map(\.storageKey))
    var changed = false
    for row in try modelContext.fetch(FetchDescriptor<DraftRecord>())
    where !keys.contains(row.accountKey) {
      modelContext.delete(row)
      changed = true
    }
    if changed {
      do { try modelContext.saveRecordingFailure() } catch {
        modelContext.rollback()
        throw error
      }
    }
  }
}

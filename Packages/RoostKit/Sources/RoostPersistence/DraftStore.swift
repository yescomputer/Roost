public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Durable drafts, stored apart from every cache. Cache cleanup keeps them; removing an account
/// deletes that account's drafts and local attachments.
public struct DraftStore: DraftStoring {
  package let persistence: PersistenceActor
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
  /// Reads and decodes the account's draft list from a detached task with structured
  /// cancellation propagation so SwiftData's model executor never runs list reads on MainActor.
  public func drafts(owner: AccountRef) async throws -> DraftBatch {
    try await persistence.runDetached {
      try $0.readDrafts(owner: owner)
    }
  }
  /// One ordinary post draft by identity, without decoding the account's other drafts. Thread
  /// items, unreadable rows, and another account's rows read as absent.
  public func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await persistence.runDetached {
      try $0.readDraft(id, owner: owner)
    }
  }
  /// `draft.revision` is the revision the editor started from; nil creates a new draft.
  public func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await persistence.runDetached {
      try $0.saveDraft(draft, owner: owner)
    }
  }
  @discardableResult
  public func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws
    -> [DraftAttachment]
  {
    try await persistence.runDetached {
      try $0.deleteDraft(id, revision: revision, owner: owner)
    }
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
    var previousByID: [UUID: DraftAttachment] = [:]
    previousByID.reserveCapacity(previous.allAttachments.count)
    for attachment in previous.allAttachments {
      previousByID[attachment.id] = attachment
    }
    return try changedMediaTasks(comparing: previousByID)
  }

  func changedMediaTasks(comparing previousByID: [UUID: DraftAttachment]) throws -> Set<UUID> {
    var changed: Set<UUID> = []
    for next in allAttachments {
      if let old = previousByID[next.id],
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
  /// Runs a persistence call inside a detached task with structured cancellation propagation so
  /// SwiftData's model executor never borrows the caller's MainActor thread.
  nonisolated func runDetached<T: Sendable>(
    _ operation: @escaping @Sendable (isolated PersistenceActor) throws -> T
  ) async throws -> T {
    try Task.checkCancellation()
    let persistence = self
    let task = Task.detached(priority: Task.currentPriority) {
      try await operation(persistence)
    }
    return try await withTaskCancellationHandler {
      try await task.value
    } onCancel: {
      task.cancel()
    }
  }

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

  /// Both callers validate the thread's unique item IDs before the lookup. Include other
  /// accounts here so a conflicting UUID cannot be inserted as a new child.
  func draftRows(_ ids: [UUID]) throws -> [UUID: DraftRecord] {
    guard !ids.isEmpty else { return [:] }
    guard ids.count <= ThreadDraft.maximumItems else { throw PersistenceError.corruptRecord }
    if ids.count == 1, let id = ids.first {
      guard let row = try draftRow(id) else { return [:] }
      return [id: row]
    }
    return try indexDraftRows(
      modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { ids.contains($0.draftID) })))
  }

  func indexDraftRows(_ rows: [DraftRecord]) -> [UUID: DraftRecord] {
    var rowsByID: [UUID: DraftRecord] = [:]
    rowsByID.reserveCapacity(rows.count)
    for row in rows where rowsByID[row.draftID] == nil {
      rowsByID[row.draftID] = row
    }
    return rowsByID
  }

  /// Keep receipts still referenced by another draft. An unreadable neighboring draft cannot
  /// prove that an attachment is unreferenced, so cleanup is deliberately deferred in that case.
  func unreferencedAttachments(
    of row: DraftRecord,
    keeping: Set<UUID> = [],
    previousAttachments: [DraftAttachment]? = nil
  ) throws -> Set<UUID> {
    let previous: [DraftAttachment]
    if let previousAttachments {
      previous = previousAttachments
    } else {
      guard let decoded = try? storedDraftAttachments(row) else { return [] }
      previous = decoded
    }
    let removed = Set(previous.map(\.id)).subtracting(keeping)
    guard !removed.isEmpty else { return [] }
    let key = row.accountKey
    let others = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
    return try unreferencedAttachments(from: removed, excluding: [row.draftID], among: others)
  }

  func decodedDraftPayload(
    _ row: DraftRecord,
    cache: inout [UUID: Result<DraftPayload, any Error>]
  ) throws -> DraftPayload {
    let id = row.draftID
    if let cached = cache[id] { return try cached.get() }
    let result = Result { try draftPayload(row) }
    cache[id] = result
    return try result.get()
  }

  /// Evaluates attachment references across one fetched account snapshot, reusing indexed rows
  /// and single-scope decoded payloads while preserving full read validation of every row.
  func unreferencedAttachments(
    from candidates: Set<UUID>,
    excluding excludedIDs: Set<UUID>,
    among rows: [DraftRecord]
  ) throws -> Set<UUID> {
    try Task.checkCancellation()
    var remaining = candidates
    guard !remaining.isEmpty else { return [] }
    recordDraftNeighborScan()
    let rowsByID = indexDraftRows(rows)
    var payloads: [UUID: Result<DraftPayload, any Error>] = [:]
    payloads.reserveCapacity(rows.count)
    for row in rows where !excludedIDs.contains(row.draftID) {
      try Task.checkCancellation()
      if row.isThreadManifest {
        guard (try? readThreadRow(row, rowsByID: rowsByID, payloadCache: &payloads)) != nil else {
          return []
        }
        continue
      }
      guard let body = try? decodedDraftPayload(row, cache: &payloads) else { return [] }
      remaining.subtract(body.allAttachments.map(\.id))
      if remaining.isEmpty { return [] }
    }
    return remaining
  }

  private func decode(_ rows: [DraftRecord], owner: AccountRef) throws -> DraftBatch {
    try Task.checkCancellation()
    let rowsByID = indexDraftRows(rows)
    var payloads: [UUID: Result<DraftPayload, any Error>] = [:]
    payloads.reserveCapacity(rows.count)
    var drafts: [Draft] = []
    var threads: [ThreadDraft] = []
    var unreadable: [UnreadableDraft] = []
    var receiptDraftIDs: Set<UUID> = []
    var confirmedReplyIDs: Set<UUID> = []
    for row in rows {
      try Task.checkCancellation()
      let rowOwner = AccountID(storageKey: row.accountKey)
      if row.isThreadManifest {
        if let thread = try? readThreadRow(row, rowsByID: rowsByID, payloadCache: &payloads) {
          threads.append(thread)
          if let nextItem = thread.nextItem,
            let body = try? payloads[nextItem.id]?.get(),
            body.publication != nil
          {
            receiptDraftIDs.insert(nextItem.id)
          }
        } else {
          unreadable.append(UnreadableDraft(id: row.draftID, owner: rowOwner))
        }
        continue
      }
      guard let rowOwner, let body = try? decodedDraftPayload(row, cache: &payloads) else {
        unreadable.append(UnreadableDraft(id: row.draftID, owner: rowOwner))
        continue
      }
      // Items stay inside their group, including orphaned groups. A broken link never
      // becomes an independent post in the ordinary composer.
      if let threadID = body.threadID {
        if rowsByID[threadID]?.isThreadManifest != true {
          unreadable.append(UnreadableDraft(id: row.draftID, owner: rowOwner))
        }
        continue
      }
      if case .reply = body.target, body.publication?.post != nil {
        confirmedReplyIDs.insert(row.draftID)
      }
      if body.publication != nil {
        receiptDraftIDs.insert(row.draftID)
      }
      drafts.append(
        Draft(
          id: row.draftID, owner: rowOwner, target: body.target, text: body.text,
          attachments: body.attachments, poll: body.poll,
          updatedAt: row.updatedAt, revision: row.revision,
          options: body.effectiveOptions, videoSource: body.videoSource, unsent: body.unsent))
    }
    try Task.checkCancellation()
    return DraftBatch(
      drafts: drafts.sorted {
        $0.updatedAt != $1.updatedAt
          ? $0.updatedAt > $1.updatedAt : $0.id.uuidString < $1.id.uuidString
      },
      unreadable: unreadable.sorted { $0.id.uuidString < $1.id.uuidString },
      threads: threads.sorted { $0.updatedAt > $1.updatedAt },
      publicationSnapshot: DraftBatchPublicationSnapshot(
        storeID: ObjectIdentifier(self), owner: owner, receiptDraftIDs: receiptDraftIDs,
        confirmedReplyIDs: confirmedReplyIDs))
  }

  func readDrafts(owner: AccountRef) throws -> DraftBatch {
    recordDraftActorEntry()
    try validateDraftOwner(owner)
    let key = owner.id.storageKey
    return try decode(
      try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key })),
      owner: owner)
  }

  func readDraft(_ id: UUID, owner: AccountRef) throws
    -> Draft?
  {
    recordDraftActorEntry()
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

  func saveDraft(_ draft: Draft, owner: AccountRef) throws
    -> Draft
  {
    recordDraftActorEntry()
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
        let changed = try body.changedMediaTasks(from: previous)
        let payload = try JSONEncoder().encode(body)
        let removed = try unreferencedAttachments(
          of: row, keeping: Set(draft.allAttachments.map(\.id)),
          previousAttachments: previous.allAttachments)
        try deleteUploadRows(forDraftAttachments: removed.union(changed), owner: owner)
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

  func deletableDraft(_ row: DraftRecord, revision: UUID, owner: AccountRef) throws -> DraftPayload
  {
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    guard row.revision == revision else { throw DraftError.changed }
    let body = try draftPayload(row)
    guard body.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard body.unsent?.locksSending != true else { throw DraftPublicationError.uncertain }
    if let receipt = body.publication, receipt.post == nil {
      throw DraftPublicationError.uncertain
    }
    return body
  }

  func deleteDraft(
    _ id: UUID, revision: UUID, owner: AccountRef
  ) throws -> [DraftAttachment] {
    recordDraftActorEntry()
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    let body = try deletableDraft(row, revision: revision, owner: owner)
    // Files still referenced by another row are never returned for deletion.
    let unreferenced = try unreferencedAttachments(
      of: row, previousAttachments: body.allAttachments)
    let files = body.allAttachments.filter { unreferenced.contains($0.id) }
    do {
      try deleteUploadRows(forDraftAttachments: unreferenced, owner: owner)
      modelContext.delete(row)
      try Task.checkCancellation()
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

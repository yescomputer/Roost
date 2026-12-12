public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

package struct RestoredThreadDraft: Sendable {
  package let group: ThreadDraft
  package let nextPublication: DraftPublicationReceipt?

  package init(group: ThreadDraft, nextPublication: DraftPublicationReceipt?) {
    self.group = group
    self.nextPublication = nextPublication
  }
}

/// Format 6 marks linked children; format 7 is the ordered manifest. Both use the existing
/// user-data table, and all group mutations are single synchronous SwiftData transactions.
/// Older builds preserve these unknown formats instead of publishing detached replies.
public struct ThreadDraftStore: ThreadDraftStoring {
  package let persistence: PersistenceActor
  #if DEBUG
    private var debugPublications: DebugPublicationObserver?
    public func observingPublications(_ observer: @escaping DebugPublicationObserver) -> Self {
      var copy = self
      copy.debugPublications = observer
      return copy
    }
    private func notifyThreadConfirmed(_ confirmation: ThreadPostConfirmation, owner: AccountRef)
      async throws
    {
      try await debugPublications?(.threadConfirmed(confirmation, owner))
    }
  #else
    private func notifyThreadConfirmed(_ confirmation: ThreadPostConfirmation, owner: AccountRef)
      async throws
    {}
  #endif
  public init(persistence: PersistenceActor) { self.persistence = persistence }

  public func read(_ id: UUID, owner: AccountRef) async throws -> ThreadDraft {
    try await persistence.runDetached {
      try $0.readThread(id, owner: owner)
    }
  }
  package func readWithPublications(_ ids: [UUID], owner: AccountRef) async throws
    -> [UUID: RestoredThreadDraft]
  {
    try await persistence.runDetached {
      try $0.readThreadsWithPublications(ids, owner: owner)
    }
  }
  public func save(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadDraft {
    try await persistence.runDetached {
      try $0.saveThread(draft, owner: owner)
    }
  }
  /// After committing the group, reclaims removed copies only when all saved references are
  /// readable and absent. Source files selected in Files are outside this owned store.
  public func save(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) async throws -> ThreadDraft {
    try await persistence.runDetached {
      try $0.saveThread(draft, owner: owner, cleaningWith: attachments)
    }
  }
  /// Deletes local drafts only. It does not retract any already published post.
  public func delete(_ draft: ThreadDraft, owner: AccountRef) async throws -> [DraftAttachment] {
    try await persistence.runDetached {
      try $0.deleteThread(draft, owner: owner)
    }
  }
  public func begin(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadRunGrant {
    try await persistence.beginThread(draft, owner: owner)
  }
  public func end(_ grant: ThreadRunGrant) async { await persistence.endThread(grant) }
  public func prepareNext(_ grant: ThreadRunGrant, owner: AccountRef) async throws -> Draft? {
    try await persistence.prepareThreadItem(grant, owner: owner)
  }
  public func saveItem(_ draft: Draft, grant: ThreadRunGrant, owner: AccountRef) async throws
    -> Draft
  {
    try await persistence.saveThreadItem(draft, grant: grant, owner: owner)
  }
  public func beginPublication(
    _ draft: Draft, grant: ThreadRunGrant, owner: AccountRef,
    requiresMediaVerification: Bool = false
  )
    async throws -> DraftPublicationReceipt
  {
    try await persistence.beginDraftPublication(
      draft, owner: owner, threadRun: grant, requiresMediaVerification: requiresMediaVerification)
  }
  public func confirm(
    _ confirmation: ThreadPostConfirmation, grant: ThreadRunGrant, owner: AccountRef
  ) async throws -> ThreadDraft {
    let saved = try await persistence.confirmThreadItem(confirmation, grant: grant, owner: owner)
    try await notifyThreadConfirmed(confirmation, owner: owner)
    return saved
  }
  /// The person supplied a candidate post; fresh remote verification must precede this call.
  /// No new create is authorized here.
  public func recover(
    _ confirmation: ThreadPostConfirmation, attempt: UUID, grant: ThreadRunGrant,
    owner: AccountRef
  ) async throws -> ThreadDraft {
    let saved = try await persistence.recoverThreadItem(
      confirmation, attempt: attempt, grant: grant, owner: owner)
    try await notifyThreadConfirmed(confirmation, owner: owner)
    return saved
  }
  /// Releases an item's pending claim after the coordinator proved nothing was sent. The same
  /// ownership and generation checks as an acknowledgement guard it; the confirmed prefix and
  /// every other item stay untouched.
  public func abandonPublication(
    _ id: UUID, attempt: UUID, grant: ThreadRunGrant, owner: AccountRef
  ) async throws -> ThreadDraft {
    try await persistence.acknowledgeThreadItem(id, attempt: attempt, grant: grant, owner: owner)
  }

  /// Explicit person-checked absence unlocks just the next item, never the confirmed prefix.
  public func acknowledgeNotSent(
    _ id: UUID, attempt: UUID, grant: ThreadRunGrant, owner: AccountRef
  ) async throws -> ThreadDraft {
    try await persistence.acknowledgeThreadItem(id, attempt: attempt, grant: grant, owner: owner)
  }
}

struct ThreadManifest: Codable {
  let itemIDs: [UUID]
  var confirmed: [ThreadPostConfirmation]
}

private struct LoadedThread {
  let draft: ThreadDraft
  let childRows: [UUID: DraftRecord]
  let childPayloads: [UUID: DraftPayload]
}

private struct ThreadSaveResult {
  let saved: ThreadDraft
  let unreferencedRemovedFiles: [DraftAttachment]
}

extension PersistenceActor {
  func threadManifest(_ row: DraftRecord) throws -> ThreadManifest {
    guard row.isThreadManifest else { throw PersistenceError.corruptRecord }
    let value = try JSONDecoder().decode(ThreadManifest.self, from: row.payload)
    guard (1...ThreadDraft.maximumItems).contains(value.itemIDs.count),
      Set(value.itemIDs).count == value.itemIDs.count, !value.itemIDs.contains(row.draftID),
      value.confirmed.count <= value.itemIDs.count,
      Set(value.confirmed.map(\.post)).count == value.confirmed.count,
      let owner = AccountID(storageKey: row.accountKey)
    else { throw PersistenceError.corruptRecord }
    for (index, confirmation) in value.confirmed.enumerated() {
      guard confirmation.itemID == value.itemIDs[index], !confirmation.post.postID.isEmpty,
        confirmation.author.userID == owner.userID,
        confirmation.parent == (index == 0 ? nil : value.confirmed[index - 1].post),
        confirmation.conversation == value.confirmed[0].post
      else { throw PersistenceError.corruptRecord }
    }
    return value
  }

  /// Group rows do not own extra attachment references; their validated children do.
  func storedDraftAttachments(_ row: DraftRecord) throws -> [DraftAttachment] {
    if row.isThreadManifest {
      _ = try readThreadRow(row)
      return []
    }
    return try draftPayload(row).allAttachments
  }

  /// Editing needs the validated child records and payloads as well as the visible draft.
  /// Listing and post-commit reads can use the same validation without building those maps.
  private func loadThreadRow(
    _ row: DraftRecord, manifest predecodedManifest: ThreadManifest? = nil
  ) throws -> LoadedThread {
    let manifest = try predecodedManifest ?? threadManifest(row)
    let children = try draftRows(manifest.itemIDs)
    var payloads: [UUID: DraftPayload] = [:]
    payloads.reserveCapacity(children.count)
    let draft = try assembleThread(row, manifest: manifest, rowsByID: children) { child in
      let body = try draftPayload(child)
      payloads[child.draftID] = body
      return body
    }
    return LoadedThread(draft: draft, childRows: children, childPayloads: payloads)
  }

  func assembleThread(
    _ row: DraftRecord, manifest: ThreadManifest, rowsByID: [UUID: DraftRecord],
    decode: (DraftRecord) throws -> DraftPayload
  ) throws -> ThreadDraft {
    guard let owner = AccountID(storageKey: row.accountKey) else {
      throw PersistenceError.corruptRecord
    }
    var items: [Draft] = []
    items.reserveCapacity(manifest.itemIDs.count)
    let accountKey = row.accountKey
    let threadID = row.draftID
    for (index, id) in manifest.itemIDs.enumerated() {
      guard let child = rowsByID[id], child.accountKey == accountKey else {
        throw PersistenceError.corruptRecord
      }
      let body = try decode(child)
      guard body.threadID == threadID, body.poll == nil else {
        throw PersistenceError.corruptRecord
      }
      let parent: PostIdentity? = index == 0 ? nil : manifest.confirmed.last?.post
      if index < manifest.confirmed.count {
        let expected: DraftTarget =
          index == 0 ? .newPost : .reply(manifest.confirmed[index - 1].post)
        guard body.target == expected else { throw PersistenceError.corruptRecord }
      } else {
        let currentTarget: DraftTarget = parent.map { .reply($0) } ?? .newPost
        guard
          body.target == .newPost
            || (index == manifest.confirmed.count && body.target == currentTarget)
        else { throw PersistenceError.corruptRecord }
      }
      // Only the next item can have an unfinished attempt. Later children never get ahead.
      if index > manifest.confirmed.count, body.publication != nil {
        throw PersistenceError.corruptRecord
      }
      if index < manifest.confirmed.count {
        guard body.publication?.post == manifest.confirmed[index].post,
          body.publication?.verificationPending != true
        else {
          throw PersistenceError.corruptRecord
        }
      }
      items.append(
        Draft(
          id: id, owner: owner, target: body.target, text: body.text,
          attachments: body.attachments, updatedAt: child.updatedAt, revision: child.revision,
          threadID: threadID, options: body.effectiveOptions,
          videoSource: body.videoSource))
    }
    var seenAttachments: Set<UUID> = []
    for item in items {
      for attachment in item.allAttachments {
        guard seenAttachments.insert(attachment.id).inserted else {
          throw PersistenceError.corruptRecord
        }
      }
    }
    return ThreadDraft(
      id: threadID, owner: owner, items: items, confirmed: manifest.confirmed,
      updatedAt: row.updatedAt, revision: row.revision)
  }

  func readThreadRow(
    _ row: DraftRecord,
    rowsByID: [UUID: DraftRecord]? = nil
  ) throws -> ThreadDraft {
    let manifest = try threadManifest(row)
    return try assembleThread(
      row, manifest: manifest, rowsByID: rowsByID ?? draftRows(manifest.itemIDs),
      decode: draftPayload)
  }

  func readThreadRow(
    _ row: DraftRecord,
    rowsByID: [UUID: DraftRecord],
    payloadCache: inout [UUID: Result<DraftPayload, any Error>]
  ) throws -> ThreadDraft {
    try assembleThread(row, manifest: threadManifest(row), rowsByID: rowsByID) { child in
      try decodedDraftPayload(child, cache: &payloadCache)
    }
  }

  private func threadRowWithManifest(_ id: UUID, owner: AccountRef) throws -> (
    row: DraftRecord, manifest: ThreadManifest
  ) {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    let manifest = try threadManifest(row)
    return (row, manifest)
  }

  private func loadThread(_ id: UUID, owner: AccountRef) throws -> (
    row: DraftRecord, loaded: LoadedThread
  ) {
    let (row, manifest) = try threadRowWithManifest(id, owner: owner)
    return (row, try loadThreadRow(row, manifest: manifest))
  }

  func readThread(_ id: UUID, owner: AccountRef) throws
    -> ThreadDraft
  {
    recordDraftActorEntry()
    let (row, manifest) = try threadRowWithManifest(id, owner: owner)
    return try assembleThread(
      row, manifest: manifest, rowsByID: draftRows(manifest.itemIDs), decode: draftPayload)
  }

  private func readThreadWithPublication(_ id: UUID, owner: AccountRef) throws
    -> RestoredThreadDraft
  {
    let (_, loaded) = try loadThread(id, owner: owner)
    let receipt = loaded.draft.nextItem.flatMap { loaded.childPayloads[$0.id]?.publication }
    return RestoredThreadDraft(group: loaded.draft, nextPublication: receipt)
  }

  func readThreadsWithPublications(
    _ ids: [UUID], owner: AccountRef
  ) throws -> [UUID: RestoredThreadDraft] {
    recordDraftActorEntry()
    let uniqueIDs = Array(Set(ids))
    guard !uniqueIDs.isEmpty else {
      try validateDraftOwner(owner)
      return [:]
    }
    if uniqueIDs.count == 1, let id = uniqueIDs.first {
      return [id: try readThreadWithPublication(id, owner: owner)]
    }
    try validateDraftOwner(owner)
    let key = owner.id.storageKey
    let rows = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
    let rowsByID = indexDraftRows(rows)
    var payloads: [UUID: Result<DraftPayload, any Error>] = [:]
    payloads.reserveCapacity(rows.count)
    var result: [UUID: RestoredThreadDraft] = [:]
    result.reserveCapacity(uniqueIDs.count)
    for id in uniqueIDs {
      guard let row = rowsByID[id] else {
        if let existing = try draftRow(id), existing.accountKey != key {
          throw DraftError.wrongOwner
        }
        throw DraftError.notFound
      }
      let thread = try readThreadRow(row, rowsByID: rowsByID, payloadCache: &payloads)
      let receipt: DraftPublicationReceipt?
      if let nextItem = thread.nextItem, let child = rowsByID[nextItem.id] {
        receipt = try decodedDraftPayload(child, cache: &payloads).publication
      } else {
        receipt = nil
      }
      result[id] = RestoredThreadDraft(group: thread, nextPublication: receipt)
    }
    return result
  }

  private func commitThread() throws {
    do {
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func requireEditableThread(
    _ current: ThreadDraft, childPayloads: [UUID: DraftPayload]? = nil
  ) throws {
    guard threadRuns[current.id] == nil else { throw ThreadDraftError.busy }
    for item in current.items.dropFirst(current.confirmed.count) {
      if let body = childPayloads?[item.id] {
        guard body.publication == nil else { throw ThreadDraftError.uncertain }
      } else {
        guard let row = try draftRow(item.id), try draftPayload(row).publication == nil else {
          throw ThreadDraftError.uncertain
        }
      }
    }
  }

  func saveThread(_ draft: ThreadDraft, owner: AccountRef)
    throws -> ThreadDraft
  {
    try saveThreadTransaction(draft, owner: owner).saved
  }

  /// Commits the thread in one synchronous actor turn, scanning neighboring drafts at most once
  /// for thread-level removed attachments and coalescing all upload-receipt invalidations.
  private func saveThreadTransaction(
    _ draft: ThreadDraft, owner: AccountRef
  ) throws -> ThreadSaveResult {
    recordDraftActorEntry()
    try validateDraftOwner(owner)
    guard draft.owner == owner.id, draft.items.allSatisfy({ $0.owner == owner.id }),
      (1...ThreadDraft.maximumItems).contains(draft.items.count),
      Set(draft.items.map(\.id)).count == draft.items.count,
      !draft.items.contains(where: { $0.id == draft.id || $0.poll != nil }),
      Set(draft.items.flatMap(\.allAttachments).map(\.id)).count
        == draft.items.flatMap(\.allAttachments).count
    else { throw ThreadDraftError.invalid }
    let existing = try draftRow(draft.id)
    let current: ThreadDraft?
    var childRows: [UUID: DraftRecord] = [:]
    var childPayloads: [UUID: DraftPayload] = [:]
    if let existing {
      guard existing.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
      let loadedState = try loadThreadRow(existing)
      let loaded = loadedState.draft
      current = loaded
      childRows = loadedState.childRows
      childPayloads = loadedState.childPayloads
      guard loaded.revision == draft.revision else { throw DraftError.changed }
      try requireEditableThread(loaded, childPayloads: childPayloads)
      guard draft.confirmed == loaded.confirmed,
        Array(draft.items.prefix(draft.confirmed.count))
          == Array(loaded.items.prefix(draft.confirmed.count))
      else { throw DraftError.changed }
    } else {
      guard draft.revision == nil, draft.confirmed.isEmpty else { throw DraftError.notFound }
      current = nil
    }
    let currentItemIDs = Set(current?.items.map(\.id) ?? [])
    let confirmedIDs = Set(draft.confirmed.map(\.itemID))
    let encoder = JSONEncoder()
    do {
      let missingIDs = draft.items.map(\.id).filter { childRows[$0] == nil }
      if !missingIDs.isEmpty {
        for (id, row) in try draftRows(missingIDs) {
          childRows[id] = row
        }
      }
      // Validate every existing child before modifying any row.
      for item in draft.items {
        guard item.threadID == nil || item.threadID == draft.id else {
          throw ThreadDraftError.linkedItem
        }
        if let child = childRows[item.id] {
          guard child.accountKey == owner.id.storageKey else { throw DraftError.changed }
          let existingBody: DraftPayload
          if let cached = childPayloads[item.id] {
            existingBody = cached
          } else {
            existingBody = try draftPayload(child)
            childPayloads[item.id] = existingBody
          }
          guard existingBody.threadID == draft.id,
            child.revision == item.revision,
            currentItemIDs.contains(item.id)
          else { throw DraftError.changed }
        } else if item.revision != nil {
          throw DraftError.notFound
        }
        if !confirmedIDs.contains(item.id) {
          switch item.target {
          case .newPost: break
          case .reply where currentItemIDs.contains(item.id): break
          case .reply: throw ThreadDraftError.invalid
          case .quote, .community: throw ThreadDraftError.invalid
          }
        }
      }
      let previousAttachments = current?.items.flatMap(\.allAttachments) ?? []
      var previousAttachmentsByID: [UUID: DraftAttachment] = [:]
      previousAttachmentsByID.reserveCapacity(previousAttachments.count)
      for attachment in previousAttachments {
        previousAttachmentsByID[attachment.id] = attachment
      }
      var encodedChildren: [(item: Draft, data: Data)] = []
      encodedChildren.reserveCapacity(draft.items.count)
      var changedMediaTasks: Set<UUID> = []
      for item in draft.items where !confirmedIDs.contains(item.id) {
        let needsOptions =
          !item.options.isDefault
          || item.allAttachments.contains { !$0.sensitiveWarnings.isEmpty }
        // A thread item keeps its Post Video source through save and cold read; publishing it
        // is refused separately by the thread preflight because that context was not observed.
        let body = DraftPayload(
          target: .newPost, text: item.text, attachments: item.attachments, threadID: draft.id,
          options: needsOptions ? item.options : nil, videoSource: item.videoSource)
        try body.validatePollIdentity()
        changedMediaTasks.formUnion(try body.changedMediaTasks(comparing: previousAttachmentsByID))
        encodedChildren.append((item: item, data: try encoder.encode(body)))
      }
      let keptAttachmentIDs = Set(draft.items.flatMap(\.allAttachments).map(\.id))
      let removedAttachments = previousAttachments.filter { !keptAttachmentIDs.contains($0.id) }
      let removedCandidateIDs = Set(removedAttachments.map(\.id))
      let unreferencedRemoved: Set<UUID>
      if removedCandidateIDs.isEmpty {
        unreferencedRemoved = []
      } else {
        var excludedIDs = currentItemIDs
        excludedIDs.insert(draft.id)
        let key = owner.id.storageKey
        let accountRows = try modelContext.fetch(
          FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
        unreferencedRemoved = try unreferencedAttachments(
          from: removedCandidateIDs, excluding: excludedIDs, among: accountRows)
      }
      let unreferencedRemovedFiles = removedAttachments.filter {
        unreferencedRemoved.contains($0.id)
      }
      // Edited media invalidates its upload receipt unconditionally without deleting its local
      // file; removed attachments only invalidate receipts and delete files when unreferenced.
      try deleteUploadRows(
        forDraftAttachments: unreferencedRemoved.union(changedMediaTasks), owner: owner)
      for entry in encodedChildren {
        if let child = childRows[entry.item.id] {
          child.payload = entry.data
          child.formatVersion = DraftRecord.draftFormat
          child.revision = UUID()
          child.updatedAt = draft.updatedAt
        } else {
          let inserted = DraftRecord(
            draftID: entry.item.id, accountKey: owner.id.storageKey,
            formatVersion: DraftRecord.draftFormat,
            payload: entry.data, updatedAt: draft.updatedAt, revision: UUID())
          modelContext.insert(inserted)
          childRows[entry.item.id] = inserted
        }
      }
      let draftItemIDs = Set(draft.items.map(\.id))
      for removed in current?.items ?? [] where !draftItemIDs.contains(removed.id) {
        if let child = childRows[removed.id] {
          modelContext.delete(child)
          childRows.removeValue(forKey: removed.id)
        }
      }
      let manifest = ThreadManifest(itemIDs: draft.items.map(\.id), confirmed: draft.confirmed)
      let manifestRow: DraftRecord
      if let existing {
        existing.payload = try encoder.encode(manifest)
        existing.revision = UUID()
        existing.updatedAt = draft.updatedAt
        manifestRow = existing
      } else {
        let inserted = DraftRecord(
          draftID: draft.id, accountKey: owner.id.storageKey,
          formatVersion: DraftRecord.threadManifestFormat,
          payload: try encoder.encode(manifest), updatedAt: draft.updatedAt,
          revision: UUID())
        modelContext.insert(inserted)
        manifestRow = inserted
      }
      try commitThread()
      return ThreadSaveResult(
        saved: try readThreadRow(manifestRow, rowsByID: childRows),
        unreferencedRemovedFiles: unreferencedRemovedFiles)
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func beginThread(_ draft: ThreadDraft, owner: AccountRef) throws -> ThreadRunGrant {
    let current = try readThread(draft.id, owner: owner)
    guard current == draft else { throw DraftError.changed }
    guard threadRuns[draft.id] == nil else { throw ThreadDraftError.busy }
    let grant = ThreadRunGrant(groupID: draft.id, owner: owner)
    threadRuns[draft.id] = grant
    return grant
  }

  func saveThread(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) throws -> ThreadDraft {
    let result = try saveThreadTransaction(draft, owner: owner)
    // No other mutation can interleave between the single pre-commit reference check, commit, and
    // file removal on this shared actor. A corrupt neighboring draft defers cleanup, never
    // authorizes deletion, and cleanup failure never turns a committed save into an error.
    for file in result.unreferencedRemovedFiles {
      try? attachments.remove(file, owner: owner.id)
    }
    return result.saved
  }

  func endThread(_ grant: ThreadRunGrant) {
    if threadRuns[grant.groupID] == grant { threadRuns[grant.groupID] = nil }
  }

  private func validatedThreadForItem(
    _ id: UUID, grant: ThreadRunGrant, owner: AccountRef
  ) throws -> (row: DraftRecord, manifest: ThreadManifest, loaded: LoadedThread) {
    try validateDraftOwner(owner)
    guard grant.owner == owner, threadRuns[grant.groupID] == grant else {
      throw DraftError.superseded
    }
    guard let row = try draftRow(grant.groupID) else { throw DraftError.notFound }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    let manifest = try threadManifest(row)
    let loaded = try loadThreadRow(row, manifest: manifest)
    guard loaded.draft.nextItem?.id == id else {
      throw DraftError.changed
    }
    return (row, manifest, loaded)
  }

  func validateThreadItem(_ id: UUID, grant: ThreadRunGrant, owner: AccountRef) throws {
    _ = try validatedThreadForItem(id, grant: grant, owner: owner)
  }

  func prepareThreadItem(_ grant: ThreadRunGrant, owner: AccountRef) throws -> Draft? {
    let (row, loaded) = try loadThread(grant.groupID, owner: owner)
    let group = loaded.draft
    guard let item = group.nextItem else { return nil }
    guard grant.owner == owner, threadRuns[grant.groupID] == grant else {
      throw DraftError.superseded
    }
    guard let child = loaded.childRows[item.id], var body = loaded.childPayloads[item.id] else {
      throw DraftError.notFound
    }
    let target: DraftTarget = group.confirmed.last.map { .reply($0.post) } ?? .newPost
    if body.publication != nil {
      guard body.target == target else { throw PersistenceError.corruptRecord }
      return item
    }
    if body.target != target {
      body = DraftPayload(
        target: target, text: body.text, attachments: body.attachments, threadID: group.id,
        options: body.options)
      child.payload = try JSONEncoder().encode(body)
      child.revision = UUID()
      try commitThread()
      return try readThreadRow(row, rowsByID: loaded.childRows).nextItem
    }
    return item
  }

  func saveThreadItem(_ draft: Draft, grant: ThreadRunGrant, owner: AccountRef) throws -> Draft {
    let (row, _, loaded) = try validatedThreadForItem(draft.id, grant: grant, owner: owner)
    guard let child = loaded.childRows[draft.id], let previous = loaded.childPayloads[draft.id]
    else { throw DraftError.notFound }
    guard draft.owner == owner.id, draft.threadID == grant.groupID,
      child.revision == draft.revision, previous.publication == nil,
      draft.text == previous.text, draft.target == previous.target, draft.poll == nil,
      draft.options == previous.effectiveOptions,
      draft.attachments.map({
        var copy = $0
        copy.upload = nil
        return copy
      })
        == previous.attachments.map({
          var copy = $0
          copy.upload = nil
          return copy
        })
    else { throw DraftError.changed }
    let needsOptions =
      !draft.options.isDefault
      || draft.allAttachments.contains { !$0.sensitiveWarnings.isEmpty }
    let body = DraftPayload(
      target: draft.target, text: draft.text, attachments: draft.attachments,
      threadID: grant.groupID, options: needsOptions ? draft.options : nil)
    child.payload = try JSONEncoder().encode(body)
    child.formatVersion = DraftRecord.draftFormat
    child.revision = UUID()
    child.updatedAt = draft.updatedAt
    try commitThread()
    guard let saved = try readThreadRow(row, rowsByID: loaded.childRows).nextItem else {
      throw DraftError.changed
    }
    return saved
  }

  func confirmThreadItem(
    _ confirmation: ThreadPostConfirmation, grant: ThreadRunGrant, owner: AccountRef
  ) throws -> ThreadDraft {
    let (row, loadedManifest, loaded) = try validatedThreadForItem(
      confirmation.itemID, grant: grant, owner: owner)
    var manifest = loadedManifest
    guard let child = loaded.childRows[confirmation.itemID],
      var body = loaded.childPayloads[confirmation.itemID]
    else { throw DraftError.notFound }
    guard body.publication?.post == confirmation.post,
      body.target == (manifest.confirmed.last.map { .reply($0.post) } ?? .newPost),
      confirmation.author.userID == owner.id.userID,
      confirmation.parent == manifest.confirmed.last?.post,
      confirmation.conversation == (manifest.confirmed.first?.post ?? confirmation.post),
      !manifest.confirmed.contains(where: { $0.post == confirmation.post })
    else { throw ThreadDraftError.invalid }
    if let receipt = body.publication, receipt.mediaVerification == .pending {
      body.publication = DraftPublicationReceipt(
        attempt: receipt.attempt, owner: receipt.owner, draftID: receipt.draftID,
        revision: receipt.revision, fingerprint: receipt.fingerprint, post: receipt.post,
        mediaVerification: .confirmed, communityVerification: receipt.communityVerification,
        options: receipt.options)
      child.payload = try JSONEncoder().encode(body)
    }
    manifest.confirmed.append(confirmation)
    row.payload = try JSONEncoder().encode(manifest)
    row.revision = UUID()
    row.updatedAt = Date()
    try commitThread()
    return try readThreadRow(row, rowsByID: loaded.childRows)
  }

  func recoverThreadItem(
    _ confirmation: ThreadPostConfirmation, attempt: UUID, grant: ThreadRunGrant,
    owner: AccountRef
  ) throws -> ThreadDraft {
    let (_, _, loaded) = try validatedThreadForItem(
      confirmation.itemID, grant: grant, owner: owner)
    guard let child = loaded.childRows[confirmation.itemID],
      var body = loaded.childPayloads[confirmation.itemID]
    else { throw DraftError.notFound }
    guard let receipt = body.publication, receipt.attempt == attempt, receipt.post == nil else {
      throw DraftError.changed
    }
    body.publication = DraftPublicationReceipt(
      attempt: receipt.attempt, owner: receipt.owner, draftID: receipt.draftID,
      revision: receipt.revision, fingerprint: receipt.fingerprint, post: confirmation.post,
      mediaVerification: receipt.mediaVerification,
      communityVerification: receipt.communityVerification, options: receipt.options)
    // Child acknowledgement and prefix advancement commit together. An invalid topology
    // rolls back both; an old attempt never clears or confirms a newer one.
    do {
      child.payload = try JSONEncoder().encode(body)
      return try confirmThreadItem(confirmation, grant: grant, owner: owner)
    } catch {
      modelContext.rollback()
      throw error
    }
  }

  func acknowledgeThreadItem(
    _ id: UUID, attempt: UUID, grant: ThreadRunGrant, owner: AccountRef
  ) throws -> ThreadDraft {
    let (row, _, loaded) = try validatedThreadForItem(id, grant: grant, owner: owner)
    guard let child = loaded.childRows[id], var body = loaded.childPayloads[id] else {
      throw DraftError.notFound
    }
    guard let receipt = body.publication, receipt.attempt == attempt, receipt.post == nil else {
      throw DraftError.changed
    }
    body.publication = nil
    child.payload = try JSONEncoder().encode(body)
    child.revision = UUID()
    row.revision = UUID()
    row.updatedAt = Date()
    try commitThread()
    return try readThreadRow(row, rowsByID: loaded.childRows)
  }

  func deleteThread(
    _ draft: ThreadDraft, owner: AccountRef
  ) throws -> [DraftAttachment] {
    recordDraftActorEntry()
    let (manifestRow, loaded) = try loadThread(draft.id, owner: owner)
    let current = loaded.draft
    guard current == draft else { throw DraftError.changed }
    try requireEditableThread(current, childPayloads: loaded.childPayloads)
    let allAttachments = current.items.flatMap(\.allAttachments)
    let unreferenced: Set<UUID>
    if allAttachments.isEmpty {
      unreferenced = []
    } else {
      let removedIDs = Set(current.items.map(\.id) + [current.id])
      let key = owner.id.storageKey
      let accountRows = try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
      unreferenced = try unreferencedAttachments(
        from: Set(allAttachments.map(\.id)), excluding: removedIDs, among: accountRows)
    }
    let files = allAttachments.filter { unreferenced.contains($0.id) }
    do {
      try deleteUploadRows(forDraftAttachments: unreferenced, owner: owner)
      modelContext.delete(manifestRow)
      for child in loaded.childRows.values { modelContext.delete(child) }
      try commitThread()
      return files
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}

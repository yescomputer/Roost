public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Format 6 marks linked children; format 7 is the ordered manifest. Both use the existing
/// user-data table, and all group mutations are single synchronous SwiftData transactions.
/// Older builds preserve these unknown formats instead of publishing detached replies.
public struct ThreadDraftStore: ThreadDraftStoring {
  private let persistence: PersistenceActor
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
    try await persistence.readThread(id, owner: owner)
  }
  public func save(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadDraft {
    try await persistence.saveThread(draft, owner: owner)
  }
  /// After committing the group, reclaims removed copies only when all saved references are
  /// readable and absent. Source files selected in Files are outside this owned store.
  public func save(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) async throws -> ThreadDraft {
    try await persistence.saveThread(draft, owner: owner, cleaningWith: attachments)
  }
  /// Deletes local drafts only. It does not retract any already published post.
  public func delete(_ draft: ThreadDraft, owner: AccountRef) async throws -> [DraftAttachment] {
    try await persistence.deleteThread(draft, owner: owner)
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

  func readThreadRow(_ row: DraftRecord) throws -> ThreadDraft {
    let manifest = try threadManifest(row)
    guard let owner = AccountID(storageKey: row.accountKey) else {
      throw PersistenceError.corruptRecord
    }
    var items: [Draft] = []
    for (index, id) in manifest.itemIDs.enumerated() {
      guard let child = try draftRow(id), child.accountKey == row.accountKey else {
        throw PersistenceError.corruptRecord
      }
      let body = try draftPayload(child)
      guard body.threadID == row.draftID, body.poll == nil else {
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
          threadID: row.draftID, options: body.effectiveOptions,
          videoSource: body.videoSource))
    }
    guard
      Set(items.flatMap(\.allAttachments).map(\.id)).count
        == items.flatMap(\.allAttachments).count
    else { throw PersistenceError.corruptRecord }
    return ThreadDraft(
      id: row.draftID, owner: owner, items: items, confirmed: manifest.confirmed,
      updatedAt: row.updatedAt, revision: row.revision)
  }

  private func threadRow(_ id: UUID, owner: AccountRef) throws -> DraftRecord {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    _ = try threadManifest(row)
    return row
  }

  func readThread(_ id: UUID, owner: AccountRef) throws -> ThreadDraft {
    try readThreadRow(threadRow(id, owner: owner))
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

  private func requireEditableThread(_ current: ThreadDraft) throws {
    guard threadRuns[current.id] == nil else { throw ThreadDraftError.busy }
    for item in current.items.dropFirst(current.confirmed.count) {
      guard let row = try draftRow(item.id), try draftPayload(row).publication == nil else {
        throw ThreadDraftError.uncertain
      }
    }
  }

  func saveThread(_ draft: ThreadDraft, owner: AccountRef) throws -> ThreadDraft {
    try saveThreadKeepingPrevious(draft, owner: owner).saved
  }

  /// Saves and also returns the thread as it was, read once for the revision check, so a caller
  /// cleaning up removed attachments does not read it again.
  private func saveThreadKeepingPrevious(_ draft: ThreadDraft, owner: AccountRef) throws
    -> (saved: ThreadDraft, previous: ThreadDraft?)
  {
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
    if let existing {
      guard existing.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
      let loaded = try readThreadRow(existing)
      current = loaded
      guard loaded.revision == draft.revision else { throw DraftError.changed }
      try requireEditableThread(loaded)
      guard draft.confirmed == loaded.confirmed,
        Array(draft.items.prefix(draft.confirmed.count))
          == Array(loaded.items.prefix(draft.confirmed.count))
      else { throw DraftError.changed }
    } else {
      guard draft.revision == nil, draft.confirmed.isEmpty else { throw DraftError.notFound }
      current = nil
    }
    do {
      // Validate every existing child before modifying any row.
      for item in draft.items {
        guard item.threadID == nil || item.threadID == draft.id else {
          throw ThreadDraftError.linkedItem
        }
        if let child = try draftRow(item.id) {
          guard child.accountKey == owner.id.storageKey,
            try draftPayload(child).threadID == draft.id,
            child.revision == item.revision,
            current?.items.contains(where: { $0.id == item.id }) == true
          else { throw DraftError.changed }
        } else if item.revision != nil {
          throw DraftError.notFound
        }
        if !draft.confirmed.contains(where: { $0.itemID == item.id }) {
          switch item.target {
          case .newPost: break
          case .reply where current?.items.contains(where: { $0.id == item.id }) == true: break
          case .reply: throw ThreadDraftError.invalid
          case .quote, .community: throw ThreadDraftError.invalid
          }
        }
      }
      for item in draft.items where !draft.confirmed.contains(where: { $0.itemID == item.id }) {
        let needsOptions =
          !item.options.isDefault
          || item.allAttachments.contains { !$0.sensitiveWarnings.isEmpty }
        // A thread item keeps its Post Video source through save and cold read; publishing it
        // is refused separately by the thread preflight because that context was not observed.
        let body = DraftPayload(
          target: .newPost, text: item.text, attachments: item.attachments, threadID: draft.id,
          options: needsOptions ? item.options : nil, videoSource: item.videoSource)
        try body.validatePollIdentity()
        if let child = try draftRow(item.id) {
          let previous = try draftPayload(child)
          try deleteUploadRows(
            forDraftAttachments: unreferencedAttachments(
              of: child, keeping: Set(item.allAttachments.map(\.id))
            ).union(body.changedMediaTasks(from: previous)), owner: owner)
          child.payload = try JSONEncoder().encode(body)
          child.formatVersion = DraftRecord.draftFormat
          child.revision = UUID()
          child.updatedAt = draft.updatedAt
        } else {
          modelContext.insert(
            DraftRecord(
              draftID: item.id, accountKey: owner.id.storageKey,
              formatVersion: DraftRecord.draftFormat,
              payload: try JSONEncoder().encode(body), updatedAt: draft.updatedAt, revision: UUID())
          )
        }
      }
      for removed in current?.items.filter({ old in !draft.items.contains { $0.id == old.id } })
        ?? []
      {
        if let child = try draftRow(removed.id) {
          try deleteUploadRows(
            forDraftAttachments: unreferencedAttachments(of: child), owner: owner)
          modelContext.delete(child)
        }
      }
      let manifest = ThreadManifest(itemIDs: draft.items.map(\.id), confirmed: draft.confirmed)
      if let existing {
        existing.payload = try JSONEncoder().encode(manifest)
        existing.revision = UUID()
        existing.updatedAt = draft.updatedAt
      } else {
        modelContext.insert(
          DraftRecord(
            draftID: draft.id, accountKey: owner.id.storageKey,
            formatVersion: DraftRecord.threadManifestFormat,
            payload: try JSONEncoder().encode(manifest), updatedAt: draft.updatedAt,
            revision: UUID()))
      }
      try commitThread()
      return (try readThread(draft.id, owner: owner), current)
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
    let (saved, before) = try saveThreadKeepingPrevious(draft, owner: owner)
    let previous = before?.items.flatMap(\.allAttachments) ?? []
    let kept = Set(saved.items.flatMap(\.allAttachments).map(\.id))
    let removed = previous.filter { !kept.contains($0.id) }
    guard !removed.isEmpty else { return saved }
    // No other mutation can interleave between the reference check and file removal on this
    // shared actor. A corrupt neighboring draft defers cleanup, never authorizes deletion.
    do {
      let key = owner.id.storageKey
      let rows = try modelContext.fetch(
        FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key }))
      var unreferenced = Set(removed.map(\.id))
      for row in rows { unreferenced.subtract(try storedDraftAttachments(row).map(\.id)) }
      for file in removed where unreferenced.contains(file.id) {
        try? attachments.remove(file, owner: owner.id)
      }
    } catch {
      // The draft is already committed; cleanup failure must not report that its save failed.
    }
    return saved
  }

  func endThread(_ grant: ThreadRunGrant) {
    if threadRuns[grant.groupID] == grant { threadRuns[grant.groupID] = nil }
  }

  func validateThreadItem(_ id: UUID, grant: ThreadRunGrant, owner: AccountRef) throws {
    try validateDraftOwner(owner)
    guard grant.owner == owner, threadRuns[grant.groupID] == grant else {
      throw DraftError.superseded
    }
    guard try readThread(grant.groupID, owner: owner).nextItem?.id == id else {
      throw DraftError.changed
    }
  }

  func prepareThreadItem(_ grant: ThreadRunGrant, owner: AccountRef) throws -> Draft? {
    let group = try readThread(grant.groupID, owner: owner)
    guard let item = group.nextItem else { return nil }
    try validateThreadItem(item.id, grant: grant, owner: owner)
    let child = try requireThreadRow(item.id)
    var body = try draftPayload(child)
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
    }
    return try readThread(group.id, owner: owner).nextItem
  }

  private func requireThreadRow(_ id: UUID) throws -> DraftRecord {
    guard let row = try draftRow(id) else { throw DraftError.notFound }
    return row
  }

  func saveThreadItem(_ draft: Draft, grant: ThreadRunGrant, owner: AccountRef) throws -> Draft {
    try validateThreadItem(draft.id, grant: grant, owner: owner)
    let child = try requireThreadRow(draft.id)
    let previous = try draftPayload(child)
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
    guard let saved = try readThread(grant.groupID, owner: owner).nextItem else {
      throw DraftError.changed
    }
    return saved
  }

  func confirmThreadItem(
    _ confirmation: ThreadPostConfirmation, grant: ThreadRunGrant, owner: AccountRef
  ) throws -> ThreadDraft {
    try validateThreadItem(confirmation.itemID, grant: grant, owner: owner)
    let row = try threadRow(grant.groupID, owner: owner)
    var manifest = try threadManifest(row)
    let child = try requireThreadRow(confirmation.itemID)
    var body = try draftPayload(child)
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
    return try readThreadRow(row)
  }

  func recoverThreadItem(
    _ confirmation: ThreadPostConfirmation, attempt: UUID, grant: ThreadRunGrant,
    owner: AccountRef
  ) throws -> ThreadDraft {
    try validateThreadItem(confirmation.itemID, grant: grant, owner: owner)
    let child = try requireThreadRow(confirmation.itemID)
    var body = try draftPayload(child)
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
    try validateThreadItem(id, grant: grant, owner: owner)
    let child = try requireThreadRow(id)
    var body = try draftPayload(child)
    guard let receipt = body.publication, receipt.attempt == attempt, receipt.post == nil else {
      throw DraftError.changed
    }
    body.publication = nil
    child.payload = try JSONEncoder().encode(body)
    child.revision = UUID()
    let row = try threadRow(grant.groupID, owner: owner)
    row.revision = UUID()
    row.updatedAt = Date()
    try commitThread()
    return try readThreadRow(row)
  }

  func deleteThread(_ draft: ThreadDraft, owner: AccountRef) throws -> [DraftAttachment] {
    let current = try readThread(draft.id, owner: owner)
    guard current == draft else { throw DraftError.changed }
    try requireEditableThread(current)
    let removedIDs = Set(current.items.map(\.id) + [current.id])
    let key = owner.id.storageKey
    let otherRows = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key })
    ).filter { !removedIDs.contains($0.draftID) }
    var unreferenced = Set(current.items.flatMap(\.allAttachments).map(\.id))
    for row in otherRows {
      guard let references = try? storedDraftAttachments(row) else {
        unreferenced = []
        break
      }
      unreferenced.subtract(references.map(\.id))
    }
    let files = current.items.flatMap(\.allAttachments).filter { unreferenced.contains($0.id) }
    do {
      try deleteUploadRows(forDraftAttachments: unreferenced, owner: owner)
      for id in removedIDs { if let row = try draftRow(id) { modelContext.delete(row) } }
      try commitThread()
      return files
    } catch {
      modelContext.rollback()
      throw error
    }
  }
}

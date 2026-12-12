public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

public struct UnsentPublicationStore: UnsentPublicationPersisting {
  private let persistence: PersistenceActor
  public init(persistence: PersistenceActor) { self.persistence = persistence }
  public func stage(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws
    -> Draft
  {
    var ready = receipt
    ready.phase = .ready
    let staged = ready
    return try await persistence.runDetached {
      try $0.beginUnsent(staged, draft: draft, owner: owner)
    }
  }
  public func begin(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws
    -> Draft
  {
    try await persistence.runDetached {
      try $0.beginUnsent(receipt, draft: draft, owner: owner)
    }
  }
  public func update(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
    try await persistence.updateUnsent(receipt, owner: owner)
  }
  public func release(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
    try await persistence.releaseUnsent(receipt, owner: owner, confirmed: false)
  }
  public func releaseUndispatched(
    _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID? = nil
  ) async throws
    -> Draft
  {
    try await persistence.releaseUndispatchedUnsent(
      receipt, owner: owner, publicationAttempt: publicationAttempt)
  }
  public func prepareCleanup(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft
  {
    try await persistence.prepareUnsentCleanup(receipt, owner: owner)
  }
  public func complete(_ receipt: UnsentPublication, owner: AccountRef) async throws {
    try await persistence.completeUnsent(receipt, owner: owner)
  }
}

extension PersistenceActor {
  /// Unlike current-session edits, this revokes the original capability itself. Exact receipt
  /// equality includes attempt, original lease, intent and phase. It cannot revoke a newer claim,
  /// an ACK or a dispatched result, even after the account's session was replaced.
  func releaseUndispatchedUnsent(
    _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID?
  ) throws -> Draft {
    guard receipt.owner == owner, receipt.phase == .pending, !receipt.dispatched,
      receipt.remoteID == nil, receipt.publishedPost == nil,
      let row = try draftRow(receipt.draftID), row.accountKey == owner.id.storageKey
    else { throw DraftError.changed }
    var body = try draftPayload(row)
    guard body.threadID == nil, body.unsent == receipt else { throw DraftError.changed }
    if let publication = body.publication {
      // The source-draft wrapper can have made a CE-03 claim before its sender rejected the
      // old lease. Only that claim, under this same locked source attempt, may be removed.
      guard case .publishDraft = receipt.operation, publication.owner == owner,
        publication.draftID == receipt.draftID, publication.post == nil,
        publication.attempt == publicationAttempt,
        publication.revision == row.revision,
        try body.publicationFingerprint() == publication.fingerprint
      else { throw DraftError.changed }
      body.publication = nil
    }
    var ready = receipt
    ready.phase = .ready
    body.unsent = ready
    return try saveUnsent(body, row: row, owner: owner, changesRevision: true)
  }

  func beginUnsent(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) throws -> Draft {
    recordDraftActorEntry()
    try validateDraftOwner(owner)
    guard receipt.owner == owner, receipt.draftID == draft.id,
      draft.owner == owner.id, let row = try draftRow(draft.id),
      row.accountKey == owner.id.storageKey, row.revision == draft.revision
    else { throw DraftError.changed }
    var body = try draftPayload(row)
    guard body.threadID == nil, body.publication == nil, body.unsent?.locksSending != true else {
      throw DraftPublicationError.uncertain
    }
    // The target lock is durable and shared by every window and coordinator, including a
    // different local draft opened for the same remote object.
    let key = owner.id.storageKey
    let carrierID = row.draftID
    let manifestFormat = DraftRecord.threadManifestFormat
    let receiptKind = receipt.operation.kind
    let receiptTargets = receipt.operation.targetIDs
    let singleTarget = receiptTargets.count == 1 ? receiptTargets[0] : nil
    let multiTargets: Set<String> = receiptTargets.count > 1 ? Set(receiptTargets) : []
    let others = try modelContext.fetch(
      FetchDescriptor<DraftRecord>(
        predicate: #Predicate {
          $0.accountKey == key && $0.draftID != carrierID && $0.formatVersion != manifestFormat
        }))
    for other in others {
      try Task.checkCancellation()
      if other.isThreadManifest || other.draftID == carrierID { continue }
      let previous = try draftPayload(other)
      guard !receiptTargets.isEmpty, let active = previous.unsent, active.locksSending,
        active.operation.kind == receiptKind
      else { continue }
      let activeTargets = active.operation.targetIDs
      let overlaps =
        if let singleTarget {
          activeTargets.contains(singleTarget)
        } else {
          activeTargets.contains(where: multiTargets.contains)
        }
      if overlaps { throw DraftPublicationError.uncertain }
    }
    if receipt.phase == .ready && receipt.auxiliary {
      guard body.attachments.isEmpty, body.poll == nil, body.videoSource == nil else {
        throw DraftError.changed
      }
      body = DraftPayload(
        target: draft.target, text: draft.text, attachments: [], options: draft.options,
        unsent: receipt)
    } else {
      body.unsent = receipt
    }
    return try saveUnsent(body, row: row, owner: owner, changesRevision: true)
  }
  func updateUnsent(_ receipt: UnsentPublication, owner: AccountRef) throws -> Draft {
    try validateDraftOwner(owner)
    guard let row = try draftRow(receipt.draftID), row.accountKey == owner.id.storageKey else {
      throw DraftError.wrongOwner
    }
    var body = try draftPayload(row)
    guard let old = body.unsent, old.id == receipt.id, old.owner.id == owner.id,
      old.operation == receipt.operation, old.content == receipt.content,
      old.baselineIDs == receipt.baselineIDs, old.targets == receipt.targets,
      old.auxiliary == receipt.auxiliary,
      old.publishedPost == nil || old.publishedPost == receipt.publishedPost,
      old.remoteID == nil || old.remoteID == receipt.remoteID,
      !old.dispatched || receipt.dispatched,
      old.cleanupFiles == nil
        ? receipt.cleanupFiles == nil
        : receipt.cleanupFiles.map({ files in
          Set(files.map(\.id)).count == files.count
            && files.allSatisfy { old.cleanupFiles?.contains($0) == true }
        }) == true,
      old.phase != .confirmed || receipt.phase == .confirmed
    else { throw DraftError.changed }
    body.unsent = receipt
    return try saveUnsent(body, row: row, owner: owner, changesRevision: false)
  }
  func releaseUnsent(_ receipt: UnsentPublication, owner: AccountRef, confirmed: Bool) throws
    -> Draft
  {
    try validateDraftOwner(owner)
    guard let row = try draftRow(receipt.draftID), row.accountKey == owner.id.storageKey else {
      throw DraftError.wrongOwner
    }
    var body = try draftPayload(row)
    guard let old = body.unsent, old.id == receipt.id, old.owner.id == owner.id,
      old.publishedPost == nil, old.phase != .confirmed, body.publication == nil
    else { throw DraftError.changed }
    // Only the caller's pre-dispatch/complete-refusal classification or the explicit checked
    // acknowledgement reaches this entry. Normal save/delete never erases this field.
    var ready = old
    ready.phase = .ready
    ready.dispatched = receipt.dispatched
    body.unsent = ready
    return try saveUnsent(body, row: row, owner: owner, changesRevision: true)
  }
  func prepareUnsentCleanup(_ receipt: UnsentPublication, owner: AccountRef) throws -> Draft {
    try validateDraftOwner(owner)
    guard let row = try draftRow(receipt.draftID), row.accountKey == owner.id.storageKey else {
      throw DraftError.wrongOwner
    }
    var body = try draftPayload(row)
    guard var stored = body.unsent, stored.id == receipt.id, stored.phase == .confirmed else {
      throw DraftPublicationError.unconfirmed
    }
    if stored.cleanupFiles == nil {
      let removed = try unreferencedAttachments(of: row)
      stored.cleanupFiles = body.allAttachments.filter { removed.contains($0.id) }
      try deleteUploadRows(forDraftAttachments: removed, owner: owner)
      // This durable cleanup record survives a failed file removal or manifest update.
      body = DraftPayload(target: body.target, text: body.text, attachments: [], unsent: stored)
    }
    return try saveUnsent(body, row: row, owner: owner, changesRevision: false)
  }
  func completeUnsent(_ receipt: UnsentPublication, owner: AccountRef) throws {
    try validateDraftOwner(owner)
    guard let row = try draftRow(receipt.draftID), row.accountKey == owner.id.storageKey else {
      throw DraftError.wrongOwner
    }
    let body = try draftPayload(row)
    guard let stored = body.unsent, stored.id == receipt.id, stored.phase == .confirmed,
      stored == receipt, stored.cleanupFiles == [], body.publication == nil
    else {
      throw DraftPublicationError.unconfirmed
    }
    do {
      modelContext.delete(row)
      try commitPublication()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
  private func saveUnsent(
    _ body: DraftPayload, row: DraftRecord,
    owner: AccountRef, changesRevision: Bool
  ) throws -> Draft {
    do {
      row.payload = try JSONEncoder().encode(body)
      row.formatVersion = DraftRecord.draftFormat
      if changesRevision { row.revision = UUID() }
      try commitPublication()
    } catch {
      modelContext.rollback()
      throw error
    }
    return Draft(
      id: row.draftID, owner: owner.id, target: body.target, text: body.text,
      attachments: body.attachments, poll: body.poll, updatedAt: row.updatedAt,
      revision: row.revision, options: body.effectiveOptions, videoSource: body.videoSource,
      unsent: body.unsent)
  }
}

extension DraftStore {
  public func unsentPublication(for id: UUID, owner: AccountRef) async throws -> UnsentPublication?
  {
    try await persistence.readUnsent(id, owner: owner)
  }
}
extension PersistenceActor {
  func readUnsent(_ id: UUID, owner: AccountRef) throws -> UnsentPublication? {
    try validateDraftOwner(owner)
    guard let row = try draftRow(id) else { return nil }
    guard row.accountKey == owner.id.storageKey else { throw DraftError.wrongOwner }
    return try draftPayload(row).unsent
  }
}

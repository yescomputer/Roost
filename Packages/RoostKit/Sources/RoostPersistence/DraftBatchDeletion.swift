import Foundation
package import RoostDomain
package import RoostIdentity
import SwiftData

extension DraftStore: DraftBatchDeleting {
  package var batchDeletionStoreID: ObjectIdentifier { ObjectIdentifier(persistence) }

  package func deleteBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) async throws -> [DraftAttachment] {
    try await persistence.runDetached { try $0.deleteDraftBatch(request, owner: owner) }
  }
}

extension ThreadDraftStore: DraftBatchDeleting {
  package var batchDeletionStoreID: ObjectIdentifier { ObjectIdentifier(persistence) }

  package func deleteBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) async throws -> [DraftAttachment] {
    try await persistence.runDetached { try $0.deleteDraftBatch(request, owner: owner) }
  }
}

extension PersistenceActor {
  private func deletionRows(for ids: [UUID]) throws -> [UUID: DraftRecord] {
    let limit = ThreadDraft.maximumItems
    if ids.count <= limit { return try draftRows(ids) }
    var rows: [UUID: DraftRecord] = [:]
    rows.reserveCapacity(ids.count)
    for start in stride(from: 0, to: ids.count, by: limit) {
      try Task.checkCancellation()
      let chunk = Array(ids[start..<min(start + limit, ids.count)])
      rows.merge(try draftRows(chunk)) { first, _ in first }
    }
    return rows
  }

  /// Read and validate every target before touching a row. Use the persisted manifests to
  /// find children, so a stale editor cannot supply IDs from another thread or account.
  func deleteDraftBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) throws -> [DraftAttachment] {
    recordDraftActorEntry()
    try validateDraftOwner(owner)
    let primaryIDs = request.drafts.map(\.id) + request.threads.map(\.id)
    guard !primaryIDs.isEmpty else { return [] }
    var removedRowIDs = Set(primaryIDs)
    guard removedRowIDs.count == primaryIDs.count else { throw DraftError.changed }
    let key = owner.id.storageKey
    let targets = try deletionRows(for: primaryIDs)
    var files: [DraftAttachment] = []

    for target in request.drafts {
      try Task.checkCancellation()
      guard let row = targets[target.id] else { throw DraftError.notFound }
      let body = try deletableDraft(row, revision: target.revision, owner: owner)
      files.append(contentsOf: body.allAttachments)
    }

    var childIDs: [UUID] = []
    var manifests: [(ThreadDraft, DraftRecord, ThreadManifest)] = []
    for thread in request.threads {
      try Task.checkCancellation()
      guard let row = targets[thread.id] else { throw DraftError.notFound }
      guard row.accountKey == key else { throw DraftError.wrongOwner }
      let manifest = try threadManifest(row)
      for id in manifest.itemIDs {
        guard removedRowIDs.insert(id).inserted else { throw PersistenceError.corruptRecord }
        childIDs.append(id)
      }
      manifests.append((thread, row, manifest))
    }
    let children = try deletionRows(for: childIDs)
    for (thread, row, manifest) in manifests {
      try Task.checkCancellation()
      var payloads: [UUID: DraftPayload] = [:]
      let current = try assembleThread(row, manifest: manifest, rowsByID: children) { child in
        let payload = try draftPayload(child)
        payloads[child.draftID] = payload
        return payload
      }
      guard current == thread else { throw DraftError.changed }
      try requireEditableThread(current, childPayloads: payloads)
      for item in current.items { files.append(contentsOf: item.allAttachments) }
    }

    var candidateIDs: Set<UUID> = []
    let uniqueFiles = files.filter { candidateIDs.insert($0.id).inserted }
    let unreferencedIDs: Set<UUID>
    if candidateIDs.isEmpty {
      unreferencedIDs = []
    } else {
      try Task.checkCancellation()
      unreferencedIDs = try unreferencedAttachments(
        from: candidateIDs, excluding: removedRowIDs,
        among: modelContext.fetch(
          FetchDescriptor<DraftRecord>(predicate: #Predicate { $0.accountKey == key })))
    }
    do {
      try Task.checkCancellation()
      try deleteUploadRows(forDraftAttachments: unreferencedIDs, owner: owner)
      for row in children.values { modelContext.delete(row) }
      for row in targets.values { modelContext.delete(row) }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    return uniqueFiles.filter { unreferencedIDs.contains($0.id) }
  }
}

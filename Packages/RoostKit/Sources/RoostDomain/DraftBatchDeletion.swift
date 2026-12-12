package import Foundation
package import RoostIdentity

/// One ordinary draft targeted for batch deletion, carrying its CAS revision.
package struct DraftDeletionTarget: Sendable, Equatable {
  package let id: UUID
  package let revision: UUID

  package init(id: UUID, revision: UUID) {
    self.id = id
    self.revision = revision
  }
}

/// Request to delete one or more ordinary drafts and/or thread drafts in one store transaction.
package struct DraftBatchDeletionRequest: Sendable, Equatable {
  package let drafts: [DraftDeletionTarget]
  package let threads: [ThreadDraft]

  package init(drafts: [DraftDeletionTarget] = [], threads: [ThreadDraft] = []) {
    self.drafts = drafts
    self.threads = threads
  }
}

/// Only stores backed by the same transaction may combine ordinary and thread deletions.
/// A success commits the whole request and returns the files no remaining draft references.
package protocol DraftBatchDeleting: Sendable {
  var batchDeletionStoreID: ObjectIdentifier { get }
  func deleteBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) async throws -> [DraftAttachment]
}

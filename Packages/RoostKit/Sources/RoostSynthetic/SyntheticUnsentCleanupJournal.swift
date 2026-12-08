#if DEBUG
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPersistence

  /// A single storage-boundary failure for the synthetic UI recovery scenario. All receipts
  /// and retries still pass through the real journal and coordinator.
  actor SyntheticUnsentCleanupJournal: UnsentPublicationPersisting {
    let base: UnsentPublicationStore
    private var failed = false
    init(_ base: UnsentPublicationStore) { self.base = base }
    func begin(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws -> Draft
    {
      try await base.begin(receipt, draft: draft, owner: owner)
    }
    func update(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
      try await base.update(receipt, owner: owner)
    }
    func release(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
      try await base.release(receipt, owner: owner)
    }
    func releaseUndispatched(
      _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID?
    ) async throws
      -> Draft
    {
      return try await base.releaseUndispatched(
        receipt, owner: owner, publicationAttempt: publicationAttempt)
    }
    func prepareCleanup(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
      if !failed {
        failed = true
        throw DraftError.changed
      }
      return try await base.prepareCleanup(receipt, owner: owner)
    }
    func complete(_ receipt: UnsentPublication, owner: AccountRef) async throws {
      try await base.complete(receipt, owner: owner)
    }
  }
#endif

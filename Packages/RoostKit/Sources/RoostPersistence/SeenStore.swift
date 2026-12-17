public import Foundation
public import RoostDomain
public import RoostIdentity

/// Exposure and reading history share a dedicated context, independent of drafts and media.
public struct SeenStore: SeenStoring {
  let access: ReadingPersistenceAccess
  public let policy: SeenPolicy
  public var readingHistory: ReadingHistoryStore { ReadingHistoryStore(access: access) }
  public var readingHistoryStore: any ReadingHistoryStoring { readingHistory }
  public init(persistence: PersistenceActor, policy: SeenPolicy = .standard) throws {
    try policy.validate()
    access = ReadingPersistenceAccess(persistence)
    self.policy = policy
  }
  /// Deletes the reading history of accounts that are no longer on this device.
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    let persistence = try await access.worker()
    return try await persistence.retainSeen(accounts)
  }
  public func synchronizeAccount(_ owner: AccountRef) async {
    guard let persistence = try? await access.worker() else { return }
    await persistence.synchronizeSeen(owner)
  }
  public func observe(_ event: SeenObservation) async throws -> SeenReceipt {
    let persistence = try await access.worker()
    return try await persistence.recordSeen(event, policy: policy)
  }
  /// Seen truth and the corresponding history summaries commit together once per batch.
  public func observe(_ batch: [SeenHistoryObservation]) async throws -> [SeenReceipt] {
    let persistence = try await access.worker()
    return try await persistence.recordSeenBatch(batch, policy: policy)
  }
  public func snapshot(owner: AccountRef) async throws -> SeenSnapshot {
    let persistence = try await access.worker()
    return try await persistence.seenSnapshot(owner: owner)
  }
  public func cleanup(owner: AccountRef, now: Date = Date(), force: Bool = false) async throws
    -> SeenCleanup
  {
    let persistence = try await access.worker()
    return try await persistence.cleanupSeen(owner: owner, policy: policy, now: now, force: force)
  }
}

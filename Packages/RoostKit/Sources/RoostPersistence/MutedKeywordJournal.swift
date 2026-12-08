public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

/// Account-partitioned JSON ledger (`MutedKeywords`, capped at 1 MiB and 4,096 retired IDs)
/// separate from SwiftData and draft payloads. Atomically retains the pending write receipt,
/// per-session retired IDs and bucket revisions; new sessions inherit the account's history while
/// stale session references are rejected. Corrupt or oversized files remain unreadable rather than
/// being reset to empty, and retired IDs are pruned only after a complete fresh read whose fence
/// succeeds and whose bucket revisions have not changed.
public nonisolated final class MutedKeywordJournal: MutedKeywordJournaling {
  public static let maximumBytes = 1024 * 1024
  public static let maximumRetiredIDs = 4_096
  private typealias Record = MutedKeywordJournalRecord
  private struct Key: Hashable {
    let scope: String
    let account: AccountID
  }
  private struct OperationClaim: Sendable {
    let token: UUID
    let owner: AccountRef
  }
  private static let operations = Mutex<[Key: OperationClaim]>([:])
  private static let files = Mutex(())
  private let scope: String
  private let state: Mutex<AccountReceiptStorage>
  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    scope = root.url.standardizedFileURL.resolvingSymlinksInPath().path
    state = Mutex(
      AccountReceiptStorage(root: root, name: "MutedKeywords", folders: false, fence: fence))
  }
  private func key(_ owner: AccountRef) -> Key { Key(scope: scope, account: owner.id) }
  private func key(_ account: AccountID) -> Key { Key(scope: scope, account: account) }
  public func acquire(owner: AccountRef) throws -> UUID {
    try Self.operations.withLock { values in
      let slotKey = key(owner)
      if let existing = values[slotKey],
        existing.owner.sessionGeneration >= owner.sessionGeneration
      {
        throw NotificationFilterError.pending
      }
      let id = UUID()
      values[slotKey] = OperationClaim(token: id, owner: owner)
      return id
    }
  }
  public func release(_ operation: UUID, owner: AccountRef) {
    Self.operations.withLock { values in
      let slotKey = key(owner)
      if let existing = values[slotKey], existing.token == operation, existing.owner == owner {
        values[slotKey] = nil
      }
    }
  }
  public func active(owner: AccountRef) -> Bool {
    Self.operations.withLock { $0[key(owner)]?.owner == owner }
  }
  public func synchronize(_ owners: Set<AccountRef>) throws {
    try Self.files.withLock { _ in try state.withLock { try $0.synchronize(owners) } }
  }
  public func removeAccount(_ account: AccountID) throws {
    Self.operations.withLock { values in
      values[key(account)] = nil
    }
    try Self.files.withLock { _ in try state.withLock { try $0.removeAccount(account) } }
  }
  public func pending(owner: AccountRef) throws -> MutedKeywordReceipt? {
    try Self.files.withLock { _ in try state.withLock { try Self.read(owner, files: $0)?.receipt } }
  }
  public func retiredIDs(owner: AccountRef) throws -> Set<String> {
    try Self.files.withLock { _ in
      try state.withLock { try Self.read(owner, files: $0)?.retiredIDs ?? [] }
    }
  }
  /// The stored file is the encoded record, so its size answers the byte limit without a
  /// read or re-encode. Only a file large enough to hold the retired-ID cap is decoded.
  public func needsReview(owner: AccountRef) throws -> Bool {
    let file = try state.withLock { try $0.file(owner) }
    guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
      return false
    }
    if size > Self.maximumBytes - 8_192 { return true }
    // Each retired ID takes at least three encoded bytes (quotes and a separator).
    guard size >= Self.maximumRetiredIDs * 3 else { return false }
    return try Self.files.withLock { _ in
      try state.withLock { files in
        (try Self.read(owner, files: files)?.retiredIDs.count ?? 0) >= Self.maximumRetiredIDs
      }
    }
  }
  public func historySnapshot(owner: AccountRef, after marker: RequestObservation) throws
    -> MutedKeywordHistorySnapshot
  {
    guard marker.owner == owner else { throw OwnershipError.superseded }
    return try Self.files.withLock { _ in
      try state.withLock { files in
        let record = try Self.read(owner, files: files)
        return .init(
          owner: owner, scope: scope, fence: DispatchFence(marker),
          revisions: record?.revisions ?? [:])
      }
    }
  }
  public func reconcileHistory(
    _ keywords: [MutedKeyword], observation: RequestObservation,
    snapshot: MutedKeywordHistorySnapshot, owner: AccountRef
  ) throws {
    guard snapshot.owner == owner, snapshot.scope == scope, observation.owner == owner else {
      throw OwnershipError.superseded
    }
    guard snapshot.fence.precedes(observation) else { throw NotificationFilterError.incomplete }
    try Self.files.withLock { _ in
      try state.withLock { files in
        guard var record = try Self.read(owner, files: files), keywords.allSatisfy(\.writable)
        else { return }
        if record.prune(absentFrom: Set(keywords.map(\.id)), snapshot: snapshot) {
          try Self.write(record, to: files.file(owner))
        }
      }
    }
  }
  public func claim(_ receipt: MutedKeywordReceipt, owner: AccountRef) throws {
    try Self.files.withLock { _ in
      try state.withLock { files in
        var record = try Self.read(owner, files: files) ?? Record(account: owner.id)
        guard receipt.valid, receipt.owner == owner.id, record.receipt == nil else {
          throw NotificationFilterError.pending
        }
        guard receipt.oldID.map({ !record.retiredIDs.contains($0) }) != false else {
          throw NotificationFilterError.staleIdentity
        }
        record.receipt = receipt
        record.rememberACK(owner: owner)
        try Self.write(record, to: files.file(owner))
      }
    }
  }
  public func update(_ receipt: MutedKeywordReceipt, owner: AccountRef) throws {
    try Self.files.withLock { _ in
      try state.withLock { files in
        guard var record = try Self.read(owner, files: files), let old = record.receipt,
          receipt.valid, receipt.owner == owner.id, old.id == receipt.id,
          old.operation == receipt.operation, old.intent == receipt.intent,
          old.oldID == receipt.oldID, old.startedAt == receipt.startedAt,
          !old.dispatched || receipt.dispatched,
          old.acknowledged == nil || old.acknowledged == receipt.acknowledged,
          old.dispatchFence == nil || old.dispatchFence == receipt.dispatchFence
        else { throw NotificationFilterError.persistence }
        record.receipt = receipt
        record.rememberACK(owner: owner)
        try Self.write(record, to: files.file(owner))
      }
    }
  }
  public func finish(
    _ receipt: MutedKeywordReceipt, owner: AccountRef, retiring: Set<String> = []
  ) throws {
    try Self.files.withLock { _ in
      try state.withLock { files in
        guard var record = try Self.read(owner, files: files), record.receipt?.id == receipt.id
        else {
          throw NotificationFilterError.persistence
        }
        record.rememberACK(owner: owner)
        record.retire(retiring, session: owner.sessionGeneration, renew: true)
        record.receipt = nil
        try Self.write(record, to: files.file(owner))
      }
    }
  }
  private static func read(_ owner: AccountRef, files: AccountReceiptStorage) throws -> Record? {
    let file = try files.file(owner)
    if let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      size > maximumBytes
    {
      throw NotificationFilterError.capacity
    }
    guard
      let record: Record = try files.read(
        file, maximumBytes: maximumBytes,
        corrupt: NotificationFilterError.persistence)
    else { return nil }
    guard record.account == owner.id,
      record.receipt.map({ $0.owner == owner.id && $0.valid }) != false,
      Set(record.retirements.map(\.sessionGeneration)).count == record.retirements.count,
      record.retirements.allSatisfy({ !$0.ids.isEmpty && $0.ids.allSatisfy({ !$0.isEmpty }) })
    else { throw NotificationFilterError.persistence }
    return record
  }
  private static func write(_ record: Record, to file: URL) throws {
    guard record.retiredIDs.count <= maximumRetiredIDs else {
      throw NotificationFilterError.capacity
    }
    let data = try JSONEncoder().encode(record)
    guard data.count <= maximumBytes else { throw NotificationFilterError.capacity }
    try AtomicCacheFile().write(data, to: file)
  }
}

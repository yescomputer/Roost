import Foundation
public import RoostDomain
public import RoostIdentity

/// Durable per-account chat outbox beside the database, outside cache cleanup and excluded from
/// device backup. All mutations execute atomically inside the actor with no suspension points
/// between read, validation, and atomic rename.
public actor ChatOutboxJournal: ChatOutboxCommands {
  public static let maximumItems = 100
  public static let maximumBytes = 262_144

  private struct Record: Codable {
    let version: Int
    let account: AccountID
    let items: [ChatOutboxItem]
  }

  private struct ClaimKey: Hashable {
    let owner: AccountRef
    let dedupKey: String
    let attempt: Int
  }

  private let directory: URL
  private let fence: DurableAccountReceipts?
  private var files: AccountReceiptStorage
  private var activeClaims: Set<ClaimKey> = []
  /// Each account's items as last read or written; only this actor writes the file, so a send
  /// reads it once instead of on every step.
  private var cached: [AccountRef: [ChatOutboxItem]] = [:]
  private var directoryPrepared = false
  /// Room kept when queueing, so the later `.dispatching` state of any item always fits.
  private static let dispatchHeadroom = 512

  public init(root: ApplicationSupportRoot, fence: DurableAccountReceipts? = nil) {
    directory = root.url.appendingPathComponent("ChatOutbox", isDirectory: true)
    self.fence = fence
    files = AccountReceiptStorage(root: root, name: "ChatOutbox", folders: false, fence: fence)
  }

  public func synchronize(_ owners: Set<AccountRef>) throws {
    activeClaims = activeClaims.filter { owners.contains($0.owner) }
    cached = cached.filter { owners.contains($0.key) }
    try files.synchronize(owners)
  }

  public func removeAccount(_ account: AccountID) throws {
    activeClaims = activeClaims.filter { $0.owner.id != account }
    cached = cached.filter { $0.key.id != account }
    directoryPrepared = false
    try files.removeAccount(account)
  }

  public func items(for owner: AccountRef) throws -> [ChatOutboxItem] {
    try readNormalized(for: owner)
  }

  public func enqueue(_ item: ChatOutboxItem, for owner: AccountRef) throws -> ChatOutboxItem {
    var items = try readNormalized(for: owner)
    if let existing = items.first(where: { $0.dedupKey == item.dedupKey }) {
      return existing
    }
    if items.count >= Self.maximumItems {
      if let confirmedIndex = items.firstIndex(where: { !$0.isPending }) {
        items.remove(at: confirmedIndex)
      } else {
        throw ChatError.outboxFull
      }
    }
    items.append(item)
    // Fixed headroom keeps claiming this item into `.dispatching` later within `maximumBytes`.
    try writeBounded(items, for: owner, headroom: Self.dispatchHeadroom)
    return item
  }

  public func claimNext(for owner: AccountRef, excluding: Set<String>) throws -> OutboxClaim? {
    var items = try readNormalized(for: owner)
    guard
      let index = items.firstIndex(where: { $0.canAutoRetry && !excluding.contains($0.dedupKey) })
    else { return nil }
    items[index].attempts += 1
    let attempt = items[index].attempts
    items[index].state = .dispatching(attempt: attempt)
    let claimed = items[index]
    try writeBounded(items, for: owner)
    activeClaims.insert(ClaimKey(owner: owner, dedupKey: claimed.dedupKey, attempt: attempt))
    return OutboxClaim(owner: owner, dedupKey: claimed.dedupKey, attempt: attempt, item: claimed)
  }

  @discardableResult
  public func settle(_ claim: OutboxClaim, evidence: OutboxDeliveryEvidence) throws
    -> ChatOutboxItem?
  {
    let key = ClaimKey(
      owner: claim.owner, dedupKey: claim.dedupKey, attempt: claim.attempt)
    var items = try readNormalized(for: claim.owner)
    guard
      let index = items.firstIndex(where: {
        $0.dedupKey == claim.dedupKey && $0.state == .dispatching(attempt: claim.attempt)
      })
    else {
      activeClaims.remove(key)
      return nil
    }
    switch evidence {
    case .confirmed(let messageID):
      items[index].state = .confirmed(messageID: messageID)
      items[index].text = ""
    case .definitelyUnsent:
      items[index].state = items[index].attempts >= items[index].maxAttempts ? .exhausted : .queued
    case .uncertain:
      items[index].state = .uncertain
    }
    let updated = items[index]
    try writeBounded(items, for: claim.owner)
    activeClaims.remove(key)
    return updated
  }

  @discardableResult
  public func confirmFromRead(
    dedupKey: String, messageID: String, for owner: AccountRef
  ) throws -> ChatOutboxItem? {
    var items = try readNormalized(for: owner)
    guard let index = items.firstIndex(where: { $0.dedupKey == dedupKey }) else { return nil }
    if case .confirmed = items[index].state {
      return items[index]
    }
    if case .dispatching(let attempt) = items[index].state {
      activeClaims.remove(ClaimKey(owner: owner, dedupKey: dedupKey, attempt: attempt))
    }
    items[index].state = .confirmed(messageID: messageID)
    items[index].text = ""
    let updated = items[index]
    try writeBounded(items, for: owner)
    return updated
  }

  private func readNormalized(for owner: AccountRef) throws -> [ChatOutboxItem] {
    let url = try files.file(owner)
    let stored: [ChatOutboxItem]
    var version = 2
    if let known = cached[owner] {
      stored = known
    } else {
      guard
        let record: Record = try files.read(
          url, maximumBytes: Self.maximumBytes, corrupt: ChatError.corruptJournal)
      else {
        cached[owner] = []
        return []
      }
      guard record.version == 1 || record.version == 2, record.account == owner.id,
        record.items.count <= Self.maximumItems
      else {
        throw ChatError.corruptJournal
      }
      stored = record.items
      version = record.version
    }
    var dirty = false
    let normalized = stored.map { item -> ChatOutboxItem in
      var copy = item
      switch copy.state {
      case .dispatching(let attempt):
        let key = ClaimKey(owner: owner, dedupKey: copy.dedupKey, attempt: attempt)
        if !activeClaims.contains(key) {
          copy.state = .uncertain
          dirty = true
        }
      case .queued where version == 1 && copy.attempts > 0:
        copy.state = .uncertain
        dirty = true
      case .confirmed where !copy.text.isEmpty:
        copy.text = ""
        dirty = true
      default:
        break
      }
      return copy
    }
    if dirty {
      try writeBounded(normalized, for: owner)
    } else {
      cached[owner] = normalized
    }
    return normalized
  }

  private func writeBounded(
    _ items: [ChatOutboxItem], for owner: AccountRef, headroom: Int = 0
  ) throws {
    guard items.count <= Self.maximumItems else { throw ChatError.outboxFull }
    let perform: () throws -> Void = {
      let url = try self.files.file(owner)
      if items.isEmpty {
        if FileManager.default.fileExists(atPath: url.path) {
          try FileManager.default.removeItem(at: url)
        }
        return
      }
      let data = try JSONEncoder().encode(Record(version: 2, account: owner.id, items: items))
      guard data.count + headroom <= Self.maximumBytes else { throw ChatError.messageTooLarge }
      try self.ensureBackupExcludedDirectory()
      try AtomicCacheFile().write(data, to: url)
    }
    do {
      if let fence {
        try fence.withWrite(owner: owner, perform)
      } else {
        try perform()
      }
    } catch {
      // What is on disk is unknown now; the next step reads it, and prepares the folder, again.
      cached[owner] = nil
      directoryPrepared = false
      throw error
    }
    cached[owner] = items
  }

  /// Creates the directory and marks it excluded from backup once per process.
  private func ensureBackupExcludedDirectory() throws {
    guard !directoryPrepared else { return }
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var dir = directory
    try dir.setResourceValues(values)
    directoryPrepared = true
  }
}

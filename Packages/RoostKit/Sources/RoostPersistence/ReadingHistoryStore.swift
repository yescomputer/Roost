public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// User-managed reading history, independent of the exposure feedback queue and timeline cache.
/// Supports configurable 7/30/90-day retention (default 90 days, capped per account), uses a
/// monotonic observation order rather than millisecond timestamps alone for MRU ordering, and is
/// cleaned on its own schedule without affecting drafts or credentials.
public struct ReadingHistoryStore: ReadingHistoryStoring {
  let access: ReadingPersistenceAccess
  public init(persistence: PersistenceActor) { access = ReadingPersistenceAccess(persistence) }
  init(access: ReadingPersistenceAccess) { self.access = access }
  public func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date = Date()) async throws
    -> [ReadingHistoryEntry]
  {
    let persistence = await access.worker()
    return try await persistence.readHistoryEntries(posts, owner: owner, now: now)
  }
  public func synchronize(_ owner: AccountRef) async {
    let persistence = await access.worker()
    await persistence.synchronizeReadingHistory(owner)
  }
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    let persistence = await access.worker()
    return try await persistence.retainReadingHistory(accounts)
  }
  public func ticket(owner: AccountRef, startedAt: Date = Date()) async throws
    -> ReadingHistoryTicket?
  {
    let persistence = await access.worker()
    return try await persistence.readingHistoryTicket(owner: owner, startedAt: startedAt)
  }
  public func record(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    ticket: ReadingHistoryTicket
  ) async throws {
    let persistence = await access.worker()
    return try await persistence.recordReadingHistory(
      event, receipt: receipt, content: content, ticket: ticket)
  }
  public func read(
    owner: AccountRef, query: ReadingHistoryQuery = .init(),
    cursor: ReadingHistoryCursor? = nil, limit: Int = 50, now: Date = Date()
  ) async throws -> ReadingHistoryPage {
    let persistence = await access.worker()
    return try await persistence.readReadingHistory(
      owner: owner, query: query, cursor: cursor, limit: limit, now: now)
  }
  public func delete(_ post: PostIdentity?, owner: AccountRef, now: Date = Date()) async throws {
    let persistence = await access.worker()
    return try await persistence.eraseReadingHistory(post, owner: owner, now: now)
  }
  public func setRetention(days: Int, owner: AccountRef, now: Date = Date()) async throws {
    let persistence = await access.worker()
    return try await persistence.changeReadingHistoryRetention(days: days, owner: owner, now: now)
  }
  public func cleanup(owner: AccountRef, now: Date = Date()) async throws {
    let persistence = await access.worker()
    return try await persistence.cleanupReadingHistory(owner: owner, now: now)
  }
  /// Updates existing summaries only; reading this page never creates an exposure.
  public func updateStatuses(_ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef)
    async throws
  {
    let persistence = await access.worker()
    return try await persistence.updateReadingHistoryStatuses(states, owner: owner)
  }
}

extension ReadingPersistenceActor {
  func synchronizeReadingHistory(_ owner: AccountRef) {
    historyGenerations[owner.id] = max(owner.sessionGeneration, historyGenerations[owner.id] ?? 0)
  }
  func validateHistory(_ owner: AccountRef) throws {
    try Task.checkCancellation()
    if let retired = retiredGenerations[owner.id], owner.sessionGeneration <= retired {
      throw ReadingHistoryError.superseded
    }
    guard owner.sessionGeneration >= (historyGenerations[owner.id] ?? 0),
      !removedHistoryAccounts.contains(owner.id), historyAccounts?.contains(owner.id) != false
    else { throw ReadingHistoryError.superseded }
    // The account row is re-read on every call (a batch calls this once per owner): a re-login
    // advances it on another actor without notifying this one.
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    if let row = try? modelContext.fetch(descriptor).first {
      if row.pendingRemoval {
        throw ReadingHistoryError.superseded
      }
      if let rowGeneration = UInt64(row.generation), owner.sessionGeneration < rowGeneration {
        throw ReadingHistoryError.superseded
      }
    }
    synchronizeReadingHistory(owner)
  }
  private func historyTransaction<T>(_ body: () throws -> T) throws -> T {
    do {
      let result = try body()
      try Task.checkCancellation()
      if modelContext.hasChanges {
        try modelContext.saveRecordingFailure()
        commitCount += 1
      }
      return result
    } catch {
      modelContext.rollback()
      seenCapacity.removeAll()
      resetHistoryCaches()
      throw error
    }
  }
  private func historyKey(_ post: PostIdentity) -> String {
    post.provider.rawValue + ":" + post.postID
  }
  private func historyRow(_ post: PostIdentity, account: AccountID) throws -> ReadingHistoryRecord?
  {
    let key = account.storageKey
    let postKey = historyKey(post)
    var query = FetchDescriptor<ReadingHistoryRecord>(
      predicate: #Predicate { $0.accountKey == key && $0.postKey == postKey })
    query.fetchLimit = 1
    return try modelContext.fetch(query).first
  }
  private func historyPolicyRow(_ account: AccountID) throws -> ReadingHistoryPolicyRecord {
    let key = account.storageKey
    var query = FetchDescriptor<ReadingHistoryPolicyRecord>(
      predicate: #Predicate { $0.accountKey == key })
    query.fetchLimit = 1
    if let row = try modelContext.fetch(query).first { return row }
    let row = ReadingHistoryPolicyRecord(accountKey: key)
    modelContext.insert(row)
    return row
  }
  /// Cached policy values; a missing row is created once inside the caller's transaction, and a
  /// rollback clears the cache with it.
  func historyPolicy(_ account: AccountID) throws -> HistoryPolicy {
    if let cached = historyPolicies[account] { return cached }
    let row = try historyPolicyRow(account)
    let value = HistoryPolicy(
      retentionDays: row.retentionDays, revision: row.revision, changedAt: row.changedAt)
    historyPolicies[account] = value
    return value
  }
  private func changeHistoryPolicy(_ account: AccountID, retentionDays: Int? = nil, now: Date)
    throws
  {
    let row = try historyPolicyRow(account)
    if let retentionDays { row.retentionDays = retentionDays }
    row.revision = UUID()
    row.changedAt = now
    historyPolicies[account] = HistoryPolicy(
      retentionDays: row.retentionDays, revision: row.revision, changedAt: row.changedAt)
  }
  private func decodeHistory(_ row: ReadingHistoryRecord) -> ReadingHistoryEntry? {
    guard let id = try? JSONDecoder().decode(PostIdentity.self, from: row.identity),
      row.postKey == historyKey(id), let status = ReadingHistoryStatus(rawValue: row.status)
    else { return nil }
    let content = row.content.flatMap {
      try? JSONDecoder().decode(ReadingHistoryContent.self, from: $0)
    }
    return ReadingHistoryEntry(
      id: id, lastObservedAt: row.observedAt, observationOrder: row.observationOrder,
      content: content, status: content == nil && status == .saved ? .missing : status)
  }
  func readHistoryEntries(_ posts: [PostIdentity], owner: AccountRef, now: Date) throws
    -> [ReadingHistoryEntry]
  {
    try validateHistory(owner)
    return try historyTransaction {
      let cutoff = now.addingTimeInterval(
        -Double(try historyPolicy(owner.id).retentionDays) * 86_400)
      return try posts.compactMap { post in
        guard let row = try historyRow(post, account: owner.id), row.observedAt >= cutoff else {
          return nil
        }
        return decodeHistory(row)
      }
    }
  }
  func readingHistoryTicket(owner: AccountRef, startedAt: Date) throws -> ReadingHistoryTicket? {
    try validateHistory(owner)
    return try historyTransaction {
      let policy = try historyPolicy(owner.id)
      guard startedAt > policy.changedAt else { return nil }
      return ReadingHistoryTicket(owner: owner, revision: policy.revision, startedAt: startedAt)
    }
  }
  func recordReadingHistory(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    ticket: ReadingHistoryTicket
  ) throws {
    try validateHistory(event.owner)
    try historyTransaction {
      try applyReadingHistory(
        event, receipt: receipt, content: content, owner: ticket.owner,
        startedAt: ticket.startedAt, revision: ticket.revision)
    }
  }

  /// Applies one summary inside the caller's transaction after the caller validated
  /// `event.owner`. A captured ticket's `revision` must still match; without one, the exposure
  /// must have started after the last clear or retention change.
  func applyReadingHistory(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    owner: AccountRef, startedAt: Date, revision: UUID?
  ) throws {
    guard owner == event.owner, event.occurrence.entry.query.account == event.owner.id,
      receipt.observationID == event.id, receipt.observationOrder > 0,
      event.observedAt.timeIntervalSinceReferenceDate.isFinite
    else { throw ReadingHistoryError.invalid }
    let account = event.owner.id
    let policy = try historyPolicy(account)
    guard revision.map({ $0 == policy.revision }) ?? true, startedAt > policy.changedAt,
      startedAt.timeIntervalSinceReferenceDate.isFinite
    else { return }
    let post = event.occurrence.post
    let existing = try historyRow(post, account: account)
    guard existing?.status != ReadingHistoryStatus.deleted.rawValue,
      (existing?.observationOrder ?? 0) < receipt.observationOrder
    else { return }
    let row =
      try existing
      ?? ReadingHistoryRecord(
        accountKey: account.storageKey, postKey: historyKey(post),
        identity: JSONEncoder().encode(post), date: event.observedAt,
        order: receipt.observationOrder)
    row.observedAt = max(row.observedAt, event.observedAt)
    row.observationOrder = receipt.observationOrder
    if let content {
      let data = try JSONEncoder().encode(content)
      guard data.count <= 128 * 1024 else { throw ReadingHistoryError.invalid }
      row.content = data
      row.searchText = [content.text, content.authorName, content.authorHandle].compactMap(\.self)
        .joined(separator: "\n")
      row.kinds = content.kinds.sorted { $0.rawValue < $1.rawValue }.map {
        "|" + $0.rawValue + "|"
      }.joined()
      row.status = ReadingHistoryStatus.saved.rawValue
    }
    guard existing == nil else { return }
    // A bound on local summaries, independent of the exposure queue's capacity. Only inserts
    // change the count, which is fetched once and then maintained in memory.
    let key = account.storageKey
    let count =
      try historyCounts[account]
      ?? modelContext.fetchCount(
        FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
    modelContext.insert(row)
    var total = count + 1
    let excess = total - Self.maximumHistoryRows
    if excess > 0 {
      var oldest = FetchDescriptor<ReadingHistoryRecord>(
        predicate: #Predicate { $0.accountKey == key },
        sortBy: [SortDescriptor(\.observationOrder)])
      oldest.fetchLimit = excess
      for old in try modelContext.fetch(oldest) {
        modelContext.delete(old)
        total -= 1
      }
    }
    historyCounts[account] = total
  }
  static let maximumHistoryRows = 10_000
  func readReadingHistory(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) throws -> ReadingHistoryPage {
    try validateHistory(owner)
    guard (1...200).contains(limit), query.text.utf8.count <= 4096 else {
      throw ReadingHistoryError.invalid
    }
    return try historyTransaction {
      let policy = try historyPolicy(owner.id)
      if let cursor, cursor.revision != policy.revision || cursor.query != query {
        throw ReadingHistoryError.changed
      }
      // Reads filter expired rows; only cleanup and retention changes delete them.
      let cutoff = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
      let key = owner.id.storageKey
      let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
      let kind = query.kind.map { "|" + $0.rawValue + "|" } ?? ""
      let since = max(cutoff, query.since ?? cutoff)
      let order = cursor?.order ?? Int64.max
      let ceiling = cursor?.ceiling ?? Int64.max
      var descriptor = FetchDescriptor<ReadingHistoryRecord>(
        predicate: #Predicate {
          $0.accountKey == key && $0.observedAt >= since && $0.observationOrder < order
            && $0.observationOrder <= ceiling
            && (text.isEmpty || $0.searchText.localizedStandardContains(text))
            && (kind.isEmpty || $0.kinds.contains(kind))
        }, sortBy: [SortDescriptor(\.observationOrder, order: .reverse)])
      descriptor.fetchLimit = limit + 1
      let fetched = try modelContext.fetch(descriptor)
      let rows = Array(fetched.prefix(limit))
      var unreadable = 0
      let entries = rows.compactMap { row -> ReadingHistoryEntry? in
        guard let id = try? JSONDecoder().decode(PostIdentity.self, from: row.identity),
          row.postKey == historyKey(id), let status = ReadingHistoryStatus(rawValue: row.status)
        else {
          unreadable += 1
          return nil
        }
        let content = row.content.flatMap {
          try? JSONDecoder().decode(ReadingHistoryContent.self, from: $0)
        }
        if row.content != nil && content == nil { unreadable += 1 }
        return ReadingHistoryEntry(
          id: id, lastObservedAt: row.observedAt,
          observationOrder: row.observationOrder, content: content,
          status: content == nil && status == .saved ? .missing : status)
      }
      let next =
        fetched.count > limit
        ? rows.last.map {
          ReadingHistoryCursor(
            revision: policy.revision, query: query, order: $0.observationOrder,
            ceiling: cursor?.ceiling ?? fetched.first?.observationOrder ?? 0)
        } : nil
      return ReadingHistoryPage(
        entries: entries, next: next, retentionDays: policy.retentionDays,
        unreadableCount: unreadable)
    }
  }
  func eraseReadingHistory(_ post: PostIdentity?, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    try historyTransaction {
      if let post {
        if let row = try historyRow(post, account: owner.id) {
          modelContext.delete(row)
          if let count = historyCounts[owner.id] { historyCounts[owner.id] = max(0, count - 1) }
        }
      } else {
        let key = owner.id.storageKey
        for row in try modelContext.fetch(
          FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
        {
          modelContext.delete(row)
        }
        historyCounts[owner.id] = 0
      }
      try changeHistoryPolicy(owner.id, now: now)
    }
  }
  private func pruneHistory(_ account: AccountID, cutoff: Date) throws {
    let key = account.storageKey
    let expired = FetchDescriptor<ReadingHistoryRecord>(
      predicate: #Predicate { $0.accountKey == key && $0.observedAt < cutoff })
    var removed = 0
    for row in try modelContext.fetch(expired) {
      modelContext.delete(row)
      removed += 1
    }
    if removed > 0, let count = historyCounts[account] {
      historyCounts[account] = max(0, count - removed)
    }
  }
  func cleanupReadingHistory(owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    try historyTransaction {
      let policy = try historyPolicy(owner.id)
      try pruneHistory(
        owner.id, cutoff: now.addingTimeInterval(-Double(policy.retentionDays) * 86_400))
    }
  }
  func changeReadingHistoryRetention(days: Int, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    guard [7, 30, 90].contains(days) else { throw ReadingHistoryError.invalid }
    try historyTransaction {
      try changeHistoryPolicy(owner.id, retentionDays: days, now: now)
      let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
      try pruneHistory(owner.id, cutoff: cutoff)
    }
  }
  func updateReadingHistoryStatuses(
    _ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef
  ) throws {
    try validateHistory(owner)
    try historyTransaction {
      for (post, state) in states where state == .deleted || state == .unavailable {
        guard let row = try historyRow(post, account: owner.id), row.status != "deleted" else {
          continue
        }
        row.content = nil
        row.searchText = ""
        row.kinds = ""
        row.status = state.rawValue
      }
    }
  }
  func retainReadingHistory(_ accounts: Set<AccountID>) throws {
    var effectiveAccounts = accounts
    var liveGenerations: [AccountID: UInt64] = [:]
    try historyTransaction {
      var keys = Set(accounts.map(\.storageKey))
      // Preserve reading history for any account currently registered (and not pending removal)
      // in the shared SwiftData store even when a caller supplies a stale sampled account set,
      // and capture its live session generation so older retired generations stay rejected.
      let registeredRows = try modelContext.fetch(FetchDescriptor<AccountRecord>())
      for row in registeredRows where !row.pendingRemoval {
        keys.insert(row.key)
        if let provider = Provider(rawValue: row.provider), !row.userID.isEmpty {
          let account = AccountID(provider: provider, userID: row.userID)
          effectiveAccounts.insert(account)
          if let rowGeneration = UInt64(row.generation) {
            liveGenerations[account] = max(liveGenerations[account] ?? 0, rowGeneration)
          }
        }
      }
      // Count first so a sweep with nothing orphaned hydrates and deletes no rows.
      let kept = Array(keys)
      let orphanedRows = #Predicate<ReadingHistoryRecord> { !kept.contains($0.accountKey) }
      if try modelContext.fetchCount(FetchDescriptor(predicate: orphanedRows)) > 0 {
        try modelContext.delete(model: ReadingHistoryRecord.self, where: orphanedRows)
      }
      let orphanedPolicies = #Predicate<ReadingHistoryPolicyRecord> {
        !kept.contains($0.accountKey)
      }
      if try modelContext.fetchCount(FetchDescriptor(predicate: orphanedPolicies)) > 0 {
        try modelContext.delete(model: ReadingHistoryPolicyRecord.self, where: orphanedPolicies)
      }
    }
    for (account, generation) in liveGenerations {
      historyGenerations[account] = max(historyGenerations[account] ?? 0, generation)
    }
    historyAccounts = effectiveAccounts
    removedHistoryAccounts.subtract(effectiveAccounts)
    historyPolicies = historyPolicies.filter { effectiveAccounts.contains($0.key) }
    historyCounts = historyCounts.filter { effectiveAccounts.contains($0.key) }
  }
}

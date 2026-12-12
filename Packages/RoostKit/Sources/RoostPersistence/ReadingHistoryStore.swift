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
    try ReadingHistoryReadEngine.validateAccountRecord(owner, in: modelContext)
    synchronizeReadingHistory(owner)
  }
  private func invalidateHistoryReads(for account: AccountID) {
    for (id, owner) in activeHistoryReads where owner == account {
      activeHistoryReads.removeValue(forKey: id)
    }
  }

  private func historyTransaction<T>(for account: AccountID? = nil, _ body: () throws -> T) throws
    -> T
  {
    do {
      let result = try body()
      try Task.checkCancellation()
      if modelContext.hasChanges {
        try modelContext.saveRecordingFailure()
        commitCount += 1
        if let account { invalidateHistoryReads(for: account) }
      }
      return result
    } catch {
      modelContext.rollback()
      seenCapacity.removeAll()
      resetHistoryCaches()
      throw error
    }
  }
  /// Per-transaction state for reading-history writes: holds prefetched persisted rows, updated
  /// persisted rows, and detached inserts so capacity eviction fetches run before any pending
  /// `ReadingHistoryRecord` insert or delete and rank candidates by their final order.
  struct ReadingHistoryBatchState {
    var prefetchedAccounts: Set<AccountID> = []
    var rowsByAccount: [AccountID: [String: ReadingHistoryRecord]] = [:]
    var updatedRowsByAccount: [AccountID: [String: ReadingHistoryRecord]] = [:]
    var pendingInsertsByAccount: [AccountID: [String: ReadingHistoryRecord]] = [:]
    let encoder = JSONEncoder()
  }
  func historyKey(_ post: PostIdentity) -> String {
    ReadingHistoryReadEngine.historyKey(post)
  }
  static let historyLookupChunkSize = 256
  static let maxOffloadedReadAttempts = 3
  private func readingHistoryReader() -> ReadingHistoryReadWorker {
    if let historyReader { return historyReader }
    let reader = ReadingHistoryReadWorker(modelContainer: modelContainer)
    historyReader = reader
    return reader
  }
  private func ensureHistoryPolicy(_ account: AccountID) throws -> HistoryPolicy {
    if let cached = historyPolicies[account] { return cached }
    return try historyTransaction(for: account) { try historyPolicy(account) }
  }
  private func historyRows(
    for postKeys: [String], account: AccountID, since cutoff: Date? = nil
  ) throws -> [String: ReadingHistoryRecord] {
    guard !postKeys.isEmpty else { return [:] }
    let accountKey = account.storageKey
    let uniqueKeys = ReadingHistoryReadEngine.deduplicatedKeys(postKeys)
    var rowsByKey: [String: ReadingHistoryRecord] = [:]
    rowsByKey.reserveCapacity(uniqueKeys.count)
    for start in stride(from: 0, to: uniqueKeys.count, by: Self.historyLookupChunkSize) {
      try Task.checkCancellation()
      let end = min(start + Self.historyLookupChunkSize, uniqueKeys.count)
      let chunk =
        start == 0 && end == uniqueKeys.count ? uniqueKeys : Array(uniqueKeys[start..<end])
      for row in try ReadingHistoryReadEngine.fetchHistoryRowsChunk(
        chunk, accountKey: accountKey, since: cutoff, in: modelContext)
      {
        rowsByKey[row.postKey] = row
      }
    }
    return rowsByKey
  }
  func prefetchReadingHistory(
    for postKeysByAccount: [AccountID: [String]], state: inout ReadingHistoryBatchState
  ) throws {
    for (account, postKeys) in postKeysByAccount where !postKeys.isEmpty {
      state.rowsByAccount[account] = try historyRows(for: postKeys, account: account)
      state.prefetchedAccounts.insert(account)
    }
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
  private func historyPolicyRow(_ account: AccountID) throws
    -> (row: ReadingHistoryPolicyRecord, inserted: Bool)
  {
    let key = account.storageKey
    var query = FetchDescriptor<ReadingHistoryPolicyRecord>(
      predicate: #Predicate { $0.accountKey == key })
    query.fetchLimit = 1
    if let row = try modelContext.fetch(query).first { return (row, false) }
    let row = ReadingHistoryPolicyRecord(accountKey: key)
    modelContext.insert(row)
    return (row, true)
  }
  /// Cached policy values; a missing row is created once inside the caller's transaction, and a
  /// rollback clears the cache with it.
  private func loadHistoryPolicy(_ account: AccountID) throws
    -> (policy: HistoryPolicy, inserted: Bool)
  {
    if let cached = historyPolicies[account] { return (cached, false) }
    let loaded = try historyPolicyRow(account)
    let value = HistoryPolicy(
      retentionDays: loaded.row.retentionDays, revision: loaded.row.revision,
      changedAt: loaded.row.changedAt)
    historyPolicies[account] = value
    return (value, loaded.inserted)
  }
  func historyPolicy(_ account: AccountID) throws -> HistoryPolicy {
    try loadHistoryPolicy(account).policy
  }
  private func changeHistoryPolicy(_ account: AccountID, retentionDays: Int? = nil, now: Date)
    throws
  {
    let row = try historyPolicyRow(account).row
    if let retentionDays { row.retentionDays = retentionDays }
    row.revision = UUID()
    row.changedAt = now
    historyPolicies[account] = HistoryPolicy(
      retentionDays: row.retentionDays, revision: row.revision, changedAt: row.changedAt)
  }
  func readHistoryEntries(_ posts: [PostIdentity], owner: AccountRef, now: Date) async throws
    -> [ReadingHistoryEntry]
  {
    try validateHistory(owner)
    guard !posts.isEmpty else { return [] }
    if posts.count <= Self.historyLookupChunkSize {
      return try readHistoryEntriesSerially(posts, owner: owner, now: now)
    }
    let reader = readingHistoryReader()
    for attempt in 0..<Self.maxOffloadedReadAttempts {
      let policy = try ensureHistoryPolicy(owner.id)
      let id = UUID()
      activeHistoryReads[id] = owner.id
      defer { activeHistoryReads.removeValue(forKey: id) }
      let cutoff = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
      let afterChunk = historyReadHooks.afterEntriesChunk
      historyOffloadedReadAttempts += 1
      let entries = try await reader.readEntries(
        posts, owner: owner, cutoff: cutoff, attempt: attempt, afterChunk: afterChunk)
      try validateHistory(owner)
      if activeHistoryReads[id] == owner.id, historyPolicies[owner.id] == policy {
        return entries
      }
    }
    historyReadFallbackCount += 1
    return try readHistoryEntriesSerially(posts, owner: owner, now: now)
  }
  private func readHistoryEntriesSerially(
    _ posts: [PostIdentity], owner: AccountRef, now: Date
  ) throws -> [ReadingHistoryEntry] {
    try historyTransaction(for: owner.id) {
      guard !posts.isEmpty else { return [] }
      let cutoff = now.addingTimeInterval(
        -Double(try historyPolicy(owner.id).retentionDays) * 86_400)
      var lookup = ReadingHistoryReadEngine.EntryLookup(
        posts, accountKey: owner.id.storageKey, cutoff: cutoff)
      for start in lookup.starts { try lookup.read(at: start, in: modelContext) }
      return lookup.entries
    }
  }
  func readingHistoryTicket(owner: AccountRef, startedAt: Date) throws -> ReadingHistoryTicket? {
    try validateHistory(owner)
    return try historyTransaction(for: owner.id) {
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
    try historyTransaction(for: event.owner.id) {
      var history = ReadingHistoryBatchState()
      try applyReadingHistory(
        event, receipt: receipt, content: content, owner: ticket.owner,
        startedAt: ticket.startedAt, revision: ticket.revision, state: &history)
      try finalizeReadingHistory(history)
    }
  }

  /// Applies one summary inside the caller's transaction after the caller validated
  /// `event.owner`. A captured ticket's `revision` must still match; without one, the exposure
  /// must have started after the last clear or retention change. Callers must call
  /// `finalizeReadingHistory` before saving the transaction.
  func applyReadingHistory(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    owner: AccountRef, startedAt: Date, revision: UUID?,
    state: inout ReadingHistoryBatchState
  ) throws {
    guard owner == event.owner, event.occurrence.entry.query.account == event.owner.id,
      receipt.observationID == event.id, receipt.observationOrder > 0,
      event.observedAt.timeIntervalSinceReferenceDate.isFinite
    else { throw ReadingHistoryError.invalid }
    let account = event.owner.id
    let loadedPolicy = try loadHistoryPolicy(account)
    if loadedPolicy.inserted { invalidateHistoryReads(for: account) }
    let policy = loadedPolicy.policy
    guard revision.map({ $0 == policy.revision }) ?? true, startedAt > policy.changedAt,
      startedAt.timeIntervalSinceReferenceDate.isFinite
    else { return }
    let post = event.occurrence.post
    let postKey = historyKey(post)
    let existing: ReadingHistoryRecord?
    if let cached = state.rowsByAccount[account]?[postKey] {
      existing = cached
    } else if state.prefetchedAccounts.contains(account) {
      existing = nil
    } else {
      let fetched = try historyRow(post, account: account)
      if let fetched {
        state.rowsByAccount[account, default: [:]][postKey] = fetched
      }
      existing = fetched
    }
    guard existing?.status != ReadingHistoryStatus.deleted.rawValue,
      (existing?.observationOrder ?? 0) < receipt.observationOrder
    else { return }
    let encodedContent: Data?
    if let content {
      let data = try state.encoder.encode(content)
      guard data.count <= 128 * 1024 else { throw ReadingHistoryError.invalid }
      encodedContent = data
    } else {
      encodedContent = nil
    }
    let row: ReadingHistoryRecord
    if let existing {
      row = existing
      if state.pendingInsertsByAccount[account]?[postKey] == nil {
        state.updatedRowsByAccount[account, default: [:]][postKey] = existing
      }
    } else {
      row = ReadingHistoryRecord(
        accountKey: account.storageKey, postKey: postKey,
        identity: try state.encoder.encode(post), date: event.observedAt,
        order: receipt.observationOrder)
      state.rowsByAccount[account, default: [:]][postKey] = row
      state.pendingInsertsByAccount[account, default: [:]][postKey] = row
    }
    invalidateHistoryReads(for: account)
    row.observedAt = max(row.observedAt, event.observedAt)
    row.observationOrder = receipt.observationOrder
    if let content, let encodedContent {
      row.content = encodedContent
      row.searchText = [content.text, content.authorName, content.authorHandle].compactMap(\.self)
        .joined(separator: "\n")
      row.kinds = content.kinds.sorted { $0.rawValue < $1.rawValue }.map {
        "|" + $0.rawValue + "|"
      }.joined()
      row.status = ReadingHistoryStatus.saved.rawValue
    }
  }

  /// Inserts surviving new rows and evicts the truly oldest rows by final `observationOrder`.
  /// All bounded oldest-row fetches complete before any `ReadingHistoryRecord` insert or delete
  /// enters `modelContext`, avoiding SwiftData `fetchLimit` distortion under pending changes.
  func finalizeReadingHistory(_ state: ReadingHistoryBatchState) throws {
    guard !state.pendingInsertsByAccount.isEmpty else { return }
    struct AccountPlan {
      let account: AccountID
      let total: Int
      let evictedInsertKeys: Set<String>
      let persistedDeletes: [ReadingHistoryRecord]
    }
    var plans: [AccountPlan] = []
    plans.reserveCapacity(state.pendingInsertsByAccount.count)

    for (account, pendingInserts) in state.pendingInsertsByAccount where !pendingInserts.isEmpty {
      let key = account.storageKey
      let persistedCount =
        try historyCounts[account]
        ?? modelContext.fetchCount(
          FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
      let total = persistedCount + pendingInserts.count
      let excess = total - Self.maximumHistoryRows
      guard excess > 0 else {
        plans.append(
          AccountPlan(
            account: account, total: total, evictedInsertKeys: [], persistedDeletes: []))
        continue
      }
      let updatedRows = state.updatedRowsByAccount[account] ?? [:]
      let persistedOldest: [ReadingHistoryRecord]
      if updatedRows.isEmpty {
        var oldest = FetchDescriptor<ReadingHistoryRecord>(
          predicate: #Predicate<ReadingHistoryRecord> { $0.accountKey == key },
          sortBy: [SortDescriptor(\.observationOrder)])
        oldest.fetchLimit = excess
        persistedOldest = try modelContext.fetch(oldest)
      } else {
        let excluded = Array(updatedRows.keys)
        var oldest = FetchDescriptor<ReadingHistoryRecord>(
          predicate: #Predicate<ReadingHistoryRecord> {
            $0.accountKey == key && !excluded.contains($0.postKey)
          },
          sortBy: [SortDescriptor(\.observationOrder)])
        oldest.fetchLimit = excess
        persistedOldest = try modelContext.fetch(oldest)
      }
      var candidates: [(row: ReadingHistoryRecord, isInserted: Bool)] = []
      candidates.reserveCapacity(persistedOldest.count + updatedRows.count + pendingInserts.count)
      for row in persistedOldest { candidates.append((row, false)) }
      for row in updatedRows.values { candidates.append((row, false)) }
      for row in pendingInserts.values { candidates.append((row, true)) }
      candidates.sort {
        if $0.row.observationOrder != $1.row.observationOrder {
          return $0.row.observationOrder < $1.row.observationOrder
        }
        return $0.row.postKey < $1.row.postKey
      }
      let evictionCount = min(excess, candidates.count)
      var evictedInsertKeys = Set<String>()
      var persistedDeletes: [ReadingHistoryRecord] = []
      persistedDeletes.reserveCapacity(evictionCount)
      for candidate in candidates.prefix(evictionCount) {
        if candidate.isInserted {
          evictedInsertKeys.insert(candidate.row.postKey)
        } else {
          persistedDeletes.append(candidate.row)
        }
      }
      plans.append(
        AccountPlan(
          account: account, total: total - evictionCount,
          evictedInsertKeys: evictedInsertKeys, persistedDeletes: persistedDeletes))
    }

    for plan in plans {
      if let pendingInserts = state.pendingInsertsByAccount[plan.account] {
        for (postKey, row) in pendingInserts where !plan.evictedInsertKeys.contains(postKey) {
          modelContext.insert(row)
        }
      }
      for row in plan.persistedDeletes {
        modelContext.delete(row)
      }
      historyCounts[plan.account] = plan.total
    }
  }
  static let maximumHistoryRows = 10_000
  func readReadingHistory(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) async throws -> ReadingHistoryPage {
    try validateHistory(owner)
    guard (1...200).contains(limit), query.text.utf8.count <= 4096 else {
      throw ReadingHistoryError.invalid
    }
    let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if text.isEmpty {
      return try readReadingHistorySerially(
        owner: owner, query: query, trimmedText: text, cursor: cursor, limit: limit, now: now)
    }
    let reader = readingHistoryReader()
    for attempt in 0..<Self.maxOffloadedReadAttempts {
      let policy = try ensureHistoryPolicy(owner.id)
      if let cursor, cursor.revision != policy.revision || cursor.query != query {
        throw ReadingHistoryError.changed
      }
      let id = UUID()
      activeHistoryReads[id] = owner.id
      defer { activeHistoryReads.removeValue(forKey: id) }
      let afterFetch = historyReadHooks.afterSearchFetch
      historyOffloadedReadAttempts += 1
      let page = try await reader.readPage(
        owner: owner, policy: policy, query: query, trimmedText: text, cursor: cursor,
        limit: limit, now: now, attempt: attempt, afterFetch: afterFetch)
      try validateHistory(owner)
      if activeHistoryReads[id] == owner.id, historyPolicies[owner.id] == policy {
        return page
      }
    }
    historyReadFallbackCount += 1
    return try readReadingHistorySerially(
      owner: owner, query: query, trimmedText: text, cursor: cursor, limit: limit, now: now)
  }
  private func readReadingHistorySerially(
    owner: AccountRef, query: ReadingHistoryQuery, trimmedText: String,
    cursor: ReadingHistoryCursor?, limit: Int, now: Date
  ) throws -> ReadingHistoryPage {
    try historyTransaction(for: owner.id) {
      let policy = try historyPolicy(owner.id)
      if let cursor, cursor.revision != policy.revision || cursor.query != query {
        throw ReadingHistoryError.changed
      }
      return try ReadingHistoryReadEngine.readPage(
        accountKey: owner.id.storageKey, policy: policy, query: query,
        trimmedText: trimmedText, cursor: cursor, limit: limit, now: now, in: modelContext)
    }
  }
  func eraseReadingHistory(_ post: PostIdentity?, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    try historyTransaction(for: owner.id) {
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
  func cleanupReadingHistory(
    owner: AccountRef, now: Date, afterDelete: @Sendable () throws -> Void = {}
  ) throws {
    try validateHistory(owner)
    try historyTransaction(for: owner.id) {
      let policy = try historyPolicy(owner.id)
      let cutoff = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
      // An inserted policy still has to commit with the deletion. A persisted policy
      // lets automatic expiry run as an idempotent batch, without loading every body.
      if modelContext.hasChanges {
        try pruneHistory(owner.id, cutoff: cutoff)
        return
      }
      let key = owner.id.storageKey
      let expired = #Predicate<ReadingHistoryRecord> {
        $0.accountKey == key && $0.observedAt < cutoff
      }
      try Task.checkCancellation()
      guard try modelContext.fetchCount(FetchDescriptor(predicate: expired)) > 0 else { return }
      try Task.checkCancellation()
      historyCounts.removeValue(forKey: owner.id)
      try modelContext.delete(model: ReadingHistoryRecord.self, where: expired)
      invalidateHistoryReads(for: owner.id)
      try afterDelete()
    }
  }
  func changeReadingHistoryRetention(days: Int, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    guard [7, 30, 90].contains(days) else { throw ReadingHistoryError.invalid }
    try historyTransaction(for: owner.id) {
      try changeHistoryPolicy(owner.id, retentionDays: days, now: now)
      let cutoff = now.addingTimeInterval(-Double(days) * 86_400)
      try pruneHistory(owner.id, cutoff: cutoff)
    }
  }
  private enum StatusUpdateTarget {
    case deleted
    case unavailable
  }
  private func statusUpdateRows(
    for postKeys: [String], accountKey: String, target: StatusUpdateTarget
  ) throws -> [ReadingHistoryRecord] {
    guard !postKeys.isEmpty else { return [] }
    let deletedStatus = ReadingHistoryStatus.deleted.rawValue
    let unavailableStatus = ReadingHistoryStatus.unavailable.rawValue
    let empty = ""
    var rows: [ReadingHistoryRecord] = []
    for start in stride(from: 0, to: postKeys.count, by: Self.historyLookupChunkSize) {
      try Task.checkCancellation()
      let end = min(start + Self.historyLookupChunkSize, postKeys.count)
      let chunk = start == 0 && end == postKeys.count ? postKeys : Array(postKeys[start..<end])
      let predicate: Predicate<ReadingHistoryRecord>
      switch target {
      case .deleted:
        predicate = #Predicate<ReadingHistoryRecord> {
          $0.accountKey == accountKey && chunk.contains($0.postKey) && $0.status != deletedStatus
        }
      case .unavailable:
        predicate = #Predicate<ReadingHistoryRecord> {
          $0.accountKey == accountKey && chunk.contains($0.postKey) && $0.status != deletedStatus
            && ($0.status != unavailableStatus || $0.content != nil || $0.searchText != empty
              || $0.kinds != empty)
        }
      }
      let fetched = try modelContext.fetch(
        FetchDescriptor<ReadingHistoryRecord>(predicate: predicate))
      if rows.isEmpty {
        rows = fetched
      } else {
        rows.append(contentsOf: fetched)
      }
    }
    return rows
  }
  private func applyStatusErasure(_ rows: [ReadingHistoryRecord], status: String) {
    let deletedStatus = ReadingHistoryStatus.deleted.rawValue
    for row in rows where row.status != deletedStatus {
      if row.status == status, row.content == nil, row.searchText.isEmpty, row.kinds.isEmpty {
        continue
      }
      row.content = nil
      row.searchText = ""
      row.kinds = ""
      row.status = status
    }
  }
  func updateReadingHistoryStatuses(
    _ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef
  ) throws {
    try validateHistory(owner)
    try historyTransaction(for: owner.id) {
      guard !states.isEmpty else { return }
      var deletedKeys: [String] = []
      var unavailableKeys: [String] = []
      for (post, state) in states {
        switch state {
        case .deleted: deletedKeys.append(historyKey(post))
        case .unavailable: unavailableKeys.append(historyKey(post))
        case .saved, .missing: break
        }
      }
      guard !deletedKeys.isEmpty || !unavailableKeys.isEmpty else { return }
      let accountKey = owner.id.storageKey
      // Fetch both partitions before mutating so SQLite resolves `(accountKey, postKey)` cleanly
      // without pending-change predicate re-evaluation, and apply `.unavailable` before `.deleted`
      // so deletion always takes precedence.
      let unavailableRows = try statusUpdateRows(
        for: unavailableKeys, accountKey: accountKey, target: .unavailable)
      let deletedRows = try statusUpdateRows(
        for: deletedKeys, accountKey: accountKey, target: .deleted)
      applyStatusErasure(unavailableRows, status: ReadingHistoryStatus.unavailable.rawValue)
      applyStatusErasure(deletedRows, status: ReadingHistoryStatus.deleted.rawValue)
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
    activeHistoryReads = activeHistoryReads.filter { effectiveAccounts.contains($0.value) }
  }
}

public import Foundation
internal import GRDB
public import RoostDomain
public import RoostIdentity

/// User-managed reading history stored in `roost-reading.sqlite` alongside seen exposures.
/// Supports configurable 7/30/90-day retention (default 90 days, capped at 10,000 rows per account),
/// monotonic observation order for MRU sorting, fixed-locale normalized substring search via
/// parameterized `instr()`, and WAL truncation after deletion so erased plaintext does not remain.
public struct ReadingHistoryStore: ReadingHistoryStoring {
  let access: ReadingPersistenceAccess
  public init(persistence: PersistenceActor) { access = ReadingPersistenceAccess(persistence) }
  init(access: ReadingPersistenceAccess) { self.access = access }

  public func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date = Date()) async throws
    -> [ReadingHistoryEntry]
  {
    let persistence = try await access.worker()
    return try await persistence.readHistoryEntries(posts, owner: owner, now: now)
  }
  public func synchronize(_ owner: AccountRef) async {
    guard let persistence = try? await access.worker() else { return }
    await persistence.synchronizeReadingHistory(owner)
  }
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    let persistence = try await access.worker()
    return try await persistence.retainReadingHistory(accounts)
  }
  public func ticket(owner: AccountRef, startedAt: Date = Date()) async throws
    -> ReadingHistoryTicket?
  {
    let persistence = try await access.worker()
    return try await persistence.readingHistoryTicket(owner: owner, startedAt: startedAt)
  }
  public func record(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    ticket: ReadingHistoryTicket
  ) async throws {
    let persistence = try await access.worker()
    return try await persistence.recordReadingHistory(
      event, receipt: receipt, content: content, ticket: ticket)
  }
  public func read(
    owner: AccountRef, query: ReadingHistoryQuery = .init(),
    cursor: ReadingHistoryCursor? = nil, limit: Int = 50, now: Date = Date()
  ) async throws -> ReadingHistoryPage {
    let persistence = try await access.worker()
    return try await persistence.readReadingHistory(
      owner: owner, query: query, cursor: cursor, limit: limit, now: now)
  }
  public func delete(_ post: PostIdentity?, owner: AccountRef, now: Date = Date()) async throws {
    let persistence = try await access.worker()
    return try await persistence.eraseReadingHistory(post, owner: owner, now: now)
  }
  public func setRetention(days: Int, owner: AccountRef, now: Date = Date()) async throws {
    let persistence = try await access.worker()
    return try await persistence.changeReadingHistoryRetention(days: days, owner: owner, now: now)
  }
  public func cleanup(owner: AccountRef, now: Date = Date()) async throws {
    let persistence = try await access.worker()
    return try await persistence.cleanupReadingHistory(owner: owner, now: now)
  }
  public func updateStatuses(_ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef)
    async throws
  {
    let persistence = try await access.worker()
    return try await persistence.updateReadingHistoryStatuses(states, owner: owner)
  }
}

extension ReadingPersistenceActor {
  func historyKey(_ post: PostIdentity) -> String {
    post.provider.rawValue + ":" + post.postID
  }

  func synchronizeReadingHistory(_ owner: AccountRef) {
    historyGenerations[owner.id] = max(owner.sessionGeneration, historyGenerations[owner.id] ?? 0)
  }

  func validateHistory(_ owner: AccountRef, in conn: Database? = nil) throws {
    try Task.checkCancellation()
    if let retired = retiredGenerations[owner.id], owner.sessionGeneration <= retired {
      throw ReadingHistoryError.superseded
    }
    guard owner.sessionGeneration >= (historyGenerations[owner.id] ?? 0),
      !removedHistoryAccounts.contains(owner.id), historyAccounts?.contains(owner.id) != false
    else { throw ReadingHistoryError.superseded }
    if let conn,
      try RoostReadingDatabase.isFenced(
        conn, accountKey: owner.id.storageKey, generation: owner.sessionGeneration)
    {
      throw ReadingHistoryError.superseded
    }
    synchronizeReadingHistory(owner)
  }

  private func loadPolicy(
    _ account: AccountID, in conn: Database, local: inout [AccountID: HistoryPolicy],
    createIfMissing: Bool
  ) throws -> (policy: HistoryPolicy, inserted: Bool) {
    if let cached = local[account] { return (cached, false) }
    if let cached = historyPolicies[account] {
      local[account] = cached
      return (cached, false)
    }
    let key = account.storageKey
    if let row = try Row.fetchOne(
      conn,
      sql:
        "SELECT retention_days, revision, changed_at FROM reading_history_policy WHERE account_key = ?",
      arguments: [key])
    {
      let revStr: String = row["revision"]
      let changedTs: Double = row["changed_at"]
      let value = HistoryPolicy(
        retentionDays: row["retention_days"],
        revision: UUID(uuidString: revStr) ?? UUID(),
        changedAt: Date(timeIntervalSince1970: changedTs))
      local[account] = value
      return (value, false)
    }
    let created = HistoryPolicy(retentionDays: 90, revision: UUID(), changedAt: Date.distantPast)
    if createIfMissing {
      try conn.execute(
        sql: """
          INSERT INTO reading_history_policy (account_key, retention_days, revision, changed_at)
          VALUES (?, ?, ?, ?)
          """,
        arguments: [
          key, created.retentionDays, created.revision.uuidString,
          created.changedAt.timeIntervalSince1970,
        ])
      local[account] = created
      return (created, true)
    }
    return (created, false)
  }

  private func savePolicy(
    _ account: AccountID, retentionDays: Int? = nil, now: Date, in conn: Database
  ) throws -> HistoryPolicy {
    var local: [AccountID: HistoryPolicy] = [:]
    let current = try loadPolicy(account, in: conn, local: &local, createIfMissing: false).policy
    let updated = HistoryPolicy(
      retentionDays: retentionDays ?? current.retentionDays,
      revision: UUID(),
      changedAt: now)
    try conn.execute(
      sql: """
        INSERT INTO reading_history_policy (account_key, retention_days, revision, changed_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(account_key) DO UPDATE SET
          retention_days = excluded.retention_days,
          revision = excluded.revision,
          changed_at = excluded.changed_at
        """,
      arguments: [
        account.storageKey, updated.retentionDays, updated.revision.uuidString,
        updated.changedAt.timeIntervalSince1970,
      ])
    return updated
  }

  private struct RawHistoryRow: Sendable {
    let postKey: String
    let identity: Data
    let content: Data?
    let status: String
    let observedAt: Double
    let observationOrder: Int64
  }

  private func decodeEntry(_ row: RawHistoryRow, decoder: JSONDecoder)
    -> (entry: ReadingHistoryEntry?, unreadable: Int)
  {
    guard let id = try? decoder.decode(PostIdentity.self, from: row.identity),
      row.postKey == historyKey(id), let status = ReadingHistoryStatus(rawValue: row.status)
    else { return (nil, 1) }
    let content = row.content.flatMap {
      try? decoder.decode(ReadingHistoryContent.self, from: $0)
    }
    let unreadable = row.content != nil && content == nil ? 1 : 0
    let entry = ReadingHistoryEntry(
      id: id, lastObservedAt: Date(timeIntervalSince1970: row.observedAt),
      observationOrder: row.observationOrder,
      content: content, status: content == nil && status == .saved ? .missing : status)
    return (entry, unreadable)
  }

  func readingHistoryTicket(owner: AccountRef, startedAt: Date) throws -> ReadingHistoryTicket? {
    try validateHistory(owner)
    var local: [AccountID: HistoryPolicy] = [:]
    var inserted = false
    let policy: HistoryPolicy = try db.write { conn in
      try validateHistory(owner, in: conn)
      let loaded = try loadPolicy(owner.id, in: conn, local: &local, createIfMissing: true)
      inserted = loaded.inserted
      return loaded.policy
    }
    historyPolicies[owner.id] = policy
    if inserted { commitCount += 1 }
    guard startedAt > policy.changedAt else { return nil }
    return ReadingHistoryTicket(owner: owner, revision: policy.revision, startedAt: startedAt)
  }

  func recordReadingHistory(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    ticket: ReadingHistoryTicket
  ) throws {
    try validateHistory(event.owner)
    var policies: [AccountID: HistoryPolicy] = [:]
    let encoder = JSONEncoder()
    var mutated = false
    var finalCount: Int?
    do {
      try db.write { conn in
        try validateHistory(event.owner, in: conn)
        mutated = try applyReadingHistory(
          event, receipt: receipt, content: content, owner: ticket.owner,
          startedAt: ticket.startedAt, revision: ticket.revision, in: conn,
          policies: &policies, encoder: encoder)
        if mutated {
          finalCount = try enforceHistoryCapacity(for: event.owner.id, in: conn)
        }
      }
    } catch {
      resetHistoryCaches()
      throw error
    }
    for (acct, pol) in policies { historyPolicies[acct] = pol }
    if let finalCount { historyCounts[event.owner.id] = finalCount }
    if mutated { commitCount += 1 }
  }

  func applyReadingHistory(
    _ event: SeenObservation, receipt: SeenReceipt, content: ReadingHistoryContent?,
    owner: AccountRef, startedAt: Date, revision: UUID?, in conn: Database,
    policies: inout [AccountID: HistoryPolicy], encoder: JSONEncoder
  ) throws -> Bool {
    guard owner == event.owner, event.occurrence.entry.query.account == event.owner.id,
      receipt.observationID == event.id, receipt.observationOrder > 0,
      event.observedAt.timeIntervalSinceReferenceDate.isFinite
    else { throw ReadingHistoryError.invalid }
    let account = event.owner.id
    let loaded = try loadPolicy(account, in: conn, local: &policies, createIfMissing: true)
    let policy = loaded.policy
    guard revision.map({ $0 == policy.revision }) ?? true, startedAt > policy.changedAt,
      startedAt.timeIntervalSinceReferenceDate.isFinite
    else { return loaded.inserted }

    let accountKey = account.storageKey
    let post = event.occurrence.post
    let pKey = historyKey(post)
    let existing = try Row.fetchOne(
      conn,
      sql: """
        SELECT status, observation_order, observed_at, content, search_text, search_normalized, kinds
        FROM reading_history WHERE account_key = ? AND post_key = ?
        """,
      arguments: [accountKey, pKey])
    if let existing {
      let existingStatus: String = existing["status"]
      let existingOrder: Int64 = existing["observation_order"]
      guard existingStatus != ReadingHistoryStatus.deleted.rawValue,
        existingOrder < receipt.observationOrder
      else { return loaded.inserted }
    }

    let encodedContent: Data?
    if let content {
      let data = try encoder.encode(content)
      guard data.count <= 128 * 1024 else { throw ReadingHistoryError.invalid }
      encodedContent = data
    } else {
      encodedContent = nil
    }

    let observedTs = event.observedAt.timeIntervalSince1970
    if let existing {
      let prevObservedTs: Double = existing["observed_at"]
      if let content, let encodedContent {
        let searchText = [content.text, content.authorName, content.authorHandle]
          .compactMap(\.self).joined(separator: "\n")
        let normalized = RoostReadingDatabase.normalizeSearchText(searchText)
        let kinds = content.kinds.sorted { $0.rawValue < $1.rawValue }
          .map { "|" + $0.rawValue + "|" }.joined()
        try conn.execute(
          sql: """
            UPDATE reading_history
            SET observed_at = ?, observation_order = ?, content = ?, search_text = ?,
                search_normalized = ?, search_norm_version = ?, kinds = ?, status = ?
            WHERE account_key = ? AND post_key = ?
            """,
          arguments: [
            max(prevObservedTs, observedTs), receipt.observationOrder, encodedContent, searchText,
            normalized, RoostReadingDatabase.searchNormVersion, kinds,
            ReadingHistoryStatus.saved.rawValue, accountKey, pKey,
          ])
      } else {
        try conn.execute(
          sql: """
            UPDATE reading_history
            SET observed_at = ?, observation_order = ?
            WHERE account_key = ? AND post_key = ?
            """,
          arguments: [max(prevObservedTs, observedTs), receipt.observationOrder, accountKey, pKey])
      }
    } else {
      let identity = try encoder.encode(post)
      let searchText: String
      let normalized: String
      let kinds: String
      let status: String
      if let content, encodedContent != nil {
        searchText = [content.text, content.authorName, content.authorHandle]
          .compactMap(\.self).joined(separator: "\n")
        normalized = RoostReadingDatabase.normalizeSearchText(searchText)
        kinds = content.kinds.sorted { $0.rawValue < $1.rawValue }
          .map { "|" + $0.rawValue + "|" }.joined()
        status = ReadingHistoryStatus.saved.rawValue
      } else {
        searchText = ""
        normalized = ""
        kinds = "|unknown|"
        status = ReadingHistoryStatus.missing.rawValue
      }
      try conn.execute(
        sql: """
          INSERT INTO reading_history
            (account_key, post_key, identity, content, search_text, search_normalized,
             search_norm_version, kinds, status, observed_at, observation_order)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          accountKey, pKey, identity, encodedContent, searchText, normalized,
          RoostReadingDatabase.searchNormVersion, kinds, status, observedTs,
          receipt.observationOrder,
        ])
    }
    return true
  }

  func enforceHistoryCapacity(for account: AccountID, in conn: Database) throws -> Int {
    let key = account.storageKey
    let total =
      try Int.fetchOne(
        conn, sql: "SELECT COUNT(*) FROM reading_history WHERE account_key = ?", arguments: [key])
      ?? 0
    let excess = total - Self.maximumHistoryRows
    guard excess > 0 else { return total }
    try conn.execute(
      sql: """
        DELETE FROM reading_history
        WHERE account_key = ? AND post_key IN (
          SELECT post_key FROM reading_history
          WHERE account_key = ?
          ORDER BY observation_order ASC, post_key ASC
          LIMIT ?
        )
        """,
      arguments: [key, key, excess])
    return Self.maximumHistoryRows
  }

  func readHistoryEntries(_ posts: [PostIdentity], owner: AccountRef, now: Date) throws
    -> [ReadingHistoryEntry]
  {
    try validateHistory(owner)
    guard !posts.isEmpty else { return [] }
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    let requested = posts.map(historyKey)
    var unique: [String] = []
    var seen: Set<String> = []
    for k in requested where seen.insert(k).inserted { unique.append(k) }

    var local: [AccountID: HistoryPolicy] = [:]
    let rawRows: [RawHistoryRow] = try db.read { conn in
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw ReadingHistoryError.superseded
      }
      let policy = try loadPolicy(owner.id, in: conn, local: &local, createIfMissing: false).policy
      let cutoffTs = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
        .timeIntervalSince1970
      var fetched: [RawHistoryRow] = []
      fetched.reserveCapacity(unique.count)
      for start in stride(from: 0, to: unique.count, by: Self.historyLookupChunkSize) {
        try Task.checkCancellation()
        let chunk = Array(unique[start..<min(start + Self.historyLookupChunkSize, unique.count)])
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        var args: [any DatabaseValueConvertible] = [accountKey, cutoffTs]
        args.append(contentsOf: chunk)
        let rows = try Row.fetchAll(
          conn,
          sql: """
            SELECT post_key, identity, content, status, observed_at, observation_order
            FROM reading_history
            WHERE account_key = ? AND observed_at >= ? AND post_key IN (\(placeholders))
            """,
          arguments: StatementArguments(args))
        for r in rows {
          fetched.append(
            RawHistoryRow(
              postKey: r["post_key"], identity: r["identity"], content: r["content"],
              status: r["status"], observedAt: r["observed_at"],
              observationOrder: r["observation_order"]))
        }
      }
      return fetched
    }

    let decoder = JSONDecoder()
    var decoded: [String: ReadingHistoryEntry] = [:]
    decoded.reserveCapacity(rawRows.count)
    for row in rawRows {
      if let entry = decodeEntry(row, decoder: decoder).entry {
        decoded[row.postKey] = entry
      }
    }
    return requested.compactMap { decoded[$0] }
  }

  func readReadingHistory(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) throws -> ReadingHistoryPage {
    try validateHistory(owner)
    guard (1...200).contains(limit), query.text.utf8.count <= 4096 else {
      throw ReadingHistoryError.invalid
    }
    let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalized = RoostReadingDatabase.normalizeSearchText(trimmed)
    let kindFilter = query.kind.map { "|" + $0.rawValue + "|" } ?? ""
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    let order = cursor?.order ?? Int64.max
    let ceiling = cursor?.ceiling ?? Int64.max

    var local: [AccountID: HistoryPolicy] = [:]
    let (policy, fetched): (HistoryPolicy, [RawHistoryRow]) = try db.read { conn in
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw ReadingHistoryError.superseded
      }
      let pol = try loadPolicy(owner.id, in: conn, local: &local, createIfMissing: false).policy
      if let cursor, cursor.revision != pol.revision || cursor.query != query {
        throw ReadingHistoryError.changed
      }
      let cutoff = now.addingTimeInterval(-Double(pol.retentionDays) * 86_400)
      let sinceTs = max(cutoff, query.since ?? cutoff).timeIntervalSince1970
      let rows = try Row.fetchAll(
        conn,
        sql: """
          SELECT post_key, identity, content, status, observed_at, observation_order
          FROM reading_history
          WHERE account_key = ?
            AND observed_at >= ?
            AND observation_order < ?
            AND observation_order <= ?
            AND (? = '' OR instr(search_normalized, ?) > 0)
            AND (? = '' OR instr(kinds, ?) > 0)
          ORDER BY observation_order DESC
          LIMIT ?
          """,
        arguments: [
          accountKey, sinceTs, order, ceiling,
          normalized, normalized,
          kindFilter, kindFilter,
          limit + 1,
        ]
      ).map { r in
        RawHistoryRow(
          postKey: r["post_key"], identity: r["identity"], content: r["content"],
          status: r["status"], observedAt: r["observed_at"],
          observationOrder: r["observation_order"])
      }
      return (pol, rows)
    }

    try Task.checkCancellation()
    let slice = Array(fetched.prefix(limit))
    let decoder = JSONDecoder()
    var unreadable = 0
    let entries = slice.compactMap { row -> ReadingHistoryEntry? in
      let decoded = decodeEntry(row, decoder: decoder)
      unreadable += decoded.unreadable
      return decoded.entry
    }
    let next: ReadingHistoryCursor? =
      fetched.count > limit
      ? slice.last.map {
        ReadingHistoryCursor(
          revision: policy.revision, query: query, order: $0.observationOrder,
          ceiling: cursor?.ceiling ?? fetched.first?.observationOrder ?? 0)
      } : nil
    return ReadingHistoryPage(
      entries: entries, next: next, retentionDays: policy.retentionDays,
      unreadableCount: unreadable)
  }

  func eraseReadingHistory(_ post: PostIdentity?, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    let postKeyValue = post.map(historyKey)
    var updatedPolicy: HistoryPolicy?
    var deletedCount = 0
    try db.write { conn in
      try validateHistory(owner, in: conn)
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw ReadingHistoryError.superseded
      }
      if let postKeyValue {
        try conn.execute(
          sql: "DELETE FROM reading_history WHERE account_key = ? AND post_key = ?",
          arguments: [accountKey, postKeyValue])
        deletedCount = conn.changesCount
      } else {
        try conn.execute(
          sql: "DELETE FROM reading_history WHERE account_key = ?",
          arguments: [accountKey])
        deletedCount = conn.changesCount
      }
      updatedPolicy = try savePolicy(owner.id, now: now, in: conn)
    }
    if let updatedPolicy { historyPolicies[owner.id] = updatedPolicy }
    if postKeyValue == nil {
      historyCounts[owner.id] = 0
    } else if let prev = historyCounts[owner.id] {
      historyCounts[owner.id] = max(0, prev - deletedCount)
    }
    commitCount += 1
    if deletedCount > 0 {
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  func cleanupReadingHistory(
    owner: AccountRef, now: Date, afterDelete: @Sendable () throws -> Void = {}
  ) throws {
    try validateHistory(owner)
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    var deletedCount = 0
    var local: [AccountID: HistoryPolicy] = [:]
    do {
      try db.write { conn in
        try validateHistory(owner, in: conn)
        if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
          throw ReadingHistoryError.superseded
        }
        let policy = try loadPolicy(owner.id, in: conn, local: &local, createIfMissing: false)
          .policy
        let cutoffTs = now.addingTimeInterval(-Double(policy.retentionDays) * 86_400)
          .timeIntervalSince1970
        try Task.checkCancellation()
        try conn.execute(
          sql: "DELETE FROM reading_history WHERE account_key = ? AND observed_at < ?",
          arguments: [accountKey, cutoffTs])
        deletedCount = conn.changesCount
        if deletedCount > 0 { try afterDelete() }
      }
    } catch {
      resetHistoryCaches()
      throw error
    }
    if deletedCount > 0 {
      historyCounts.removeValue(forKey: owner.id)
      commitCount += 1
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  func changeReadingHistoryRetention(days: Int, owner: AccountRef, now: Date) throws {
    try validateHistory(owner)
    guard [7, 30, 90].contains(days) else { throw ReadingHistoryError.invalid }
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    let cutoffTs = now.addingTimeInterval(-Double(days) * 86_400).timeIntervalSince1970
    var updatedPolicy: HistoryPolicy?
    var deletedCount = 0
    try db.write { conn in
      try validateHistory(owner, in: conn)
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw ReadingHistoryError.superseded
      }
      updatedPolicy = try savePolicy(owner.id, retentionDays: days, now: now, in: conn)
      try conn.execute(
        sql: "DELETE FROM reading_history WHERE account_key = ? AND observed_at < ?",
        arguments: [accountKey, cutoffTs])
      deletedCount = conn.changesCount
    }
    if let updatedPolicy { historyPolicies[owner.id] = updatedPolicy }
    if deletedCount > 0, let prev = historyCounts[owner.id] {
      historyCounts[owner.id] = max(0, prev - deletedCount)
    }
    commitCount += 1
    if deletedCount > 0 {
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  func updateReadingHistoryStatuses(
    _ states: [PostIdentity: ReadingHistoryStatus], owner: AccountRef
  ) throws {
    try validateHistory(owner)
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
    let generation = owner.sessionGeneration
    let deletedStatus = ReadingHistoryStatus.deleted.rawValue
    let unavailableStatus = ReadingHistoryStatus.unavailable.rawValue
    var changed = 0
    try db.write { conn in
      try validateHistory(owner, in: conn)
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw ReadingHistoryError.superseded
      }
      for key in unavailableKeys {
        try conn.execute(
          sql: """
            UPDATE reading_history
            SET content = NULL, search_text = '', search_normalized = '', kinds = '', status = ?
            WHERE account_key = ? AND post_key = ?
              AND status != ?
              AND (status != ? OR content IS NOT NULL OR search_text != '' OR kinds != '')
            """,
          arguments: [unavailableStatus, accountKey, key, deletedStatus, unavailableStatus])
        changed += conn.changesCount
      }
      for key in deletedKeys {
        try conn.execute(
          sql: """
            UPDATE reading_history
            SET content = NULL, search_text = '', search_normalized = '', kinds = '', status = ?
            WHERE account_key = ? AND post_key = ? AND status != ?
            """,
          arguments: [deletedStatus, accountKey, key, deletedStatus])
        changed += conn.changesCount
      }
    }
    if changed > 0 {
      commitCount += 1
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  func retainReadingHistory(_ accounts: Set<AccountID>) async throws {
    let active = await registeredActiveAccounts()
    let effective = accounts.union(active.accounts)
    let keptKeys = Set(effective.map(\.storageKey))
    var deletedAny = false
    try db.write { conn in
      for table in ["reading_history", "reading_history_policy"] {
        let keys = try String.fetchAll(conn, sql: "SELECT DISTINCT account_key FROM \(table)")
        for key in keys where !keptKeys.contains(key) {
          try conn.execute(sql: "DELETE FROM \(table) WHERE account_key = ?", arguments: [key])
          deletedAny = true
        }
      }
    }
    for (account, generation) in active.generations {
      historyGenerations[account] = max(historyGenerations[account] ?? 0, generation)
    }
    historyAccounts = effective
    removedHistoryAccounts.subtract(effective)
    historyPolicies = historyPolicies.filter { effective.contains($0.key) }
    historyCounts = historyCounts.filter { effective.contains($0.key) }
    if deletedAny {
      db.incrementalVacuum()
      try db.checkpointTruncate()
      commitCount += 1
    }
  }
}

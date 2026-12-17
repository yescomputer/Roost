import Foundation
internal import GRDB
import RoostDomain
import RoostIdentity

extension ReadingPersistenceActor {
  func synchronizeSeen(_ owner: AccountRef) {
    guard owner.sessionGeneration > (seenGenerations[owner.id] ?? 0) else { return }
    seenGenerations[owner.id] = owner.sessionGeneration
  }

  private func validateSeen(_ owner: AccountRef) throws {
    try Task.checkCancellation()
    guard owner.sessionGeneration >= (seenGenerations[owner.id] ?? 0) else {
      throw SeenError.superseded
    }
    if let retired = retiredGenerations[owner.id], owner.sessionGeneration <= retired {
      throw SeenError.superseded
    }
    synchronizeSeen(owner)
  }

  private func occurrenceKey(_ identity: OccurrenceIdentity) throws -> String {
    try Data.sortedJSON(identity).sha256Hex
  }

  private func postKey(_ identity: PostIdentity) -> String {
    identity.provider.rawValue + ":" + identity.postID
  }

  private struct SeenSequenceRow {
    var value: Int64
    var lastCleanup: Date?
    var existed: Bool
  }

  private func fetchOrInitSequence(_ account: AccountID, in conn: Database) throws
    -> SeenSequenceRow
  {
    let key = account.storageKey
    if let row = try Row.fetchOne(
      conn, sql: "SELECT value, last_cleanup FROM seen_sequence WHERE account_key = ?",
      arguments: [key])
    {
      let lc: Double? = row["last_cleanup"]
      return SeenSequenceRow(
        value: row["value"],
        lastCleanup: lc.map { Date(timeIntervalSince1970: $0) },
        existed: true)
    }
    let maxOcc: Int64 =
      try Int64.fetchOne(
        conn,
        sql:
          "SELECT COALESCE(MAX(observation_order), 0) FROM seen_occurrence WHERE account_key = ?",
        arguments: [key]) ?? 0
    let maxEvt: Int64 =
      try Int64.fetchOne(
        conn,
        sql: "SELECT COALESCE(MAX(observation_order), 0) FROM seen_event WHERE account_key = ?",
        arguments: [key]) ?? 0
    return SeenSequenceRow(value: max(maxOcc, maxEvt), lastCleanup: nil, existed: false)
  }

  private func loadCapacity(
    _ account: AccountID, in conn: Database, local: inout [AccountID: SeenCapacity],
    countQueriesDelta: inout Int
  ) throws -> SeenCapacity {
    if let cached = local[account] { return cached }
    if let cached = seenCapacity[account] {
      local[account] = cached
      return cached
    }
    let key = account.storageKey
    let occ =
      try Int.fetchOne(
        conn, sql: "SELECT COUNT(*) FROM seen_occurrence WHERE account_key = ?", arguments: [key])
      ?? 0
    let evt =
      try Int.fetchOne(
        conn, sql: "SELECT COUNT(*) FROM seen_event WHERE account_key = ?", arguments: [key]) ?? 0
    let value = SeenCapacity(occurrences: occ, events: evt)
    local[account] = value
    countQueriesDelta += 2
    return value
  }

  private struct BatchWriteState {
    var validatedSeen: [AccountID: UInt64] = [:]
    var validatedHistory: [AccountID: UInt64] = [:]
    var sequences: [AccountID: SeenSequenceRow] = [:]
    var capacities: [AccountID: SeenCapacity] = [:]
    var countQueriesDelta = 0
    var didMutate = false
    var touchedHistoryAccounts: Set<AccountID> = []
    var updatedPolicies: [AccountID: HistoryPolicy] = [:]
    var historyCountDeltas: [AccountID: Int] = [:]
    let encoder = JSONEncoder()
  }

  func recordSeen(_ event: SeenObservation, policy: SeenPolicy) throws -> SeenReceipt {
    let receipts = try recordSeenBatch(
      [SeenHistoryObservation(event: event, content: nil, startedAt: nil)], policy: policy)
    return receipts[0]
  }

  func recordSeenBatch(_ batch: [SeenHistoryObservation], policy: SeenPolicy) throws
    -> [SeenReceipt]
  {
    guard batch.count <= 256 else { throw SeenError.capacity }
    guard !batch.isEmpty else { return [] }
    try Task.checkCancellation()

    var state = BatchWriteState()
    var receipts: [SeenReceipt] = []
    receipts.reserveCapacity(batch.count)

    do {
      try db.write { conn in
        for item in batch {
          let receipt = try applySeen(item.event, policy: policy, in: conn, state: &state)
          if let startedAt = item.startedAt {
            let owner = item.event.owner
            if state.validatedHistory[owner.id] != owner.sessionGeneration {
              try validateHistory(owner, in: conn)
              state.validatedHistory[owner.id] = owner.sessionGeneration
            }
            let mutated = try applyReadingHistory(
              item.event, receipt: receipt, content: item.content,
              owner: item.ticket?.owner ?? owner, startedAt: startedAt,
              revision: item.ticket?.revision, in: conn,
              policies: &state.updatedPolicies, encoder: state.encoder)
            if mutated {
              state.didMutate = true
              state.touchedHistoryAccounts.insert(owner.id)
            }
          }
          receipts.append(receipt)
        }
        for account in state.touchedHistoryAccounts {
          let finalCount = try enforceHistoryCapacity(for: account, in: conn)
          state.historyCountDeltas[account] = finalCount
        }
        try Task.checkCancellation()
      }
    } catch {
      seenCapacity.removeAll()
      resetHistoryCaches()
      throw error
    }

    seenCountQueries += state.countQueriesDelta
    for (account, cap) in state.capacities { seenCapacity[account] = cap }
    for (account, pol) in state.updatedPolicies { historyPolicies[account] = pol }
    for (account, cnt) in state.historyCountDeltas { historyCounts[account] = cnt }
    if state.didMutate { commitCount += 1 }
    return receipts
  }

  private func applySeen(
    _ event: SeenObservation, policy: SeenPolicy, in conn: Database, state: inout BatchWriteState
  ) throws -> SeenReceipt {
    let account = event.owner.id
    let accountKey = account.storageKey
    if state.validatedSeen[account] != event.owner.sessionGeneration {
      try validateSeen(event.owner)
      if try RoostReadingDatabase.isFenced(
        conn, accountKey: accountKey, generation: event.owner.sessionGeneration)
      {
        throw SeenError.superseded
      }
      state.validatedSeen[account] = event.owner.sessionGeneration
    }
    guard event.occurrence.entry.query.account == account,
      !account.userID.isEmpty, !event.occurrence.entry.entryID.isEmpty,
      !event.occurrence.post.postID.isEmpty, event.observedAt.timeIntervalSince1970.isFinite
    else { throw SeenError.wrongOwner }

    let key = try occurrenceKey(event.occurrence)
    let eventIDStr = event.id.uuidString

    if let existingEvent = try Row.fetchOne(
      conn,
      sql:
        "SELECT account_key, occurrence_key, observation_order FROM seen_event WHERE event_id = ?",
      arguments: [eventIDStr])
    {
      let evAcct: String = existingEvent["account_key"]
      let evKey: String = existingEvent["occurrence_key"]
      let evOrder: Int64 = existingEvent["observation_order"]
      guard evAcct == accountKey, evKey == key, evOrder > 0 else {
        throw SeenError.wrongOwner
      }
      return SeenReceipt(observationID: event.id, observationOrder: evOrder, duplicate: true)
    }

    let counts = try loadCapacity(
      account, in: conn, local: &state.capacities, countQueriesDelta: &state.countQueriesDelta)
    guard counts.events < policy.maximumEvents else { throw SeenError.capacity }

    let existingOcc = try Row.fetchOne(
      conn,
      sql:
        "SELECT account_key, last_observed_at, observation_order, exposures FROM seen_occurrence WHERE key = ?",
      arguments: [key])
    if existingOcc == nil {
      guard counts.occurrences < policy.maximumOccurrences else { throw SeenError.capacity }
    }

    var seq = try state.sequences[account] ?? fetchOrInitSequence(account, in: conn)
    guard seq.value >= 0, seq.value < Int64.max else { throw SeenError.sequenceExhausted }
    seq.value += 1
    let newOrder = seq.value
    try conn.execute(
      sql: """
        INSERT INTO seen_sequence (account_key, value, last_cleanup)
        VALUES (?, ?, ?)
        ON CONFLICT(account_key) DO UPDATE SET value = excluded.value
        """,
      arguments: [accountKey, newOrder, seq.lastCleanup?.timeIntervalSince1970])
    seq.existed = true
    state.sequences[account] = seq

    let observedTs = event.observedAt.timeIntervalSince1970
    if let existingOcc {
      let occAcct: String = existingOcc["account_key"]
      let occOrder: Int64 = existingOcc["observation_order"]
      let occExposures: Int64 = existingOcc["exposures"]
      let occLastTs: Double = existingOcc["last_observed_at"]
      guard occAcct == accountKey, occOrder > 0 else { throw SeenError.corruptRecord }
      guard occExposures < Int64.max else { throw SeenError.sequenceExhausted }
      try conn.execute(
        sql: """
          UPDATE seen_occurrence
          SET last_observed_at = ?, observation_order = ?, exposures = ?
          WHERE key = ?
          """,
        arguments: [max(occLastTs, observedTs), newOrder, occExposures + 1, key])
    } else {
      let encoded = try state.encoder.encode(event.occurrence)
      try conn.execute(
        sql: """
          INSERT INTO seen_occurrence
            (key, account_key, post_key, occurrence_data, last_observed_at, observation_order, exposures)
          VALUES (?, ?, ?, ?, ?, ?, 1)
          """,
        arguments: [key, accountKey, postKey(event.occurrence.post), encoded, observedTs, newOrder])
    }

    try conn.execute(
      sql: """
        INSERT INTO seen_event (event_id, account_key, occurrence_key, observed_at, observation_order)
        VALUES (?, ?, ?, ?, ?)
        """,
      arguments: [eventIDStr, accountKey, key, observedTs, newOrder])

    state.capacities[account] = SeenCapacity(
      occurrences: counts.occurrences + (existingOcc == nil ? 1 : 0),
      events: counts.events + 1)
    state.didMutate = true
    return SeenReceipt(observationID: event.id, observationOrder: newOrder, duplicate: false)
  }

  func seenSnapshot(owner: AccountRef) throws -> SeenSnapshot {
    try validateSeen(owner)
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    struct RawOcc {
      let key: String
      let accountKey: String
      let postKey: String
      let data: Data
      let lastObservedAt: Double
      let order: Int64
      let exposures: Int64
    }
    let rows: [RawOcc] = try db.read { conn in
      if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        throw SeenError.superseded
      }
      return try Row.fetchAll(
        conn,
        sql: """
          SELECT key, account_key, post_key, occurrence_data, last_observed_at,
                 observation_order, exposures
          FROM seen_occurrence
          WHERE account_key = ?
          ORDER BY observation_order DESC, post_key ASC, key ASC
          """,
        arguments: [accountKey]
      ).map { row in
        RawOcc(
          key: row["key"], accountKey: row["account_key"], postKey: row["post_key"],
          data: row["occurrence_data"], lastObservedAt: row["last_observed_at"],
          order: row["observation_order"], exposures: row["exposures"])
      }
    }
    let decoder = JSONDecoder()
    var values: [SeenOccurrence] = []
    var corrupt = 0
    for row in rows {
      do {
        let occurrence = try decoder.decode(OccurrenceIdentity.self, from: row.data)
        guard occurrence.entry.query.account == owner.id, row.accountKey == accountKey,
          row.key == (try occurrenceKey(occurrence)), row.postKey == postKey(occurrence.post),
          row.order > 0, row.exposures > 0
        else { throw SeenError.corruptRecord }
        values.append(
          SeenOccurrence(
            identity: occurrence, lastObservedAt: Date(timeIntervalSince1970: row.lastObservedAt),
            observationOrder: row.order, exposures: row.exposures))
      } catch {
        corrupt += 1
      }
    }
    return SeenSnapshot(occurrences: values, corruptRecords: corrupt)
  }

  /// Atomically deletes expired seen occurrences and events for `owner` inside one SQLite
  /// transaction (unlike SwiftData batch deletes, rollback leaves zero partial deletions).
  func cleanupSeen(
    owner: AccountRef, policy: SeenPolicy, now: Date, force: Bool,
    afterOccurrenceDelete: @Sendable () throws -> Void = {}
  ) throws -> SeenCleanup {
    try validateSeen(owner)
    let accountKey = owner.id.storageKey
    let generation = owner.sessionGeneration
    let cutoffTs = now.addingTimeInterval(-policy.retention).timeIntervalSince1970
    let nowTs = now.timeIntervalSince1970

    do {
      let result: SeenCleanup = try db.write { conn in
        if try RoostReadingDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
          throw SeenError.superseded
        }
        let seq = try fetchOrInitSequence(owner.id, in: conn)
        if !force, let last = seq.lastCleanup, now >= last,
          now.timeIntervalSince(last) < policy.cleanupInterval
        {
          return SeenCleanup(occurrences: 0, events: 0, skipped: true)
        }
        try Task.checkCancellation()
        try conn.execute(
          sql: "DELETE FROM seen_occurrence WHERE account_key = ? AND last_observed_at < ?",
          arguments: [accountKey, cutoffTs])
        let expiredCount = conn.changesCount
        if expiredCount > 0 { try afterOccurrenceDelete() }
        try Task.checkCancellation()
        try conn.execute(
          sql: "DELETE FROM seen_event WHERE account_key = ? AND observed_at < ?",
          arguments: [accountKey, cutoffTs])
        let oldEventCount = conn.changesCount
        try conn.execute(
          sql: """
            INSERT INTO seen_sequence (account_key, value, last_cleanup)
            VALUES (?, ?, ?)
            ON CONFLICT(account_key) DO UPDATE SET last_cleanup = excluded.last_cleanup
            """,
          arguments: [accountKey, seq.value, nowTs])
        return SeenCleanup(occurrences: expiredCount, events: oldEventCount, skipped: false)
      }
      if !result.skipped {
        if result.occurrences > 0 || result.events > 0 {
          seenCapacity.removeValue(forKey: owner.id)
          db.incrementalVacuum()
        }
        commitCount += 1
      }
      return result
    } catch {
      seenCapacity.removeAll()
      resetHistoryCaches()
      throw error
    }
  }

  /// Deletes seen rows (occurrences, events, sequences) for every account not in `accounts`.
  func retainSeen(_ accounts: Set<AccountID>) throws {
    let keptKeys = Set(accounts.map(\.storageKey))
    var deletedAny = false
    try db.write { conn in
      for table in ["seen_occurrence", "seen_event", "seen_sequence"] {
        let keys = try String.fetchAll(conn, sql: "SELECT DISTINCT account_key FROM \(table)")
        for key in keys where !keptKeys.contains(key) {
          try conn.execute(sql: "DELETE FROM \(table) WHERE account_key = ?", arguments: [key])
          deletedAny = true
        }
      }
    }
    if deletedAny {
      seenCapacity.removeAll()
      db.incrementalVacuum()
      try db.checkpointTruncate()
      commitCount += 1
    }
  }
}

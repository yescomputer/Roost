import Foundation
import RoostDomain
import RoostIdentity
import SwiftData

extension ReadingPersistenceActor {
  /// Per-transaction state so a batch validates each owner, reads each sequence row, and
  /// prefetches seen and reading-history rows once.
  struct SeenBatchState {
    var seenOwners: [AccountID: UInt64] = [:]
    var historyOwners: [AccountID: UInt64] = [:]
    var sequences: [AccountID: SeenSequenceRecord] = [:]
    var prefetchedEvents = false
    var eventsByID: [UUID: SeenEventRecord] = [:]
    var prefetchedOccurrences = false
    var occurrencesByKey: [String: SeenRecord] = [:]
    var history = ReadingHistoryBatchState()
    let encoder = JSONEncoder()
  }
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
  private func seenEventRow(_ id: UUID) throws -> SeenEventRecord? {
    var descriptor = FetchDescriptor<SeenEventRecord>(
      predicate: #Predicate { $0.eventID == id })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }
  private func seenRow(_ key: String) throws -> SeenRecord? {
    var descriptor = FetchDescriptor<SeenRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }
  private func prefetchSeenEvents(_ ids: [UUID], state: inout SeenBatchState) throws {
    var unique: [UUID] = []
    unique.reserveCapacity(ids.count)
    var seen = Set<UUID>(minimumCapacity: ids.count)
    for id in ids where seen.insert(id).inserted { unique.append(id) }
    if unique.count == 1 {
      if let row = try seenEventRow(unique[0]) {
        state.eventsByID[row.eventID] = row
      }
    } else if unique.count > 1 {
      let targetIDs = unique
      let rows = try modelContext.fetch(
        FetchDescriptor<SeenEventRecord>(
          predicate: #Predicate<SeenEventRecord> { targetIDs.contains($0.eventID) }))
      state.eventsByID.reserveCapacity(rows.count)
      for row in rows { state.eventsByID[row.eventID] = row }
    }
    state.prefetchedEvents = true
  }
  private func prefetchSeenOccurrences(_ keys: [String], state: inout SeenBatchState) throws {
    var unique: [String] = []
    unique.reserveCapacity(keys.count)
    var seen = Set<String>(minimumCapacity: keys.count)
    for key in keys where seen.insert(key).inserted { unique.append(key) }
    if unique.count == 1 {
      if let row = try seenRow(unique[0]) {
        state.occurrencesByKey[row.key] = row
      }
    } else if unique.count > 1 {
      let targetKeys = unique
      let rows = try modelContext.fetch(
        FetchDescriptor<SeenRecord>(
          predicate: #Predicate<SeenRecord> { targetKeys.contains($0.key) }))
      state.occurrencesByKey.reserveCapacity(rows.count)
      for row in rows { state.occurrencesByKey[row.key] = row }
    }
    state.prefetchedOccurrences = true
  }
  private func seenSequence(_ account: AccountID) throws -> SeenSequenceRecord {
    let key = account.storageKey
    var descriptor = FetchDescriptor<SeenSequenceRecord>(
      predicate: #Predicate { $0.accountKey == key })
    descriptor.fetchLimit = 1
    if let row = try modelContext.fetch(descriptor).first { return row }
    let row = SeenSequenceRecord(accountKey: key)
    var occurrences = FetchDescriptor<SeenRecord>(
      predicate: #Predicate { $0.accountKey == key },
      sortBy: [SortDescriptor(\.observationOrder, order: .reverse)])
    occurrences.fetchLimit = 1
    var events = FetchDescriptor<SeenEventRecord>(
      predicate: #Predicate { $0.accountKey == key },
      sortBy: [SortDescriptor(\.observationOrder, order: .reverse)])
    events.fetchLimit = 1
    row.value = max(
      try modelContext.fetch(occurrences).first?.observationOrder ?? 0,
      try modelContext.fetch(events).first?.observationOrder ?? 0)
    modelContext.insert(row)
    return row
  }
  private func seenValue(_ row: SeenRecord, account: AccountID) throws
    -> SeenOccurrence
  {
    let occurrence = try JSONDecoder().decode(OccurrenceIdentity.self, from: row.occurrenceData)
    guard occurrence.entry.query.account == account, row.accountKey == account.storageKey,
      row.key == (try occurrenceKey(occurrence)), row.postKey == postKey(occurrence.post),
      row.observationOrder > 0, row.exposures > 0
    else { throw SeenError.corruptRecord }
    return SeenOccurrence(
      identity: occurrence, lastObservedAt: row.lastObservedAt,
      observationOrder: row.observationOrder, exposures: row.exposures)
  }
  private func seenTransaction<T>(_ body: () throws -> T) throws -> T {
    do {
      let value = try body()
      try Task.checkCancellation()
      if modelContext.hasChanges {
        try modelContext.saveRecordingFailure()
        commitCount += 1
      }
      return value
    } catch {
      modelContext.rollback()
      seenCapacity.removeAll()
      resetHistoryCaches()
      throw error
    }
  }

  func recordSeen(_ event: SeenObservation, policy: SeenPolicy) throws -> SeenReceipt {
    var state = SeenBatchState()
    return try seenTransaction { try applySeen(event, policy: policy, state: &state) }
  }

  func recordSeenBatch(_ batch: [SeenHistoryObservation], policy: SeenPolicy) throws
    -> [SeenReceipt]
  {
    guard batch.count <= 256 else { throw SeenError.capacity }
    var state = SeenBatchState()
    return try seenTransaction {
      guard !batch.isEmpty else { return [] }
      try Task.checkCancellation()
      let keys: [String]
      if batch.count > 1 {
        keys = try batch.map { try occurrenceKey($0.event.occurrence) }
        try prefetchSeenEvents(batch.map(\.event.id), state: &state)
        var nonDuplicateKeys: [String] = []
        nonDuplicateKeys.reserveCapacity(batch.count)
        for (index, item) in batch.enumerated() where state.eventsByID[item.event.id] == nil {
          nonDuplicateKeys.append(keys[index])
        }
        try prefetchSeenOccurrences(nonDuplicateKeys, state: &state)
        var historyKeysByAccount: [AccountID: [String]] = [:]
        for item in batch where item.startedAt != nil {
          let account = item.event.owner.id
          if item.event.occurrence.entry.query.account == account {
            historyKeysByAccount[account, default: []].append(
              historyKey(item.event.occurrence.post))
          }
        }
        try prefetchReadingHistory(for: historyKeysByAccount, state: &state.history)
      } else {
        keys = []
      }
      var receipts: [SeenReceipt] = []
      receipts.reserveCapacity(batch.count)
      for (index, item) in batch.enumerated() {
        let key = keys.isEmpty ? nil : keys[index]
        let receipt = try applySeen(
          item.event, policy: policy, precomputedKey: key, state: &state)
        if let startedAt = item.startedAt {
          let owner = item.event.owner
          if state.historyOwners[owner.id] != owner.sessionGeneration {
            try validateHistory(owner)
            state.historyOwners[owner.id] = owner.sessionGeneration
          }
          try applyReadingHistory(
            item.event, receipt: receipt, content: item.content,
            owner: item.ticket?.owner ?? owner, startedAt: startedAt,
            revision: item.ticket?.revision, state: &state.history)
        }
        receipts.append(receipt)
      }
      try finalizeReadingHistory(state.history)
      return receipts
    }
  }

  private func applySeen(
    _ event: SeenObservation, policy: SeenPolicy, precomputedKey: String? = nil,
    state: inout SeenBatchState
  ) throws -> SeenReceipt {
    if state.seenOwners[event.owner.id] != event.owner.sessionGeneration {
      try validateSeen(event.owner)
      state.seenOwners[event.owner.id] = event.owner.sessionGeneration
    }
    guard event.occurrence.entry.query.account == event.owner.id,
      !event.owner.id.userID.isEmpty, !event.occurrence.entry.entryID.isEmpty,
      !event.occurrence.post.postID.isEmpty, event.observedAt.timeIntervalSince1970.isFinite
    else { throw SeenError.wrongOwner }
    let key = try precomputedKey ?? occurrenceKey(event.occurrence)
    let id = event.id
    let existingEvent: SeenEventRecord?
    if let cached = state.eventsByID[id] {
      existingEvent = cached
    } else if state.prefetchedEvents {
      existingEvent = nil
    } else {
      let fetched = try seenEventRow(id)
      if let fetched { state.eventsByID[id] = fetched }
      existingEvent = fetched
    }
    if let existingEvent {
      guard existingEvent.accountKey == event.owner.id.storageKey,
        existingEvent.occurrenceKey == key, existingEvent.observationOrder > 0
      else {
        throw SeenError.wrongOwner
      }
      return SeenReceipt(
        observationID: id, observationOrder: existingEvent.observationOrder, duplicate: true)
    }
    let accountKey = event.owner.id.storageKey
    let counts = try capacityCounts(event.owner.id)
    guard counts.events < policy.maximumEvents else { throw SeenError.capacity }
    let existing: SeenRecord?
    if let cached = state.occurrencesByKey[key] {
      existing = cached
    } else if state.prefetchedOccurrences {
      existing = nil
    } else {
      let fetched = try seenRow(key)
      if let fetched { state.occurrencesByKey[key] = fetched }
      existing = fetched
    }
    if existing == nil {
      guard counts.occurrences < policy.maximumOccurrences else { throw SeenError.capacity }
    }
    let sequence = try state.sequences[event.owner.id] ?? seenSequence(event.owner.id)
    state.sequences[event.owner.id] = sequence
    guard sequence.value >= 0, sequence.value < Int64.max else {
      throw SeenError.sequenceExhausted
    }
    sequence.value += 1
    if let existing {
      // The key digests the whole occurrence, including its account; an update only needs to
      // reject a row stored under another account rather than decode and re-hash it.
      guard existing.accountKey == accountKey, existing.observationOrder > 0 else {
        throw SeenError.corruptRecord
      }
      guard existing.exposures < Int64.max else { throw SeenError.sequenceExhausted }
      existing.lastObservedAt = max(existing.lastObservedAt, event.observedAt)
      existing.observationOrder = sequence.value
      existing.exposures += 1
    } else {
      let inserted = SeenRecord(
        key: key, accountKey: accountKey,
        postKey: postKey(event.occurrence.post),
        occurrenceData: try state.encoder.encode(event.occurrence),
        date: event.observedAt, order: sequence.value)
      modelContext.insert(inserted)
      state.occurrencesByKey[key] = inserted
    }
    let eventRecord = SeenEventRecord(event, key: key, order: sequence.value)
    modelContext.insert(eventRecord)
    state.eventsByID[id] = eventRecord
    seenCapacity[event.owner.id] = SeenCapacity(
      occurrences: counts.occurrences + (existing == nil ? 1 : 0), events: counts.events + 1)
    return SeenReceipt(observationID: id, observationOrder: sequence.value, duplicate: false)
  }

  private func capacityCounts(_ account: AccountID) throws -> SeenCapacity {
    if let value = seenCapacity[account] { return value }
    let accountKey = account.storageKey
    let value = SeenCapacity(
      occurrences: try modelContext.fetchCount(
        FetchDescriptor<SeenRecord>(
          predicate: #Predicate { $0.accountKey == accountKey })),
      events: try modelContext.fetchCount(
        FetchDescriptor<SeenEventRecord>(
          predicate: #Predicate { $0.accountKey == accountKey })))
    seenCapacity[account] = value
    seenCountQueries += 2
    return value
  }

  private func seenRows(_ account: AccountID) throws -> [SeenRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor(
        predicate: #Predicate { $0.accountKey == key },
        sortBy: [
          SortDescriptor(\.observationOrder, order: .reverse), SortDescriptor(\.postKey),
          SortDescriptor(\.key),
        ]))
  }
  func seenSnapshot(owner: AccountRef) throws -> SeenSnapshot {
    try validateSeen(owner)
    var values: [SeenOccurrence] = []
    var corrupt = 0
    for row in try seenRows(owner.id) {
      do { values.append(try seenValue(row, account: owner.id)) } catch { corrupt += 1 }
    }
    return SeenSnapshot(occurrences: values, corruptRecords: corrupt)
  }

  /// Deletes only expired rows, selected in SQLite; an expired row that no longer decodes is
  /// deleted with them instead of stopping the cleanup.
  func cleanupSeen(
    owner: AccountRef, policy: SeenPolicy, now: Date, force: Bool,
    afterOccurrenceDelete: @Sendable () throws -> Void = {}
  ) throws -> SeenCleanup {
    try validateSeen(owner)
    return try seenTransaction {
      let sequence = try seenSequence(owner.id)
      if !force, let last = sequence.lastCleanup, now >= last,
        now.timeIntervalSince(last) < policy.cleanupInterval
      {
        return SeenCleanup(occurrences: 0, events: 0, skipped: true)
      }
      let cutoff = now.addingTimeInterval(-policy.retention)
      let key = owner.id.storageKey
      // SQLite batch deletes commit immediately. Keep the first cleanup atomic if we just
      // reconstructed a missing sequence from the very rows about to expire.
      let expiredOccurrences = #Predicate<SeenRecord> {
        $0.accountKey == key && $0.lastObservedAt < cutoff
      }
      let expiredEvents = #Predicate<SeenEventRecord> {
        $0.accountKey == key && $0.observedAt < cutoff
      }
      let expiredCount: Int
      let oldEventCount: Int
      if modelContext.hasChanges {
        let expired = try modelContext.fetch(FetchDescriptor(predicate: expiredOccurrences))
        let oldEvents = try modelContext.fetch(FetchDescriptor(predicate: expiredEvents))
        expiredCount = expired.count
        oldEventCount = oldEvents.count
        for row in expired { modelContext.delete(row) }
        for row in oldEvents { modelContext.delete(row) }
      } else {
        expiredCount = try modelContext.fetchCount(FetchDescriptor(predicate: expiredOccurrences))
        oldEventCount = try modelContext.fetchCount(FetchDescriptor(predicate: expiredEvents))
        try Task.checkCancellation()
        if expiredCount > 0 {
          try modelContext.delete(model: SeenRecord.self, where: expiredOccurrences)
          try afterOccurrenceDelete()
        }
        try Task.checkCancellation()
        if oldEventCount > 0 {
          try modelContext.delete(model: SeenEventRecord.self, where: expiredEvents)
        }
      }
      if expiredCount > 0 || oldEventCount > 0 { seenCapacity.removeValue(forKey: owner.id) }
      sequence.lastCleanup = now
      return SeenCleanup(occurrences: expiredCount, events: oldEventCount, skipped: false)
    }
  }
}

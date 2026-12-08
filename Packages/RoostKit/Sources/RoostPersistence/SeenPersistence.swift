import Foundation
import RoostDomain
import RoostIdentity
import SwiftData

extension ReadingPersistenceActor {
  /// Per-transaction state so a batch validates each owner and reads each sequence row once.
  struct SeenBatchState {
    var seenOwners: [AccountID: UInt64] = [:]
    var historyOwners: [AccountID: UInt64] = [:]
    var sequences: [AccountID: SeenSequenceRecord] = [:]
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
  private func seenRow(_ key: String) throws -> SeenRecord? {
    var descriptor = FetchDescriptor<SeenRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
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
      try batch.map { item in
        let receipt = try applySeen(item.event, policy: policy, state: &state)
        if let startedAt = item.startedAt {
          let owner = item.event.owner
          if state.historyOwners[owner.id] != owner.sessionGeneration {
            try validateHistory(owner)
            state.historyOwners[owner.id] = owner.sessionGeneration
          }
          try applyReadingHistory(
            item.event, receipt: receipt, content: item.content,
            owner: item.ticket?.owner ?? owner, startedAt: startedAt,
            revision: item.ticket?.revision)
        }
        return receipt
      }
    }
  }

  private func applySeen(
    _ event: SeenObservation, policy: SeenPolicy, state: inout SeenBatchState
  ) throws -> SeenReceipt {
    if state.seenOwners[event.owner.id] != event.owner.sessionGeneration {
      try validateSeen(event.owner)
      state.seenOwners[event.owner.id] = event.owner.sessionGeneration
    }
    guard event.occurrence.entry.query.account == event.owner.id,
      !event.owner.id.userID.isEmpty, !event.occurrence.entry.entryID.isEmpty,
      !event.occurrence.post.postID.isEmpty, event.observedAt.timeIntervalSince1970.isFinite
    else { throw SeenError.wrongOwner }
    let key = try occurrenceKey(event.occurrence)
    let id = event.id
    var eventQuery = FetchDescriptor<SeenEventRecord>(
      predicate: #Predicate { $0.eventID == id })
    eventQuery.fetchLimit = 1
    if let existing = try modelContext.fetch(eventQuery).first {
      guard existing.accountKey == event.owner.id.storageKey, existing.occurrenceKey == key,
        existing.observationOrder > 0
      else {
        throw SeenError.wrongOwner
      }
      return SeenReceipt(
        observationID: id, observationOrder: existing.observationOrder, duplicate: true)
    }
    let accountKey = event.owner.id.storageKey
    let counts = try capacityCounts(event.owner.id)
    guard counts.events < policy.maximumEvents else { throw SeenError.capacity }
    let existing = try seenRow(key)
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
      modelContext.insert(
        SeenRecord(
          key: key, accountKey: accountKey,
          postKey: postKey(event.occurrence.post),
          occurrenceData: try JSONEncoder().encode(event.occurrence),
          date: event.observedAt, order: sequence.value))
    }
    modelContext.insert(SeenEventRecord(event, key: key, order: sequence.value))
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
  func cleanupSeen(owner: AccountRef, policy: SeenPolicy, now: Date, force: Bool) throws
    -> SeenCleanup
  {
    try validateSeen(owner)
    defer { seenCapacity.removeValue(forKey: owner.id) }
    return try seenTransaction {
      let sequence = try seenSequence(owner.id)
      if !force, let last = sequence.lastCleanup, now >= last,
        now.timeIntervalSince(last) < policy.cleanupInterval
      {
        return SeenCleanup(occurrences: 0, events: 0, skipped: true)
      }
      let cutoff = now.addingTimeInterval(-policy.retention)
      let key = owner.id.storageKey
      let expired = try modelContext.fetch(
        FetchDescriptor<SeenRecord>(
          predicate: #Predicate { $0.accountKey == key && $0.lastObservedAt < cutoff }))
      for row in expired { modelContext.delete(row) }
      let oldEvents = try modelContext.fetch(
        FetchDescriptor<SeenEventRecord>(
          predicate: #Predicate { $0.accountKey == key && $0.observedAt < cutoff }))
      for event in oldEvents { modelContext.delete(event) }
      sequence.lastCleanup = now
      return SeenCleanup(occurrences: expired.count, events: oldEvents.count, skipped: false)
    }
  }
}

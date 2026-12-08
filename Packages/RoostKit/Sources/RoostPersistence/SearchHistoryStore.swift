public import Foundation
public import RoostDomain
public import RoostIdentity
import SwiftData

/// Device-local explicit-query metadata, capped at 30 entries per account. Reads never change
/// recency, there is no time-based expiry, and eviction happens on each submitted query. Clearing
/// the history or removing the account deletes it; generic cache and credential cleanup do not.
public struct SearchHistoryStore: SearchHistoryStoring {
  public static let maximumEntries = 30
  public static let maximumTermScalars = 512
  private let persistence: PersistenceActor
  public init(persistence: PersistenceActor) { self.persistence = persistence }
  public func synchronize(_ owner: AccountRef) async {
    await persistence.synchronizeSearchHistory(owner)
  }
  public func read(owner: AccountRef) async throws -> [RecentSearch] {
    try await persistence.readSearchHistory(owner)
  }
  public func record(_ term: String, filter: SearchResultFilter, owner: AccountRef) async throws
    -> [RecentSearch]
  {
    try await persistence.recordSearch(term, filter: filter, owner: owner, now: Date())
  }
  public func clear(owner: AccountRef) async throws {
    try await persistence.clearSearchHistory(owner)
  }
  public func remove(_ id: UUID, owner: AccountRef) async throws -> [RecentSearch] {
    try await persistence.removeSearch(id, owner: owner)
  }
}

extension PersistenceActor {
  func synchronizeSearchHistory(_ owner: AccountRef) {
    if owner.sessionGeneration > (searchGenerations[owner.id] ?? 0) {
      searchGenerations[owner.id] = owner.sessionGeneration
    }
  }
  private func validateSearchHistory(_ owner: AccountRef) throws {
    try Task.checkCancellation()
    guard owner.sessionGeneration >= (searchGenerations[owner.id] ?? 0) else {
      throw SearchHistoryError.superseded
    }
    let key = owner.id.storageKey
    var descriptor = FetchDescriptor<AccountRecord>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    guard let account = try modelContext.fetch(descriptor).first, !account.pendingRemoval else {
      throw SearchHistoryError.superseded
    }
    synchronizeSearchHistory(owner)
  }
  private func searchRows(_ account: AccountID) throws -> [SearchTokenRecord] {
    let key = account.storageKey
    return try modelContext.fetch(
      FetchDescriptor<SearchTokenRecord>(predicate: #Predicate { $0.accountKey == key }))
  }
  private func recentSearch(_ row: SearchTokenRecord) -> RecentSearch? {
    guard row.kind == "recentQuery", row.formatVersion == 1, row.useOrder > 0,
      let filter = SearchResultFilter(rawValue: row.resultContext), !row.term.isEmpty,
      row.term.unicodeScalars.count <= SearchHistoryStore.maximumTermScalars,
      row.lastUsedAt.timeIntervalSince1970.isFinite
    else { return nil }
    return RecentSearch(
      id: row.recordID, term: row.term, filter: filter, lastUsedAt: row.lastUsedAt)
  }
  func readSearchHistory(_ owner: AccountRef) throws -> [RecentSearch] {
    try validateSearchHistory(owner)
    return recentSearches(try searchRows(owner.id))
  }
  private func recentSearches(_ rows: [SearchTokenRecord]) -> [RecentSearch] {
    var seen: Set<String> = []
    return rows.sorted {
      if $0.useOrder != $1.useOrder { return $0.useOrder > $1.useOrder }
      return $0.recordID.uuidString < $1.recordID.uuidString
    }.compactMap(recentSearch).filter { seen.insert($0.term).inserted }
      .prefix(SearchHistoryStore.maximumEntries).map { $0 }
  }
  func recordSearch(_ raw: String, filter: SearchResultFilter, owner: AccountRef, now: Date) throws
    -> [RecentSearch]
  {
    try validateSearchHistory(owner)
    let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty, term.unicodeScalars.count <= SearchHistoryStore.maximumTermScalars,
      now.timeIntervalSince1970.isFinite
    else { throw SearchHistoryError.invalidTerm }
    let allRows = try searchRows(owner.id)
    let rows = allRows.filter { $0.kind == "recentQuery" }
    let matches = rows.filter { $0.term == term }
    let existing = matches.max { $0.useOrder < $1.useOrder }
    guard matches.allSatisfy({ $0.formatVersion == 1 }) else {
      throw SearchHistoryError.unsupportedVersion
    }
    let lastOrder = rows.map(\.useOrder).max() ?? 0
    guard lastOrder < Int64.max else { throw SearchHistoryError.sequenceExhausted }
    var remaining = allRows
    do {
      let row: SearchTokenRecord
      if let existing {
        row = existing
        row.useOrder = max(0, lastOrder) + 1
        row.lastUsedAt = now
        row.resultContext = filter.rawValue
      } else {
        row = SearchTokenRecord(
          accountKey: owner.id.storageKey, term: term, resultContext: filter.rawValue,
          useOrder: max(0, lastOrder) + 1, now: now)
        modelContext.insert(row)
        remaining.append(row)
      }
      var deleted: Set<ObjectIdentifier> = []
      for duplicate in matches where duplicate.recordID != row.recordID {
        modelContext.delete(duplicate)
        deleted.insert(ObjectIdentifier(duplicate))
      }
      let known = rows.filter { $0.term != term && $0.formatVersion == 1 }.sorted {
        if $0.useOrder != $1.useOrder { return $0.useOrder > $1.useOrder }
        return $0.recordID.uuidString < $1.recordID.uuidString
      }
      for old in known.dropFirst(SearchHistoryStore.maximumEntries - 1) {
        modelContext.delete(old)
        deleted.insert(ObjectIdentifier(old))
      }
      remaining.removeAll { deleted.contains(ObjectIdentifier($0)) }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    // The committed rows are in memory; the result is built from them, not reread.
    return recentSearches(remaining)
  }
  func clearSearchHistory(_ owner: AccountRef) throws {
    try validateSearchHistory(owner)
    do {
      for row in try searchRows(owner.id) where row.kind == "recentQuery" {
        modelContext.delete(row)
      }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
  }
  func removeSearch(_ id: UUID, owner: AccountRef) throws -> [RecentSearch] {
    try validateSearchHistory(owner)
    let allRows = try searchRows(owner.id)
    let rows = allRows.filter { $0.kind == "recentQuery" }
    guard let removed = rows.first(where: { $0.recordID == id }) else {
      return recentSearches(allRows)
    }
    let isRemoved = { (row: SearchTokenRecord) in
      row.kind == "recentQuery" && row.term == removed.term
    }
    do {
      for row in allRows where isRemoved(row) { modelContext.delete(row) }
      try Task.checkCancellation()
      try modelContext.saveRecordingFailure()
    } catch {
      modelContext.rollback()
      throw error
    }
    return recentSearches(allRows.filter { !isRemoved($0) })
  }
  func deleteSearchRowsForRemovedAccount(_ account: AccountID) throws {
    for row in try searchRows(account) { modelContext.delete(row) }
  }
}

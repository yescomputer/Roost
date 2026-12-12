import Foundation
import RoostIdentity
import RoostMedia
import SwiftData

/// Reading history and cached media belong to an account: they are deleted with its row, and a
/// sweep removes anything left for accounts that no longer exist (a late write after removal, or
/// a crash between the database commit and the file cleanup).
extension PersistenceActor {
  static func mediaNamespace(_ account: AccountID) -> String {
    MediaByteKey(scope: .account(account), resource: "", variant: "").namespaceDigest
  }
  static let publicMediaNamespace = MediaByteKey(
    scope: .publicResource, resource: "", variant: ""
  ).namespaceDigest

  func deleteSeenRowsForRemovedAccount(_ account: AccountID) throws {
    let key = account.storageKey
    for row in try modelContext.fetch(
      FetchDescriptor<SeenRecord>(predicate: #Predicate { $0.accountKey == key }))
    {
      modelContext.delete(row)
    }
    for row in try modelContext.fetch(
      FetchDescriptor<SeenEventRecord>(
        predicate: #Predicate { $0.accountKey == key }))
    {
      modelContext.delete(row)
    }
    for row in try modelContext.fetch(
      FetchDescriptor<SeenSequenceRecord>(
        predicate: #Predicate { $0.accountKey == key }))
    {
      modelContext.delete(row)
    }
  }

  func deleteMediaRowsForRemovedAccount(_ account: AccountID) throws {
    let namespace = Self.mediaNamespace(account)
    for row in try modelContext.fetch(
      FetchDescriptor<MediaCacheEntry>(
        predicate: #Predicate { $0.namespace == namespace }))
    {
      modelContext.delete(row)
    }
  }

  func deleteReadingHistory(_ account: AccountID) throws {
    let key = account.storageKey
    for row in try modelContext.fetch(
      FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
    {
      modelContext.delete(row)
    }
    for row in try modelContext.fetch(
      FetchDescriptor<ReadingHistoryPolicyRecord>(predicate: #Predicate { $0.accountKey == key }))
    {
      modelContext.delete(row)
    }
  }
}

extension ReadingPersistenceActor {
  /// Deletes the reading history of every account not in `accounts`.
  /// Counts orphans in SQLite first, so a sweep with nothing to remove hydrates no rows.
  func retainSeen(_ accounts: Set<AccountID>) throws {
    let keys = Array(Set(accounts.map(\.storageKey)))
    var changed = false
    do {
      let occurrences = #Predicate<SeenRecord> { !keys.contains($0.accountKey) }
      if try modelContext.fetchCount(FetchDescriptor(predicate: occurrences)) > 0 {
        try modelContext.delete(model: SeenRecord.self, where: occurrences)
        changed = true
      }
      let events = #Predicate<SeenEventRecord> { !keys.contains($0.accountKey) }
      if try modelContext.fetchCount(FetchDescriptor(predicate: events)) > 0 {
        try modelContext.delete(model: SeenEventRecord.self, where: events)
        changed = true
      }
      let sequences = #Predicate<SeenSequenceRecord> { !keys.contains($0.accountKey) }
      if try modelContext.fetchCount(FetchDescriptor(predicate: sequences)) > 0 {
        try modelContext.delete(model: SeenSequenceRecord.self, where: sequences)
        changed = true
      }
    } catch {
      modelContext.rollback()
      seenCapacity.removeAll()
      throw error
    }
    guard changed else { return }
    seenCapacity.removeAll()
    try saveRetention()
  }

  private func saveRetention() throws {
    do { try modelContext.saveRecordingFailure() } catch {
      modelContext.rollback()
      throw error
    }
  }
}

extension MediaPersistenceActor {
  /// Deletes media index rows outside the public namespace and `accounts`, and stages
  /// unretained namespace directories plus any unclaimed retired remnants for off-actor removal.
  func retainMedia(_ accounts: Set<AccountID>, files: MediaCacheFiles) async throws {
    try Task.checkCancellation()
    let namespaces = Set(accounts.map(PersistenceActor.mediaNamespace)).union([
      PersistenceActor.publicMediaNamespace
    ])
    let candidates = try files.removalCandidates { !namespaces.contains($0) }
    invalidateActiveMediaWrites { !namespaces.contains($0.namespace) }
    // Count orphans in SQLite first; when none exist, no row is deleted and the budget stays.
    let retained = Array(namespaces)
    let orphaned = #Predicate<MediaCacheEntry> { !retained.contains($0.namespace) }
    try batchDeleteMediaEntries(where: orphaned)
    let retired = try files.stageRemoval(candidates)
    try await removeRetiredMediaDirectories(retired, files: files)
  }
}

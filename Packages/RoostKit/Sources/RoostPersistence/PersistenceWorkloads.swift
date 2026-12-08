import Foundation
import RoostIdentity
import SwiftData

/// Each workload owns its context and serial executor. Sharing the versioned container
/// preserves existing data and atomic account removal without putting file I/O on drafts.
@ModelActor
actor MediaPersistenceActor {
  var mediaBudget: MediaBudgetIndex?
  var fullMediaScans = 0
  var evictionFetches = 0
  var mediaCommits = 0
  var pendingMediaTouches = 0
  var mediaTouchFlush: Task<Void, Never>?
  var mediaGenerations: [AccountID: UInt64] = [:]
  var retiredGenerations: [AccountID: UInt64] = [:]
  func configure(retired: [AccountID: UInt64]) {
    modelContext.autosaveEnabled = false
    retiredGenerations.merge(retired) { max($0, $1) }
  }
  func prepareRemoval(_ account: AccountID, generation: UInt64) {
    modelContext.rollback()
    mediaBudget = nil
    pendingMediaTouches = 0
    mediaTouchFlush?.cancel()
    mediaTouchFlush = nil
    retiredGenerations[account] = max(generation, mediaGenerations[account] ?? 0)
  }
}

@ModelActor
actor ReadingPersistenceActor {
  struct SeenCapacity: Sendable {
    let occurrences: Int
    let events: Int
  }
  var seenCapacity: [AccountID: SeenCapacity] = [:]
  var seenCountQueries = 0
  var commitCount = 0
  var seenGenerations: [AccountID: UInt64] = [:]
  var retiredGenerations: [AccountID: UInt64] = [:]
  var historyGenerations: [AccountID: UInt64] = [:]
  var historyAccounts: Set<AccountID>?
  var removedHistoryAccounts: Set<AccountID> = []
  /// Committed policy values per account; reads never refetch the policy row while cached.
  struct HistoryPolicy: Sendable {
    let retentionDays: Int
    let revision: UUID
    let changedAt: Date
  }
  var historyPolicies: [AccountID: HistoryPolicy] = [:]
  /// Reading-history row counts maintained incrementally once counted.
  var historyCounts: [AccountID: Int] = [:]
  func configure(retired: [AccountID: UInt64]) {
    modelContext.autosaveEnabled = false
    for (account, generation) in retired
    where retiredGenerations[account].map({ generation > $0 }) ?? true {
      removedHistoryAccounts.insert(account)
    }
    retiredGenerations.merge(retired) { max($0, $1) }
    resetHistoryCaches()
  }
  func prepareRemoval(_ account: AccountID, generation: UInt64) {
    modelContext.rollback()
    seenCapacity.removeValue(forKey: account)
    removedHistoryAccounts.insert(account)
    retiredGenerations[account] = max(generation, seenGenerations[account] ?? 0)
    resetHistoryCaches()
  }
  /// Called whenever uncommitted rows are rolled back or account membership changes.
  func resetHistoryCaches() {
    historyPolicies.removeAll()
    historyCounts.removeAll()
  }
}

/// Facades resolve their shared workload once, off the main actor. Later high frequency
/// operations never queue on the actor responsible for credentials, drafts and receipts.
actor MediaPersistenceAccess {
  private let source: PersistenceActor
  private var cached: MediaPersistenceActor?
  init(_ source: PersistenceActor) { self.source = source }
  func worker() async -> MediaPersistenceActor {
    if let cached { return cached }
    let value = await source.mediaWorker()
    cached = value
    return value
  }
}

actor ReadingPersistenceAccess {
  private let source: PersistenceActor
  private var cached: ReadingPersistenceActor?
  init(_ source: PersistenceActor) { self.source = source }
  func worker() async -> ReadingPersistenceActor {
    if let cached { return cached }
    let value = await source.readingWorker()
    cached = value
    return value
  }
}

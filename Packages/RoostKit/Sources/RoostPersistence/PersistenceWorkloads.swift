import Foundation
import RoostIdentity
import SwiftData

/// Each workload owns its context and serial executor. Sharing the versioned container
/// preserves existing data and atomic account removal without putting file I/O on drafts.
@ModelActor
actor MediaPersistenceActor {
  struct MediaBudgetBuild {
    let id: UInt64
    let startEpoch: UInt64
    let task: Task<Void, Never>
    var waiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]
  }
  struct ActiveMediaWrite {
    let namespace: String
    let owner: AccountRef?
    var invalidated = false
  }
  var mediaBudget: MediaBudgetIndex?
  var mediaBudgetBuild: MediaBudgetBuild?
  var nextMediaBudgetBuildID: UInt64 = 0
  var nextMediaWriteID: UInt64 = 0
  var activeMediaWrites: [UInt64: ActiveMediaWrite] = [:]
  var activeRetiredMediaDirectories: Set<String> = []
  var fullMediaScans = 0
  var evictionFetches = 0
  var mediaSequenceFetches = 0
  var mediaCommits = 0
  var mediaIndexMutationEpoch: UInt64 = 0
  var mediaBudgetInvalidationEpoch: UInt64 = 0
  var pendingMediaTouches = 0
  var pendingMediaTouchOrders: [String: (row: MediaCacheEntry, order: Int64)] = [:]
  var pendingMediaSequence: MediaCacheSequence?
  var mediaTouchFlush: Task<Void, Never>?
  var mediaGenerations: [AccountID: UInt64] = [:]
  var retiredGenerations: [AccountID: UInt64] = [:]
  var pendingMediaTouchCount: Int { pendingMediaTouchOrders.count }
  var hasPendingMediaSequence: Bool { pendingMediaSequence != nil }
  var hasInFlightMediaBudgetBuild: Bool { mediaBudgetBuild != nil }
  var mediaBudgetWaiterCount: Int { mediaBudgetBuild?.waiters.count ?? 0 }
  var activeMediaWriteCount: Int { activeMediaWrites.count }
  var activeRetiredMediaDirectoryCount: Int { activeRetiredMediaDirectories.count }
  struct MediaWorkHooks: Sendable {
    var beforeMediaBudgetScanYield: (@Sendable () async -> Void)?
    var onMediaBudgetWaiterJoined: (@Sendable (Int) -> Void)?
    var beforeMediaCleanupYield: (@Sendable () async -> Void)?
    var beforeMediaCleanupCommit: (@Sendable () throws -> Void)?
    var duringMediaSweepScan: (@Sendable () async -> Void)?
    var beforeRetiredDirectoryRemoval: (@Sendable () async -> Void)?
  }
  #if DEBUG
    var mediaWork = MediaWorkHooks()
  #else
    var mediaWork: MediaWorkHooks { MediaWorkHooks() }
  #endif
  func configure(retired: [AccountID: UInt64]) {
    modelContext.autosaveEnabled = false
    retiredGenerations.merge(retired) { max($0, $1) }
    if !retired.isEmpty {
      invalidateActiveMediaWrites { write in
        guard let owner = write.owner, let threshold = retiredGenerations[owner.id] else {
          return false
        }
        return owner.sessionGeneration <= threshold
      }
    }
  }
  func clearPendingMediaTouches() {
    pendingMediaTouches = 0
    pendingMediaTouchOrders.removeAll()
    pendingMediaSequence = nil
    mediaTouchFlush?.cancel()
    mediaTouchFlush = nil
  }
  func cancelInFlightMediaBudgetBuild() {
    guard let build = mediaBudgetBuild else { return }
    mediaBudgetBuild = nil
    build.task.cancel()
    for (requestID, continuation) in build.waiters {
      if activeMediaWrites[requestID]?.invalidated == true {
        continuation.resume(throwing: MediaCacheError.superseded)
      } else {
        continuation.resume()
      }
    }
  }
  func invalidateActiveMediaWrites(where predicate: (ActiveMediaWrite) -> Bool) {
    var invalidatedIDs: [UInt64] = []
    for (id, write) in activeMediaWrites where !write.invalidated && predicate(write) {
      activeMediaWrites[id]?.invalidated = true
      invalidatedIDs.append(id)
    }
    guard !invalidatedIDs.isEmpty, var build = mediaBudgetBuild else { return }
    var resumed: [CheckedContinuation<Void, any Error>] = []
    for id in invalidatedIDs {
      if let continuation = build.waiters.removeValue(forKey: id) {
        resumed.append(continuation)
      }
    }
    if build.waiters.isEmpty {
      mediaBudgetBuild = nil
      build.task.cancel()
    } else {
      mediaBudgetBuild = build
    }
    for continuation in resumed {
      continuation.resume(throwing: MediaCacheError.superseded)
    }
  }
  func invalidateMediaBudget(clearingNamespace: String? = nil) {
    if let clearingNamespace {
      invalidateActiveMediaWrites { $0.namespace == clearingNamespace }
    }
    mediaBudget = nil
    mediaIndexMutationEpoch &+= 1
    mediaBudgetInvalidationEpoch &+= 1
    cancelInFlightMediaBudgetBuild()
  }
  func prepareRemoval(_ account: AccountID, generation: UInt64) {
    modelContext.rollback()
    let retired = max(
      generation, max(mediaGenerations[account] ?? 0, retiredGenerations[account] ?? 0))
    retiredGenerations[account] = retired
    invalidateActiveMediaWrites {
      $0.owner?.id == account && ($0.owner?.sessionGeneration ?? 0) <= retired
    }
    invalidateMediaBudget()
    clearPendingMediaTouches()
  }
}

@ModelActor
actor ReadingPersistenceActor {
  struct SeenCapacity: Sendable {
    let occurrences: Int
    let events: Int
  }
  struct HistoryReadHooks: Sendable {
    var afterSearchFetch: (@Sendable (Int, Bool) async -> Void)?
    var afterEntriesChunk: (@Sendable (Int, Int, Bool) async -> Void)?
  }
  var seenCapacity: [AccountID: SeenCapacity] = [:]
  var seenCountQueries = 0
  var commitCount = 0
  // Only in-flight reads need invalidation. Never make a different account re-read a
  // large page just because another window recorded an exposure.
  var activeHistoryReads: [UUID: AccountID] = [:]
  var historyOffloadedReadAttempts = 0
  var historyReadFallbackCount = 0
  var historyReadHooks = HistoryReadHooks()
  var historyReader: ReadingHistoryReadWorker?
  var seenGenerations: [AccountID: UInt64] = [:]
  var retiredGenerations: [AccountID: UInt64] = [:]
  var historyGenerations: [AccountID: UInt64] = [:]
  var historyAccounts: Set<AccountID>?
  var removedHistoryAccounts: Set<AccountID> = []
  /// Committed policy values per account; reads never refetch the policy row while cached.
  struct HistoryPolicy: Sendable, Equatable {
    let retentionDays: Int
    let revision: UUID
    let changedAt: Date
  }
  var historyPolicies: [AccountID: HistoryPolicy] = [:]
  /// Reading-history row counts maintained incrementally once counted.
  var historyCounts: [AccountID: Int] = [:]
  func setHistoryReadHooks(_ hooks: HistoryReadHooks) {
    historyReadHooks = hooks
  }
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
    activeHistoryReads.removeAll()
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

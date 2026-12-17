import Foundation
import RoostIdentity

/// Dedicated SQLite-backed actor for seen exposures and reading history (`roost-reading.sqlite`),
/// independent of drafts and media.
actor ReadingPersistenceActor {
  struct SeenCapacity: Sendable {
    let occurrences: Int
    let events: Int
  }
  struct HistoryPolicy: Sendable, Equatable {
    let retentionDays: Int
    let revision: UUID
    let changedAt: Date
  }

  static let maximumHistoryRows = 10_000
  static let historyLookupChunkSize = 256

  let db: RoostReadingDatabase
  private weak var persistence: PersistenceActor?
  var seenCapacity: [AccountID: SeenCapacity] = [:]
  var seenCountQueries = 0
  var commitCount = 0
  var seenGenerations: [AccountID: UInt64] = [:]
  var retiredGenerations: [AccountID: UInt64] = [:]
  var historyGenerations: [AccountID: UInt64] = [:]
  var historyAccounts: Set<AccountID>?
  var removedHistoryAccounts: Set<AccountID> = []
  var historyPolicies: [AccountID: HistoryPolicy] = [:]
  var historyCounts: [AccountID: Int] = [:]

  init(database: RoostReadingDatabase, persistence: PersistenceActor?) {
    self.db = database
    self.persistence = persistence
  }

  func registeredActiveAccounts() async -> (
    accounts: Set<AccountID>, generations: [AccountID: UInt64]
  ) {
    guard let persistence else { return ([], [:]) }
    return (try? await persistence.activeAccountSnapshot()) ?? ([], [:])
  }

  func configure(retired: [AccountID: UInt64]) {
    for (account, generation) in retired
    where retiredGenerations[account].map({ generation > $0 }) ?? true {
      removedHistoryAccounts.insert(account)
    }
    retiredGenerations.merge(retired) { max($0, $1) }
    resetHistoryCaches()
  }

  func prepareRemoval(_ account: AccountID, generation: UInt64) {
    seenCapacity.removeValue(forKey: account)
    removedHistoryAccounts.insert(account)
    retiredGenerations[account] = max(generation, seenGenerations[account] ?? 0)
    resetHistoryCaches()
  }

  func noteAccountInstalled(_ account: AccountID, generation: UInt64) {
    removedHistoryAccounts.remove(account)
    retiredGenerations.removeValue(forKey: account)
    seenGenerations[account] = max(generation, seenGenerations[account] ?? 0)
    historyGenerations[account] = max(generation, historyGenerations[account] ?? 0)
    if historyAccounts != nil { historyAccounts?.insert(account) }
  }

  func resetHistoryCaches() {
    historyPolicies.removeAll()
    historyCounts.removeAll()
  }
}

actor ReadingPersistenceAccess {
  private let source: PersistenceActor
  private var cached: ReadingPersistenceActor?
  init(_ source: PersistenceActor) { self.source = source }
  func worker() async throws -> ReadingPersistenceActor {
    if let cached { return cached }
    let value = try await source.readingWorker()
    cached = value
    return value
  }
}

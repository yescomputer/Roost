public import Foundation
internal import GRDB
import RoostDomain
import RoostIdentity

extension TimelineFileCache {
  private static let orphanGracePeriod: TimeInterval = 30

  /// Drops the resident pages and viewports of the queries `matching` selects.
  func forgetPages(matching: (QueryIdentity) -> Bool) {
    memory.removeAll(where: matching)
    memoryQueries = memoryQueries.filter { !matching($0) }
    for query in latestViewports.keys where matching(query) {
      latestViewports.removeValue(forKey: query)
    }
  }

  func remember(_ envelope: Envelope, for query: QueryIdentity, cost: Int) {
    memory.insert(envelope, for: query, cost: cost)
    memoryQueries.removeAll { $0 == query }
    memoryQueries.append(query)
    let limit = max(16, policy.memoryEntries * 2)
    if memoryQueries.count > limit { memoryQueries.removeFirst(memoryQueries.count - limit) }
  }

  /// Loads the account's confirmed facts. A damaged fact row resets the account's disposable
  /// timeline partition (reported as `true`) so later reads and writes recover.
  @discardableResult
  func ensureConfirmedFacts(
    owner: AccountRef, credentialRevision: UInt64? = nil
  ) throws -> Bool {
    removeLegacyDirectoryIfNeeded()
    let reset = try confirmedFacts.ensureOverlay(
      owner: owner, credentialRevision: credentialRevision)
    if reset {
      forgetPages { $0.account == owner.id }
      mentionIndexes.removeValue(forKey: owner.id)
    }
    return reset
  }

  struct CleanupState {
    var inProgress = false
    var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    mutating func markClosed() {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.continuation.resume(throwing: TimelineCacheError.superseded)
      }
    }
  }

  var hasCleanupWaiters: Bool { !cleanupState.waiters.isEmpty }

  private func acquireCleanupGate() async throws {
    if !cleanupState.inProgress {
      cleanupState.inProgress = true
      return
    }
    try Task.checkCancellation()
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        if isClosed {
          continuation.resume(throwing: TimelineCacheError.superseded)
          return
        }
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if !cleanupState.inProgress {
          cleanupState.inProgress = true
          continuation.resume(returning: ())
          return
        }
        cleanupState.waiters.append((id: waiterID, continuation: continuation))
      }
    } onCancel: {
      Task { await self.cancelCleanupWaiter(waiterID) }
    }
  }

  private func cancelCleanupWaiter(_ id: UUID) {
    guard let index = cleanupState.waiters.firstIndex(where: { $0.id == id }) else { return }
    let waiter = cleanupState.waiters.remove(at: index)
    waiter.continuation.resume(throwing: CancellationError())
  }

  private func releaseCleanupGate() {
    while !cleanupState.waiters.isEmpty {
      let next = cleanupState.waiters.removeFirst()
      if isClosed {
        next.continuation.resume(throwing: TimelineCacheError.superseded)
      } else {
        cleanupState.inProgress = true
        next.continuation.resume(returning: ())
        return
      }
    }
    cleanupState.inProgress = false
  }

  /// Evicts expired, incompatible, and oldest over-capacity page rows from SQLite, removes
  /// unreferenced and orphaned `.page` files (respecting active `inFlightBodies` and a grace
  /// period for non-forced passes), and cleans up any leftover staged `.removing-*` directories.
  public func cleanup(now: Date = Date(), force: Bool = false) async throws -> CacheCleanup {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try Task.checkCancellation()
    try await acquireCleanupGate()
    defer { releaseCleanupGate() }
    guard !isClosed else { throw TimelineCacheError.superseded }
    try Task.checkCancellation()

    if !force, let lastCleanup, now >= lastCleanup,
      now.timeIntervalSince(lastCleanup) < policy.cleanupInterval
    {
      return CacheCleanup(removedFiles: 0, remainingBytes: 0, skipped: true)
    }

    removeLegacyDirectoryIfNeeded()
    try rejectSymlink(directory)

    let cutoff = now.timeIntervalSince1970 - policy.retention
    let maxBytes = policy.byteCapacity
    let expectedFormat = Self.formatVersion

    struct CandidateRow: Sendable {
      let accountKey: String
      let queryDigest: String
      let bodyDigest: String
      let byteCount: Int
      let formatVersion: Int
      let savedAt: Double
    }

    var removedRows = 0
    var remainingBytes = 0
    var liveDigests: Set<String> = []
    var deletedQueryDigests: Set<String> = []

    if let db = try openExistingDatabase() {
      let outcome: (removed: Int, remaining: Int, live: Set<String>, deleted: Set<String>) =
        try db.write { conn in
          let rows: [CandidateRow] = try Row.fetchAll(
            conn,
            sql: """
              SELECT account_key, query_digest, body_digest, byte_count, format_version, saved_at
              FROM timeline_page
              ORDER BY saved_at ASC, query_digest ASC
              """
          ).map { row in
            CandidateRow(
              accountKey: row["account_key"],
              queryDigest: row["query_digest"],
              bodyDigest: row["body_digest"],
              byteCount: row["byte_count"],
              formatVersion: row["format_version"],
              savedAt: row["saved_at"])
          }

          var toDelete: [CandidateRow] = []
          var survivors: [CandidateRow] = []
          for row in rows {
            if row.formatVersion != expectedFormat || row.savedAt < cutoff {
              toDelete.append(row)
            } else {
              survivors.append(row)
            }
          }

          // Compute unique-body total bytes across survivors (oldest-first eviction).
          var refCounts: [String: Int] = [:]
          var bodySizes: [String: Int] = [:]
          for row in survivors {
            let key = "\(row.accountKey)\0\(row.bodyDigest)"
            refCounts[key, default: 0] += 1
            bodySizes[key] = row.byteCount
          }
          var total = bodySizes.values.reduce(0, +)
          var kept: [CandidateRow] = []
          for row in survivors {
            if total > maxBytes {
              let key = "\(row.accountKey)\0\(row.bodyDigest)"
              toDelete.append(row)
              let nextCount = (refCounts[key] ?? 1) - 1
              refCounts[key] = nextCount
              if nextCount <= 0 {
                total -= bodySizes[key] ?? row.byteCount
              }
            } else {
              kept.append(row)
            }
          }

          var deletedDigests: Set<String> = []
          for row in toDelete {
            try conn.execute(
              sql: "DELETE FROM timeline_page WHERE account_key = ? AND query_digest = ?",
              arguments: [row.accountKey, row.queryDigest])
            try conn.execute(
              sql: "DELETE FROM timeline_page_entity WHERE account_key = ? AND query_digest = ?",
              arguments: [row.accountKey, row.queryDigest])
            deletedDigests.insert(row.queryDigest)
          }

          let live = Set(kept.map(\.bodyDigest))
          return (toDelete.count, max(0, total), live, deletedDigests)
        }

      removedRows = outcome.removed
      remainingBytes = outcome.remaining
      liveDigests = outcome.live
      deletedQueryDigests = outcome.deleted

      if removedRows > 0 {
        db.incrementalVacuum()
        forgetPages { query in
          guard let qd = try? digest(query) else { return true }
          return deletedQueryDigests.contains(qd)
        }
        mentionIndexes.removeAll()
      }
    }

    // Sweep unreferenced orphan `.page` files and leftover `.removing-*` / `.staging-*` directories.
    let manager = FileManager.default
    var removedOrphans = 0
    if manager.fileExists(atPath: directory.path) {
      let entries = try manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      for entry in entries {
        try Task.checkCancellation()
        try rejectSymlink(entry)
        let name = entry.lastPathComponent
        if name.hasPrefix(".removing-") || name.hasPrefix(".staging-") {
          try? manager.removeItem(at: entry)
          continue
        }
        guard Self.isDigest(name) else { continue }
        let files =
          (try? manager.contentsOfDirectory(
            at: entry, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var remainingInFolder = 0
        for file in files {
          try rejectSymlink(file)
          let bodyDigest = file.deletingPathExtension().lastPathComponent
          let inFlightKey = "\(name)/\(bodyDigest)"
          if file.pathExtension == "page", Self.isDigest(bodyDigest),
            liveDigests.contains(bodyDigest) || inFlightBodies.contains(inFlightKey)
          {
            remainingInFolder += 1
            continue
          }
          if !force {
            let mtime =
              (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
              .contentModificationDate ?? .distantPast
            if now.timeIntervalSince(mtime) < Self.orphanGracePeriod {
              remainingInFolder += 1
              continue
            }
          }
          let removedFile: Bool
          if let authority = self.credentialAuthority {
            removedFile = try authority.withPartitionPublishLock(partitionDigest: name) {
              (try? FileManager.default.removeItem(at: file)) != nil
            }
          } else {
            removedFile = (try? manager.removeItem(at: file)) != nil
          }
          if removedFile {
            if file.pathExtension == "page" { removedOrphans += 1 }
          } else {
            remainingInFolder += 1
          }
        }
        if remainingInFolder == 0 {
          try? manager.removeItem(at: entry)
        }
      }
    }

    lastCleanup = now
    return CacheCleanup(
      removedFiles: max(removedRows, removedOrphans),
      remainingBytes: remainingBytes,
      skipped: false)
  }
}

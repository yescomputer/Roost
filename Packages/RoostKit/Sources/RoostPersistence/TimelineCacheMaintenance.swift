public import Foundation
import RoostDomain
import RoostIdentity
import Synchronization

extension TimelineFileCache {
  /// Drops the resident pages and viewports of the queries `matching` selects.
  func forgetPages(for account: AccountID? = nil, matching: (QueryIdentity) -> Bool) {
    memory.removeAll(where: matching)
    memoryQueries = memoryQueries.filter { !matching($0) }
    for query in latestViewports.keys where matching(query) {
      latestViewports.removeValue(forKey: query)
    }
    lookupIndex.removePages(for: account, matching: matching)
  }

  func remember(_ envelope: Envelope, for query: QueryIdentity, cost: Int) {
    memory.insert(envelope, for: query, cost: cost)
    memoryQueries.removeAll { $0 == query }
    memoryQueries.append(query)
    let limit = max(16, policy.memoryEntries * 2)
    if memoryQueries.count > limit { memoryQueries.removeFirst(memoryQueries.count - limit) }
  }

  var lookupIndexCount: Int { lookupIndex.count }
  var lookupIndexEstimatedBytes: Int { lookupIndex.estimatedBytes }

  /// Loads the account's confirmed facts. A damaged overlay or journal resets the account's
  /// disposable partition (reported as `true`) so later reads and writes recover.
  @discardableResult
  func ensureConfirmedFacts(
    owner: AccountRef, persistBase: Bool = true, credentialRevision: UInt64? = nil,
    pollDisk: Bool = true
  ) throws -> Bool {
    let reset = try confirmedFacts.ensureOverlay(
      owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
      pollDisk: pollDisk)
    if reset {
      forgetPages(for: owner.id) { $0.account == owner.id }
      mentionIndexes.removeValue(forKey: owner.id)
      cleanupState.markAccountCleared(owner.id)
      invalidateOverlayLoads(for: owner.id)
    }
    return reset
  }

  struct CleanupState {
    var inProgress = false
    var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var clearedAccounts: Set<AccountID> = []
    private var retainedAccounts: Set<AccountID>?
    private var overlayMutations: [AccountID: UInt64] = [:]

    mutating func beginPass() {
      inProgress = true
      clearedAccounts.removeAll(keepingCapacity: true)
      retainedAccounts = nil
      overlayMutations.removeAll(keepingCapacity: true)
    }

    mutating func resetPassTracking() {
      clearedAccounts.removeAll(keepingCapacity: false)
      retainedAccounts = nil
      overlayMutations.removeAll(keepingCapacity: false)
    }

    mutating func markClosed() {
      let pending = waiters
      waiters.removeAll()
      for waiter in pending {
        waiter.continuation.resume(throwing: TimelineCacheError.superseded)
      }
      resetPassTracking()
    }

    mutating func markAccountCleared(_ account: AccountID) {
      guard inProgress else { return }
      clearedAccounts.insert(account)
      overlayMutations[account, default: 0] &+= 1
    }

    mutating func markAccountsRetained(_ retained: Set<AccountID>) {
      guard inProgress else { return }
      retainedAccounts = retainedAccounts?.intersection(retained) ?? retained
    }

    mutating func markOverlayMutated(_ account: AccountID) {
      guard inProgress else { return }
      overlayMutations[account, default: 0] &+= 1
    }

    func wasAccountCleared(_ account: AccountID) -> Bool {
      if clearedAccounts.contains(account) { return true }
      if let retained = retainedAccounts, !retained.contains(account) { return true }
      return false
    }

    func overlayMutationCount(for account: AccountID) -> UInt64 {
      overlayMutations[account] ?? 0
    }
  }

  enum CleanupStep: Sendable {
    case afterInspect(URL)
    case afterFold(URL)
    case afterOverlayEncode(AccountID)
  }

  private enum SnapshotInspection: Sendable {
    case missing
    case changedWhileSampling
    case valid(
      Envelope, bytes: Int, identity: TimelineViewportFile.ContentIdentity, viewportBytes: Data?)
    case expiredOrInvalid(
      account: AccountID, storedAt: Date, identity: TimelineViewportFile.ContentIdentity)
    case corrupt(stamp: SnapshotFileStamp, identity: TimelineViewportFile.ContentIdentity?)
  }

  private enum FoldPreparation: Sendable {
    case unchanged
    case remove
    case oversized
    case rewrite(Data)
  }

  private static func fileStamp(_ url: URL) -> SnapshotFileStamp? {
    try? SnapshotFileStamp.read(url)
  }

  private static func actualRegularFileSize(_ url: URL) -> Int {
    guard let stamp = fileStamp(url), stamp.size > 0 else { return 0 }
    return Int(stamp.size)
  }

  private static func readBoundedViewportBytes(_ viewportURL: URL) -> Data? {
    do {
      guard FileManager.default.fileExists(atPath: viewportURL.path) else { return nil }
      guard fileStamp(viewportURL) != nil else { return nil }
      let data = try TimelineCacheNames.boundedRead(
        viewportURL, maximumBytes: TimelineViewportFile.maximumBytes)
      guard data.count <= TimelineViewportFile.maximumBytes else { return nil }
      return data
    } catch {
      return nil
    }
  }

  @concurrent private static func listPartitions(in directory: URL) async throws -> [URL] {
    do {
      return try FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil
      ).filter { isDigest($0.lastPathComponent) }
    } catch CocoaError.fileReadNoSuchFile {
      return []
    }
  }

  @concurrent private static func listPartitionEntries(in partition: URL) async throws -> [URL] {
    do {
      return try FileManager.default.contentsOfDirectory(
        at: partition, includingPropertiesForKeys: [.isRegularFileKey])
    } catch CocoaError.fileReadNoSuchFile {
      return []
    }
  }

  @concurrent private static func inspectSnapshot(
    file: URL, partitionDigest: String, now: Date, retention: TimeInterval,
    maximumEntryBytes: Int, expectedFormatVersion: Int, names: TimelineCacheNames,
    stepHook: (@Sendable (CleanupStep) async -> Void)?
  ) async throws -> SnapshotInspection {
    guard let initialStamp = fileStamp(file) else { return .missing }
    let bytes = Int(initialStamp.size)
    // Capture snapshot identity BEFORE reading & decoding so `old` and
    // `originalSnapshotIdentity` are bound to the exact same file version.
    var originalSnapshotIdentity: TimelineViewportFile.ContentIdentity?
    var envelope: Envelope?
    if bytes <= maximumEntryBytes {
      originalSnapshotIdentity = try? TimelineViewportFile.ContentIdentity(
        file, maximumBytes: maximumEntryBytes)
      if let identity = originalSnapshotIdentity {
        let rawSnapshot: Data
        do {
          rawSnapshot = try TimelineCacheNames.boundedRead(file, maximumBytes: maximumEntryBytes)
        } catch CocoaError.fileReadNoSuchFile {
          return .missing
        }
        let afterIdentity = try? TimelineViewportFile.ContentIdentity(
          file, maximumBytes: maximumEntryBytes)
        guard rawSnapshot.count == identity.bytes, afterIdentity == identity else {
          await stepHook?(.afterInspect(file))
          return .changedWhileSampling
        }
        envelope = try? JSONDecoder().decode(Envelope.self, from: rawSnapshot)
      } else if fileStamp(file) != initialStamp {
        await stepHook?(.afterInspect(file))
        return .changedWhileSampling
      }
    }
    let result: SnapshotInspection
    if let old = envelope, let originalSnapshotIdentity {
      let account = old.archive.query.account
      let accountDigest = try? names.account(account)
      if old.formatVersion == expectedFormatVersion,
        now.timeIntervalSince(old.storedAt) <= retention,
        (try? old.archive.validate()) != nil,
        accountDigest == partitionDigest
      {
        let viewportPath = TimelineViewportFile.location(file)
        let originalViewportBytes = readBoundedViewportBytes(viewportPath)
        result = .valid(
          old, bytes: bytes, identity: originalSnapshotIdentity,
          viewportBytes: originalViewportBytes)
      } else if accountDigest == partitionDigest {
        result = .expiredOrInvalid(
          account: account, storedAt: old.storedAt, identity: originalSnapshotIdentity)
      } else {
        result = .corrupt(stamp: initialStamp, identity: originalSnapshotIdentity)
      }
    } else {
      result = .corrupt(stamp: initialStamp, identity: originalSnapshotIdentity)
    }
    await stepHook?(.afterInspect(file))
    return result
  }

  @concurrent private static func prepareFold(
    old: Envelope, snapshotIdentity: TimelineViewportFile.ContentIdentity,
    viewportData: Data?, overlay: TimelineCacheOverlay, maximumEntryBytes: Int,
    file: URL, stepHook: (@Sendable (CleanupStep) async -> Void)?
  ) async throws -> FoldPreparation {
    let positioned = viewportAware(
      old.archive, snapshotIdentity: snapshotIdentity, viewportData: viewportData)
    let result: FoldPreparation
    if let archive = try overlay.apply(positioned, pageRevision: old.overlayRevision ?? 0) {
      if archive == old.archive {
        // Skip rewriting unmodified pages when an unrelated confirmation advances the overlay
        // revision; reads still evaluate the overlay against `old.overlayRevision`, and any
        // page whose archive actually changed (interaction, deletion, list, management, or
        // viewport fold) is rewritten with the current `overlay.revision`.
        result = .unchanged
      } else {
        var next = Envelope(
          formatVersion: old.formatVersion, storedAt: old.storedAt, archive: archive)
        next.overlayRevision = overlay.revision
        let data = try JSONEncoder().encode(next)
        result = data.count <= maximumEntryBytes ? .rewrite(data) : .oversized
      }
    } else {
      result = .remove
    }
    await stepHook?(.afterFold(file))
    return result
  }

  @concurrent private static func encodeOverlay(
    _ overlay: TimelineCacheOverlay, account: AccountID,
    stepHook: (@Sendable (CleanupStep) async -> Void)?
  ) async throws -> Data {
    try Task.checkCancellation()
    let data = try ConfirmedFactsStore.encodeOverlay(overlay)
    await stepHook?(.afterOverlayEncode(account))
    return data
  }

  private func acquireCleanupGate() async throws {
    if !cleanupState.inProgress {
      cleanupState.beginPass()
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
          cleanupState.beginPass()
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
    cleanupState.resetPassTracking()
    while !cleanupState.waiters.isEmpty {
      let next = cleanupState.waiters.removeFirst()
      if isClosed {
        next.continuation.resume(throwing: TimelineCacheError.superseded)
      } else {
        cleanupState.beginPass()
        next.continuation.resume(returning: ())
        return
      }
    }
    cleanupState.inProgress = false
  }

  /// Cleanup is explicitly scheduled, never a side effect of a read or freshness classification.
  /// Heavy per-file decoding, validation, overlay folding, and encoding run off-actor in bounded
  /// `@concurrent` tasks so concurrent reads and writes do not stall behind maintenance.
  public func cleanup(now: Date = Date(), force: Bool = false) async throws -> CacheCleanup {
    try await performCleanup(now: now, force: force, stepHook: nil)
  }

  var hasCleanupWaiters: Bool { !cleanupState.waiters.isEmpty }

  func cleanupForTesting(
    now: Date = Date(), force: Bool = false,
    stepHook: (@Sendable (CleanupStep) async -> Void)? = nil
  ) async throws -> CacheCleanup {
    try await performCleanup(now: now, force: force, stepHook: stepHook)
  }

  private func checkCleanupActive() throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try Task.checkCancellation()
  }

  private struct AccountVisit {
    let owner: AccountRef
    let removalEpoch: UInt64
  }

  private func isCurrent(_ visit: AccountVisit) -> Bool {
    let account = visit.owner.id
    invalidateRemovedInMemoryStateIfNeeded(for: account)
    return !cleanupState.wasAccountCleared(account)
      && (credentialAuthority?.removalEpoch(for: account) ?? 0) == visit.removalEpoch
      && (generations[account] ?? 0) == visit.owner.sessionGeneration
      && (credentialAuthority?.isSessionCurrent(account: visit.owner) ?? true)
  }

  private func persistOverlayForCleanup(
    visit: AccountVisit, stepHook: (@Sendable (CleanupStep) async -> Void)?
  ) async throws {
    let account = visit.owner.id
    for _ in 0..<4 {
      try checkCleanupActive()
      guard isCurrent(visit), confirmedFacts.overlay(for: account) != nil else { return }
      guard let prepared = try confirmedFacts.preparePersistOverlay(owner: visit.owner) else {
        return
      }
      let mutation = cleanupState.overlayMutationCount(for: account)
      let encoded = try await Self.encodeOverlay(
        prepared.overlay, account: account, stepHook: stepHook)
      try checkCleanupActive()
      guard isCurrent(visit) else { return }
      guard mutation == cleanupState.overlayMutationCount(for: account) else { continue }
      if try confirmedFacts.commitPreparedOverlay(prepared, encodedData: encoded) { return }
    }
    // Leave the cleanup interval open if foreground writes keep superseding compaction.
    throw TimelineCacheError.superseded
  }

  private func performCleanup(
    now: Date, force: Bool, stepHook: (@Sendable (CleanupStep) async -> Void)?
  ) async throws -> CacheCleanup {
    try checkCleanupActive()
    try await acquireCleanupGate()
    defer { releaseCleanupGate() }
    try checkCleanupActive()
    if !force, let lastCleanup, now >= lastCleanup,
      now.timeIntervalSince(lastCleanup) < policy.cleanupInterval
    {
      return CacheCleanup(removedFiles: 0, remainingBytes: 0, skipped: true)
    }
    try rejectSymlink(directory)
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path) else {
      lastCleanup = now
      return CacheCleanup(removedFiles: 0, remainingBytes: 0, skipped: false)
    }
    struct File {
      let url: URL
      let bytes: Int
      let storedAt: Date
      let partitionDigest: String
      let account: AccountID?
      let expectedIdentity: TimelineViewportFile.ContentIdentity?
      let expectedViewportBytes: Data?
    }
    enum FoldOutcome {
      case ready(FoldPreparation)
      case accountInvalidated
      case partitionReset
    }
    func withPartitionLock<Value>(partitionDigest: String, _ operation: () throws -> Value) throws
      -> Value
    {
      if let authority = credentialAuthority {
        return try authority.withPartitionPublishLock(partitionDigest: partitionDigest, operation)
      }
      return try withLocalPartitionPublishLock(partitionDigest: partitionDigest, operation)
    }
    /// Deletes a disposable cached snapshot and its sidecar viewport under the partition publish
    /// lock ONLY IF its on-disk identity (and optionally exact viewport bytes) still match what
    /// maintenance scanned. Does not require an active session generation so expired and
    /// over-budget pages of recovery-failed (`sessionGeneration == 0`) accounts are still evicted.
    func removeSnapshotIfUnchanged(
      _ url: URL, partitionDigest: String,
      expectedIdentity: TimelineViewportFile.ContentIdentity,
      expectedViewportBytes: Data?,
      checkViewport: Bool = true
    ) throws -> Bool {
      let maxBytes = policy.maximumEntryBytes
      let viewportURL = TimelineViewportFile.location(url)
      return try withPartitionLock(partitionDigest: partitionDigest) {
        guard FileManager.default.fileExists(atPath: url.path),
          (try? TimelineViewportFile.ContentIdentity(url, maximumBytes: maxBytes))
            == expectedIdentity
        else { return false }
        if checkViewport, Self.readBoundedViewportBytes(viewportURL) != expectedViewportBytes {
          return false
        }
        do {
          try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
          return false
        }
        try self.removeViewport(for: url)
        return true
      }
    }
    func removeCorruptSnapshotIfUnchanged(
      _ url: URL, partitionDigest: String, expectedStamp: SnapshotFileStamp,
      expectedIdentity: TimelineViewportFile.ContentIdentity?
    ) throws -> Bool {
      let maxBytes = policy.maximumEntryBytes
      return try withPartitionLock(partitionDigest: partitionDigest) {
        guard Self.fileStamp(url) == expectedStamp,
          expectedIdentity == nil
            || (try? TimelineViewportFile.ContentIdentity(url, maximumBytes: maxBytes))
              == expectedIdentity
        else { return false }
        do {
          try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
          return false
        }
        try self.removeViewport(for: url)
        return true
      }
    }
    var files: [File] = []
    var removed = 0
    var total = 0
    func pageName(_ url: URL) -> String {
      url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }
    func invalidateResidentPage(for url: URL, account: AccountID? = nil) {
      let target = pageName(url)
      forgetPages(for: account) { query in
        if let account, query.account != account { return false }
        return (try? location(query)).map { pageName($0) == target } ?? true
      }
      if let account {
        mentionIndexes.removeValue(forKey: account)
      } else {
        mentionIndexes.removeAll()
      }
    }
    /// Counts a kept snapshot (and its viewport) toward the budget; only an `expectedIdentity`
    /// makes it evictable.
    func keep(
      _ url: URL, bytes: Int? = nil, storedAt: Date, partitionDigest: String,
      account: AccountID? = nil,
      expectedIdentity: TimelineViewportFile.ContentIdentity? = nil,
      expectedViewportBytes: Data? = nil
    ) throws {
      let snapshotBytes = bytes ?? Self.actualRegularFileSize(url)
      guard snapshotBytes > 0 else { return }
      let combined = snapshotBytes + (try viewportBytes(for: url))
      files.append(
        File(
          url: url, bytes: combined, storedAt: storedAt, partitionDigest: partitionDigest,
          account: account, expectedIdentity: expectedIdentity,
          expectedViewportBytes: expectedViewportBytes))
      total += combined
    }

    let partitions = try await Self.listPartitions(in: directory)
    try checkCleanupActive()

    for partition in partitions {
      try checkCleanupActive()
      try rejectSymlink(partition)
      let partitionDigest = partition.lastPathComponent
      let entries = try await Self.listPartitionEntries(in: partition)
      try checkCleanupActive()
      var accounts: [AccountID: AccountVisit] = [:]

      for file in entries {
        try checkCleanupActive()
        if file.pathExtension == "viewport",
          Self.isDigest(file.deletingPathExtension().lastPathComponent)
        {
          let snapshotPath = file.deletingPathExtension().appendingPathExtension("snapshot").path
          try withPartitionLock(partitionDigest: partitionDigest) {
            guard FileManager.default.fileExists(atPath: file.path),
              !FileManager.default.fileExists(atPath: snapshotPath)
            else { return }
            try self.rejectSymlink(file)
            do {
              try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile {}
          }
          continue
        }
        guard file.pathExtension == "snapshot",
          Self.isDigest(file.deletingPathExtension().lastPathComponent)
        else { continue }

        let inspection = try await Self.inspectSnapshot(
          file: file, partitionDigest: partitionDigest, now: now, retention: policy.retention,
          maximumEntryBytes: policy.maximumEntryBytes, expectedFormatVersion: Self.formatVersion,
          names: names, stepHook: stepHook)
        try checkCleanupActive()

        switch inspection {
        case .missing:
          continue
        case .changedWhileSampling:
          try keep(file, storedAt: now, partitionDigest: partitionDigest)
          continue
        case .expiredOrInvalid(let account, let storedAt, let originalSnapshotIdentity):
          if cleanupState.wasAccountCleared(account) { continue }
          if try removeSnapshotIfUnchanged(
            file, partitionDigest: partitionDigest, expectedIdentity: originalSnapshotIdentity,
            expectedViewportBytes: nil, checkViewport: false)
          {
            removed += 1
            invalidateResidentPage(for: file, account: account)
          } else {
            try keep(file, storedAt: storedAt, partitionDigest: partitionDigest, account: account)
          }
          continue
        case .corrupt(let initialStamp, let originalSnapshotIdentity):
          // Corrupt, oversized, or cross-partition snapshot: verify inode/size/mtime and delete
          // atomically inside the partition publish lock so a concurrent replacement is never
          // deleted outside the lock.
          if try removeCorruptSnapshotIfUnchanged(
            file, partitionDigest: partitionDigest, expectedStamp: initialStamp,
            expectedIdentity: originalSnapshotIdentity)
          {
            removed += 1
            invalidateResidentPage(for: file)
          } else {
            try keep(file, storedAt: now, partitionDigest: partitionDigest)
          }
          continue
        case .valid(
          let old, let bytes, let originalSnapshotIdentity, let originalViewportBytes):
          let account = old.archive.query.account
          if cleanupState.wasAccountCleared(account) { continue }
          let owner = AccountRef(id: account, sessionGeneration: generations[account] ?? 0)
          if let authority = credentialAuthority, !authority.isSessionCurrent(account: owner) {
            // Recovery-failed (`sessionGeneration == 0`) or inactive accounts must not fold
            // overlays onto disk, but their disposable snapshots remain eligible for byte-budget
            // eviction so they never squeeze out healthy accounts' offline caches.
            try keep(
              file, storedAt: old.storedAt, partitionDigest: partitionDigest, account: account,
              expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes)
            continue
          }
          invalidateRemovedInMemoryStateIfNeeded(for: account)
          if cleanupState.wasAccountCleared(account) { continue }
          let visit = AccountVisit(
            owner: owner, removalEpoch: credentialAuthority?.removalEpoch(for: account) ?? 0)
          var foldOutcome: FoldOutcome?
          for _ in 0..<3 {
            try checkCleanupActive()
            guard isCurrent(visit) else {
              foldOutcome = .accountInvalidated
              break
            }
            let didReset: Bool
            do {
              didReset = try await ensureConfirmedFactsAsync(
                owner: owner, persistBase: true, pollDisk: true, abortOnInvalidation: true)
            } catch TimelineCacheError.superseded {
              try checkCleanupActive()
              foldOutcome = .accountInvalidated
              break
            }
            try checkCleanupActive()
            if didReset {
              accounts.removeValue(forKey: account)
              foldOutcome = .partitionReset
              break
            }
            guard isCurrent(visit) else {
              foldOutcome = .accountInvalidated
              break
            }
            if accounts[account] == nil {
              accounts[account] = visit
            }
            guard let overlaySnapshot = confirmedFacts.overlay(for: account) else {
              foldOutcome = .accountInvalidated
              break
            }
            let overlayMutationCount = cleanupState.overlayMutationCount(for: account)
            let overlayRevision = overlaySnapshot.revision
            let prepared = try await Self.prepareFold(
              old: old, snapshotIdentity: originalSnapshotIdentity,
              viewportData: originalViewportBytes, overlay: overlaySnapshot,
              maximumEntryBytes: policy.maximumEntryBytes, file: file, stepHook: stepHook)
            try checkCleanupActive()
            guard isCurrent(visit) else {
              foldOutcome = .accountInvalidated
              break
            }
            if cleanupState.overlayMutationCount(for: account) != overlayMutationCount
              || confirmedFacts.overlay(for: account)?.revision != overlayRevision
            {
              continue
            }
            foldOutcome = .ready(prepared)
            break
          }

          guard let foldOutcome else {
            // Overlay kept mutating concurrently; leave the snapshot intact and non-evictable.
            try keep(
              file, storedAt: old.storedAt, partitionDigest: partitionDigest, account: account)
            continue
          }
          switch foldOutcome {
          case .partitionReset:
            continue
          case .accountInvalidated:
            accounts.removeValue(forKey: account)
            if !cleanupState.wasAccountCleared(account) {
              try keep(
                file, storedAt: old.storedAt, partitionDigest: partitionDigest, account: account)
            }
            continue
          case .ready(.unchanged):
            try keep(
              file, bytes: bytes, storedAt: old.storedAt, partitionDigest: partitionDigest,
              account: account, expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes)
          case .ready(.remove), .ready(.oversized):
            if try removeSnapshotIfUnchanged(
              file, partitionDigest: partitionDigest, expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes, checkViewport: false)
            {
              removed += 1
              invalidateResidentPage(for: file, account: account)
            } else {
              try keep(
                file, storedAt: old.storedAt, partitionDigest: partitionDigest, account: account)
            }
          case .ready(.rewrite(let data)):
            let maxBytes = policy.maximumEntryBytes
            let viewportPath = TimelineViewportFile.location(file)
            let publishedFold = Mutex(false)
            do {
              try writer.write(
                data, to: file, durable: false, createDirectoryIfMissing: false,
                stagingDirectory: directory,
                publishGate: { publish in
                  try self.withPublishLock(owner: owner) {
                    guard FileManager.default.fileExists(atPath: file.path),
                      (try? TimelineViewportFile.ContentIdentity(file, maximumBytes: maxBytes))
                        == originalSnapshotIdentity,
                      Self.readBoundedViewportBytes(viewportPath) == originalViewportBytes
                    else { return }
                    try publish()
                    try? self.removeViewport(for: file)
                    publishedFold.withLock { $0 = true }
                  }
                })
            } catch TimelineCacheError.superseded {
              // Newer session superseded this maintenance pass; leave newer snapshot intact.
            }
            if publishedFold.withLock({ $0 }) {
              invalidateResidentPage(for: file, account: account)
              try keep(
                file, bytes: data.count, storedAt: old.storedAt, partitionDigest: partitionDigest,
                account: account,
                expectedIdentity: try? TimelineViewportFile.ContentIdentity(
                  file, maximumBytes: policy.maximumEntryBytes))
            } else {
              // Skipped because the snapshot or viewport changed or the session was superseded;
              // never evict the newer replacement.
              try keep(
                file, storedAt: old.storedAt, partitionDigest: partitionDigest, account: account)
            }
          }
        }
      }

      for (account, visit) in accounts {
        try checkCleanupActive()
        guard isCurrent(visit), confirmedFacts.overlay(for: account) != nil else { continue }
        do {
          try await persistOverlayForCleanup(visit: visit, stepHook: stepHook)
        } catch TimelineCacheError.superseded {
          try checkCleanupActive()
          if isCurrent(visit) { throw TimelineCacheError.superseded }
          continue
        }
      }
      total +=
        (try? withPartitionLock(partitionDigest: partitionDigest) {
          try self.confirmedFacts.overlayBytes(in: partition)
        }) ?? 0
    }

    if total > policy.byteCapacity {
      files.sort { lhs, rhs in
        lhs.storedAt == rhs.storedAt ? lhs.url.path < rhs.url.path : lhs.storedAt < rhs.storedAt
      }
    }
    for file in files {
      guard total > policy.byteCapacity else { break }
      try checkCleanupActive()
      guard let expectedIdentity = file.expectedIdentity else { continue }
      if try removeSnapshotIfUnchanged(
        file.url, partitionDigest: file.partitionDigest, expectedIdentity: expectedIdentity,
        expectedViewportBytes: file.expectedViewportBytes)
      {
        total -= file.bytes
        removed += 1
        invalidateResidentPage(for: file.url, account: file.account)
      } else {
        let liveSnapBytes = Self.actualRegularFileSize(file.url)
        let liveVpBytes = liveSnapBytes > 0 ? ((try? viewportBytes(for: file.url)) ?? 0) : 0
        total = max(0, total - file.bytes + liveSnapBytes + liveVpBytes)
      }
      await Task.yield()
    }
    try checkCleanupActive()
    lastCleanup = now
    return CacheCleanup(removedFiles: removed, remainingBytes: total, skipped: false)
  }
}

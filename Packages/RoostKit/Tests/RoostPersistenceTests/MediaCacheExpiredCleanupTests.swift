import Foundation
import RoostIdentity
import SwiftData
import Testing

@testable import RoostMedia
@testable import RoostPersistence

private enum ExpiredCleanupFixtureError: Error { case commitFailed }

struct MediaCacheExpiredCleanupTests {
  private let base = Date(timeIntervalSince1970: 100_000)

  private func key(_ value: String, scope: MediaCacheScope = .publicResource) -> MediaByteKey {
    MediaByteKey(scope: scope, resource: "expired-fixture:" + value, variant: "original")
  }

  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  private func policy(
    retention: TimeInterval = 100, capacity: Int = 256 * 1_024, entries: Int = 1_000,
    maximumEntryBytes: Int = 4_096
  ) -> MediaCachePolicy {
    MediaCachePolicy(
      readFreshness: 10, retention: retention, cleanupInterval: 50, orphanGrace: 10,
      byteCapacity: capacity, maximumEntryBytes: maximumEntryBytes, maximumEntries: entries)
  }

  private func fixedBytes(_ size: Int, tag: Int) -> Data {
    var bytes = Data(repeating: UInt8(tag % 251), count: size)
    var value = UInt64(bitPattern: Int64(tag))
    for offset in 0..<min(size, 8) {
      bytes[offset] = UInt8(truncatingIfNeeded: value)
      value >>= 8
    }
    return bytes
  }

  private func insertEntries(
    in container: ModelContainer, _ body: (ModelContext) -> Void
  ) throws {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    body(context)
    try context.save()
  }

  @Test func warmExpiredCleanupAvoidsFullScanAndPreservesCutoffSharedBlobsAndAccounts()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 500)
    let cleanupTime = base.addingTimeInterval(200)
    let boundaryTime = cleanupTime.addingTimeInterval(-cachePolicy.retention)
    let freshTime = cleanupTime.addingTimeInterval(-10)

    let database = try await PersistenceActor.open(url: url)
    let oldCache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { base })
    let boundaryCache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { boundaryTime })
    let freshCache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { freshTime })

    let accountA = AccountRef(id: AccountID(userID: "acct-a"), sessionGeneration: 1)
    let accountB = AccountRef(id: AccountID(userID: "acct-b"), sessionGeneration: 1)

    let sharedPayload = fixedBytes(24, tag: 1_001)
    let crossAccountPayload = fixedBytes(20, tag: 1_002)
    let boundaryPayload = fixedBytes(18, tag: 1_003)

    // Expired entries: 12 unique public blobs + 1 shared public + 1 account-A copy.
    var expiredPayloads: [Data] = []
    for index in 0..<12 {
      let payload = fixedBytes(16, tag: 1_100 + index)
      expiredPayloads.append(payload)
      try await oldCache.store(payload, for: key("expired-\(index)"))
    }
    try await oldCache.store(sharedPayload, for: key("shared-expired"))
    let acctAKey = key("cross-acct", scope: .account(accountA.id))
    try await oldCache.store(crossAccountPayload, for: acctAKey, owner: accountA)

    // Exact retention boundary must be kept (strict `>` cutoff).
    try await boundaryCache.store(boundaryPayload, for: key("exact-boundary"))

    // Retained entries: shared public survivor + account-B copy of same bytes + fresh entry.
    let freshPayload = fixedBytes(16, tag: 1_200)
    try await freshCache.store(sharedPayload, for: key("shared-retained"))
    let acctBKey = key("cross-acct", scope: .account(accountB.id))
    try await freshCache.store(crossAccountPayload, for: acctBKey, owner: accountB)
    try await freshCache.store(freshPayload, for: key("fresh"))

    // Plant an old orphan blob beyond orphanGrace.
    let files = MediaCacheFiles(root: root)
    let orphanPath = try files.location(
      namespace: key("fresh").namespaceDigest,
      blob: MediaCacheFiles.digest(Data("old-orphan".utf8)))
    try Data("old-orphan".utf8).write(to: orphanPath)
    try FileManager.default.setAttributes(
      [.modificationDate: base], ofItemAtPath: orphanPath.path)

    let worker = await database.mediaWorker()
    let scansBefore = await worker.fullMediaScans
    let commitsBefore = await worker.mediaCommits

    let cleaner = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { cleanupTime })
    let result = try await cleaner.cleanup()

    let expectedBytes =
      sharedPayload.count + crossAccountPayload.count + boundaryPayload.count + freshPayload.count
    #expect(
      result
        == MediaCacheCleanup(
          removedEntries: 14, removedOrphans: 1, indexedBytes: expectedBytes, skipped: false))
    #expect(await worker.fullMediaScans == scansBefore)
    #expect(await worker.mediaCommits == commitsBefore + 1)

    let manager = FileManager.default
    #expect(!manager.fileExists(atPath: orphanPath.path))
    for index in 0..<12 {
      let path = try files.location(
        namespace: key("expired-\(index)").namespaceDigest,
        blob: MediaCacheFiles.digest(expiredPayloads[index]))
      #expect(!manager.fileExists(atPath: path.path))
    }
    let acctAPath = try files.location(
      namespace: acctAKey.namespaceDigest, blob: MediaCacheFiles.digest(crossAccountPayload))
    let acctBPath = try files.location(
      namespace: acctBKey.namespaceDigest, blob: MediaCacheFiles.digest(crossAccountPayload))
    let sharedPath = try files.location(
      namespace: key("shared-retained").namespaceDigest, blob: MediaCacheFiles.digest(sharedPayload)
    )
    #expect(!manager.fileExists(atPath: acctAPath.path))
    #expect(manager.fileExists(atPath: acctBPath.path))
    #expect(manager.fileExists(atPath: sharedPath.path))

    // Forced cleanup still runs a full audit even inside cleanupInterval.
    let forced = try await cleaner.cleanup(force: true)
    #expect(forced.removedEntries == 0 && forced.indexedBytes == expectedBytes && !forced.skipped)
    #expect(await worker.fullMediaScans == scansBefore + 1)

    // Verify survivors after reopening SQLite.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { cleanupTime })
    #expect(try await reopened.load(key("expired-0")) == nil)
    #expect(try await reopened.load(key("shared-expired")) == nil)
    #expect(try await reopened.load(acctAKey, owner: accountA) == nil)
    #expect(try await reopened.load(key("exact-boundary"))?.data == boundaryPayload)
    #expect(try await reopened.load(key("shared-retained"))?.data == sharedPayload)
    #expect(try await reopened.load(acctBKey, owner: accountB)?.data == crossAccountPayload)
    #expect(try await reopened.load(key("fresh"))?.data == freshPayload)
  }

  #if DEBUG
    @Test func coldExpiredCleanupInterleavesLoadsAndDiscardsStaleScanOnConcurrentRewrite()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 500)
      let cleanupTime = base.addingTimeInterval(200)
      let freshTime = cleanupTime.addingTimeInterval(-10)
      let files = MediaCacheFiles(root: root)
      let namespace = key("seed").namespaceDigest

      let expiredPayload = fixedBytes(16, tag: 2_001)
      let expiredHash = MediaCacheFiles.digest(expiredPayload)
      let retainedPayload = fixedBytes(16, tag: 2_002)
      let retainedHash = MediaCacheFiles.digest(retainedPayload)
      try files.write(expiredPayload, namespace: namespace, blob: expiredHash)
      try files.write(retainedPayload, namespace: namespace, blob: retainedHash)

      let seedDB = try await PersistenceActor.open(url: url)
      try insertEntries(in: seedDB.modelContainer) { context in
        for index in 0..<40 {
          context.insert(
            MediaCacheEntry(
              key: key("cold-exp-\(index)").digest, namespace: namespace, blob: expiredHash,
              byteCount: Int64(expiredPayload.count), storedAt: base,
              expiresAt: base.addingTimeInterval(60), accessOrder: Int64(index + 1)))
        }
        for index in 0..<240 {
          context.insert(
            MediaCacheEntry(
              key: key("cold-keep-\(index)").digest, namespace: namespace, blob: retainedHash,
              byteCount: Int64(retainedPayload.count), storedAt: freshTime,
              expiresAt: freshTime.addingTimeInterval(60), accessOrder: Int64(100 + index)))
        }
      }

      // 1. Cold cleanup yields during chunked scan so a concurrent load runs without waiting.
      let db1 = try await PersistenceActor.open(url: url)
      let cache1 = try MediaDiskCache(
        persistence: db1, root: root, policy: cachePolicy, clock: { cleanupTime })
      let worker1 = await db1.mediaWorker()
      let gate1 = MediaCacheWorkGate()
      defer { Task { await gate1.release() } }
      await worker1.setMediaBudgetTestHooks(beforeScanYield: { await gate1.pauseOnFirstYield() })

      let cleanupTask1 = Task { try await cache1.cleanup() }
      await gate1.waitUntilEntered()
      #expect(await worker1.mediaBudget == nil)
      #expect(await worker1.fullMediaScans == 0)
      #expect(try await cache1.load(key("cold-keep-239"))?.data == retainedPayload)
      #expect(await worker1.pendingMediaTouchCount == 1)

      await worker1.setMediaBudgetTestHooks()
      await gate1.release()
      let result1 = try await cleanupTask1.value
      #expect(result1.removedEntries == 40)
      #expect(result1.indexedBytes == retainedPayload.count)
      #expect(!result1.skipped)
      #expect(await worker1.fullMediaScans == 1)
      #expect(await worker1.mediaCommits == 1)
      #expect(await worker1.pendingMediaTouchCount == 0)
      #expect(try await cache1.load(key("cold-exp-0")) == nil)

      // 2. Concurrent rewrite during cold scan invalidates the stale scan and preserves the key.
      let url2 = root.appendingPathComponent("db2.store")
      let seedDB2 = try await PersistenceActor.open(url: url2)
      try files.write(expiredPayload, namespace: namespace, blob: expiredHash)
      try insertEntries(in: seedDB2.modelContainer) { context in
        for index in 0..<40 {
          context.insert(
            MediaCacheEntry(
              key: key("rewrite-exp-\(index)").digest, namespace: namespace, blob: expiredHash,
              byteCount: Int64(expiredPayload.count), storedAt: base,
              expiresAt: base.addingTimeInterval(60), accessOrder: Int64(index + 1)))
        }
        for index in 0..<240 {
          context.insert(
            MediaCacheEntry(
              key: key("rewrite-keep-\(index)").digest, namespace: namespace, blob: retainedHash,
              byteCount: Int64(retainedPayload.count), storedAt: freshTime,
              expiresAt: freshTime.addingTimeInterval(60), accessOrder: Int64(100 + index)))
        }
      }

      let db2 = try await PersistenceActor.open(url: url2)
      let cache2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { cleanupTime })
      let worker2 = await db2.mediaWorker()
      let gate2 = MediaCacheWorkGate()
      defer { Task { await gate2.release() } }
      await worker2.setMediaBudgetTestHooks(beforeScanYield: { await gate2.pauseOnFirstYield() })

      let cleanupTask2 = Task { try await cache2.cleanup() }
      await gate2.waitUntilEntered()
      await worker2.setMediaBudgetTestHooks()

      let rewrittenKey = key("rewrite-exp-0")
      let rewrittenPayload = fixedBytes(24, tag: 2_099)
      try await cache2.store(rewrittenPayload, for: rewrittenKey)
      await gate2.release()

      let result2 = try await cleanupTask2.value
      #expect(result2.removedEntries == 39)
      #expect(result2.indexedBytes == retainedPayload.count + rewrittenPayload.count)
      #expect(await worker2.fullMediaScans == 1)
      #expect(try await cache2.load(rewrittenKey)?.data == rewrittenPayload)
      #expect(try await cache2.load(key("rewrite-exp-1")) == nil)
    }

    @Test func largeWarmExpiredCleanupYieldsAcrossChunksInterleavesLoadsAndProtectsRewrittenKey()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 1_000)
      let cleanupTime = base.addingTimeInterval(200)
      let freshTime = cleanupTime.addingTimeInterval(-10)
      let files = MediaCacheFiles(root: root)
      let namespace = key("seed").namespaceDigest

      let expiredCount = 300
      let retainedCount = 8
      let sharedExpired = fixedBytes(16, tag: 3_001)
      let sharedExpiredHash = MediaCacheFiles.digest(sharedExpired)
      let sharedRetained = fixedBytes(20, tag: 3_002)
      let sharedRetainedHash = MediaCacheFiles.digest(sharedRetained)
      try files.write(sharedExpired, namespace: namespace, blob: sharedExpiredHash)
      try files.write(sharedRetained, namespace: namespace, blob: sharedRetainedHash)

      let database = try await PersistenceActor.open(url: url)
      try insertEntries(in: database.modelContainer) { context in
        for index in 0..<expiredCount {
          context.insert(
            MediaCacheEntry(
              key: key("bulk-exp-\(index)").digest, namespace: namespace, blob: sharedExpiredHash,
              byteCount: Int64(sharedExpired.count), storedAt: base,
              expiresAt: base.addingTimeInterval(60), accessOrder: Int64(index + 1)))
        }
        for index in 0..<retainedCount {
          context.insert(
            MediaCacheEntry(
              key: key("bulk-keep-\(index)").digest, namespace: namespace, blob: sharedRetainedHash,
              byteCount: Int64(sharedRetained.count), storedAt: freshTime,
              expiresAt: freshTime.addingTimeInterval(60), accessOrder: Int64(1_000 + index)))
        }
      }

      // Warm the budget with one normal store before running warm cleanup.
      let warmer = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { freshTime })
      let warmPayload = fixedBytes(24, tag: 3_003)
      try await warmer.store(warmPayload, for: key("warm-extra"))

      let worker = await database.mediaWorker()
      let scansBefore = await worker.fullMediaScans
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaCleanupTestHooks(beforeYield: { await gate.pauseOnFirstYield() })

      let cleaner = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { cleanupTime })
      let cleanupTask = Task { try await cleaner.cleanup() }
      await gate.waitUntilEntered()

      // While paused between chunks, a hit on a retained key and a rewrite of a later expired key
      // both run immediately without waiting for the remaining expired chunks.
      #expect(try await cleaner.load(key("bulk-keep-0"))?.data == sharedRetained)
      let rewrittenKey = key("bulk-exp-\(expiredCount - 1)")
      let rewrittenPayload = fixedBytes(32, tag: 3_004)
      try await cleaner.store(rewrittenPayload, for: rewrittenKey)

      await worker.setMediaCleanupTestHooks()
      await gate.release()
      let result = try await cleanupTask.value

      let expectedBytes = sharedRetained.count + warmPayload.count + rewrittenPayload.count
      #expect(result.removedEntries == expiredCount - 1)
      #expect(result.indexedBytes == expectedBytes)
      #expect(!result.skipped)
      #expect(await worker.fullMediaScans == scansBefore)

      let reopened = try MediaDiskCache(
        persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
        clock: { cleanupTime })
      #expect(try await reopened.load(rewrittenKey)?.data == rewrittenPayload)
      #expect(try await reopened.load(key("bulk-exp-0")) == nil)
      #expect(try await reopened.load(key("bulk-keep-0"))?.data == sharedRetained)
      #expect(try await reopened.load(key("warm-extra"))?.data == warmPayload)
    }

    @Test func chunkedFileRemovalDoesNotDeleteBlobReReferencedDuringYield() async throws {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 500)
      let cleanupTime = base.addingTimeInterval(200)
      let files = MediaCacheFiles(root: root)

      let database = try await PersistenceActor.open(url: url)
      let oldCache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { base })
      let expiredCount = 80
      var payloads: [Data] = []
      payloads.reserveCapacity(expiredCount)
      for index in 0..<expiredCount {
        let payload = fixedBytes(16, tag: 4_000 + index)
        payloads.append(payload)
        try await oldCache.store(payload, for: key("file-exp-\(index)"))
      }

      let worker = await database.mediaWorker()
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaCleanupTestHooks(beforeYield: { await gate.pauseOnFirstYield() })

      let cleaner = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { cleanupTime })
      let cleanupTask = Task { try await cleaner.cleanup() }
      await gate.waitUntilEntered()

      // Re-reference blob 79 after the first batch and before its own deletion.
      let rebornKey = key("reborn-key")
      let rebornPayload = payloads[expiredCount - 1]
      try await cleaner.store(rebornPayload, for: rebornKey)

      await worker.setMediaCleanupTestHooks()
      await gate.release()
      let result = try await cleanupTask.value
      #expect(result.removedEntries == expiredCount)
      #expect(!result.skipped)

      let rebornPath = try files.location(
        namespace: rebornKey.namespaceDigest, blob: MediaCacheFiles.digest(rebornPayload))
      let deletedPath = try files.location(
        namespace: key("file-exp-0").namespaceDigest, blob: MediaCacheFiles.digest(payloads[0]))
      #expect(FileManager.default.fileExists(atPath: rebornPath.path))
      #expect(!FileManager.default.fileExists(atPath: deletedPath.path))
      #expect(try await cleaner.load(rebornKey)?.data == rebornPayload)
    }

    @Test func expiredCleanupRollbackAndCancellationPreserveConsistencyAndRecovery() async throws {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 1_000)
      let cleanupTime = base.addingTimeInterval(200)
      let freshTime = cleanupTime.addingTimeInterval(-10)
      let files = MediaCacheFiles(root: root)

      let database = try await PersistenceActor.open(url: url)
      let oldCache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { base })
      let freshCache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { freshTime })

      var expiredPayloads: [Data] = []
      for index in 0..<10 {
        let payload = fixedBytes(16, tag: 5_000 + index)
        expiredPayloads.append(payload)
        try await oldCache.store(payload, for: key("rb-exp-\(index)"))
      }
      let keepPayload = fixedBytes(16, tag: 5_099)
      try await freshCache.store(keepPayload, for: key("rb-keep"))
      #expect(try await freshCache.load(key("rb-keep"))?.data == keepPayload)

      // 1. Failing commit rolls back deletes, preserves files, and leaves lastCleanup unset.
      let worker = await database.mediaWorker()
      await worker.setMediaCleanupTestHooks(beforeCommit: {
        throw ExpiredCleanupFixtureError.commitFailed
      })
      let cleaner = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { cleanupTime })
      await #expect(throws: ExpiredCleanupFixtureError.self) {
        _ = try await cleaner.cleanup()
      }
      await worker.setMediaCleanupTestHooks()
      #expect(await worker.mediaBudget == nil)
      #expect(await worker.pendingMediaTouchCount == 0)
      for index in 0..<10 {
        #expect(try await cleaner.load(key("rb-exp-\(index)"))?.data == expiredPayloads[index])
        let path = try files.location(
          namespace: key("rb-exp-\(index)").namespaceDigest,
          blob: MediaCacheFiles.digest(expiredPayloads[index]))
        #expect(FileManager.default.fileExists(atPath: path.path))
      }

      let recovered = try await cleaner.cleanup()
      #expect(recovered.removedEntries == 10 && recovered.indexedBytes == keepPayload.count)
      #expect(!recovered.skipped)

      // 2. Cancelling mid-way leaves lastCleanup unset so the next pass finishes remaining rows.
      let url2 = root.appendingPathComponent("db2.store")
      let db2 = try await PersistenceActor.open(url: url2)
      let namespace = key("cancel").namespaceDigest
      let sharedExpired = fixedBytes(16, tag: 5_200)
      let sharedHash = MediaCacheFiles.digest(sharedExpired)
      try files.write(sharedExpired, namespace: namespace, blob: sharedHash)
      try insertEntries(in: db2.modelContainer) { context in
        for index in 0..<300 {
          context.insert(
            MediaCacheEntry(
              key: key("cancel-exp-\(index)").digest, namespace: namespace, blob: sharedHash,
              byteCount: Int64(sharedExpired.count), storedAt: base,
              expiresAt: base.addingTimeInterval(60), accessOrder: Int64(index + 1)))
        }
      }
      let warmer2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { freshTime })
      try await warmer2.store(keepPayload, for: key("cancel-keep"))

      let worker2 = await db2.mediaWorker()
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker2.setMediaCleanupTestHooks(beforeYield: { await gate.pauseOnFirstYield() })

      let cleaner2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { cleanupTime })
      let cancelledTask = Task { try await cleaner2.cleanup() }
      await gate.waitUntilEntered()
      cancelledTask.cancel()
      await worker2.setMediaCleanupTestHooks()
      await gate.release()
      await #expect(throws: CancellationError.self) { _ = try await cancelledTask.value }

      let finished = try await cleaner2.cleanup()
      #expect(!finished.skipped)
      #expect(finished.removedEntries == 300 - 96)
      #expect(finished.indexedBytes == keepPayload.count)
      #expect(try await cleaner2.load(key("cancel-keep"))?.data == keepPayload)
    }
  #endif

  @Test func corruptRowsAndOverCapacityFallbackStillAuditAndPruneSurvivors() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let initialPolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 100)
    let cleanupTime = base.addingTimeInterval(200)
    let freshTime = cleanupTime.addingTimeInterval(-10)

    let database = try await PersistenceActor.open(url: url)
    let oldCache = try MediaDiskCache(
      persistence: database, root: root, policy: initialPolicy, clock: { base })
    let freshCache = try MediaDiskCache(
      persistence: database, root: root, policy: initialPolicy, clock: { freshTime })

    try await oldCache.store(fixedBytes(16, tag: 6_001), for: key("exp-1"))
    let keepA = fixedBytes(16, tag: 6_002)
    let keepB = fixedBytes(16, tag: 6_003)
    let keepC = fixedBytes(16, tag: 6_004)
    try await freshCache.store(keepA, for: key("keep-a"))
    try await freshCache.store(keepB, for: key("keep-b"))
    try await freshCache.store(keepC, for: key("keep-c"))

    // 1. Corrupt row injected alongside an expired row breaks warm reuse and runs full audit.
    try insertEntries(in: database.modelContainer) { context in
      context.insert(
        MediaCacheEntry(
          key: "corrupt-key", namespace: key("keep-a").namespaceDigest, blob: "corrupt-blob",
          byteCount: -1, storedAt: freshTime, expiresAt: freshTime, accessOrder: 0))
    }
    let worker = await database.mediaWorker()
    let scansBefore = await worker.fullMediaScans
    let cleaner = try MediaDiskCache(
      persistence: database, root: root, policy: initialPolicy, clock: { cleanupTime })
    let corruptResult = try await cleaner.cleanup()
    #expect(corruptResult.removedEntries == 2)
    #expect(corruptResult.indexedBytes == 48)
    #expect(await worker.fullMediaScans == scansBefore + 1)

    // 2. Tighter capacity with expired rows prunes oldest survivors down to the new byte budget.
    try await oldCache.store(fixedBytes(16, tag: 6_005), for: key("exp-2"))
    let tighterPolicy = policy(retention: 100, capacity: 32, entries: 100)
    let tighterCleaner = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: tighterPolicy,
      clock: { cleanupTime.addingTimeInterval(60) })
    let prunedResult = try await tighterCleaner.cleanup()
    #expect(prunedResult.removedEntries == 2)
    #expect(prunedResult.indexedBytes == 32)
    #expect(try await tighterCleaner.load(key("exp-2")) == nil)
    #expect(try await tighterCleaner.load(key("keep-a")) == nil)
    #expect(try await tighterCleaner.load(key("keep-b"))?.data == keepB)
    #expect(try await tighterCleaner.load(key("keep-c"))?.data == keepC)
  }

  private func plantOrphanBlob(
    _ payload: Data, namespace: String, files: MediaCacheFiles, modifiedAt: Date
  ) throws -> URL {
    let path = try files.location(namespace: namespace, blob: MediaCacheFiles.digest(payload))
    try FileManager.default.createDirectory(
      at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try payload.write(to: path)
    try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: path.path)
    return path
  }

  #if DEBUG
    @Test func asyncSweepInterleavesLoadsAndReverifiesReferencesAndFilesystemBoundaries()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 500)
      let cleanupTime = base.addingTimeInterval(200)
      let freshTime = cleanupTime.addingTimeInterval(-10)
      let files = MediaCacheFiles(root: root)

      let database = try await PersistenceActor.open(url: url)
      let freshCache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { freshTime })
      let keepKey = key("sweep-keep")
      let rewriteKey = key("sweep-rewrite")
      let keepPayload = fixedBytes(16, tag: 7_001)
      let initialRewritePayload = fixedBytes(16, tag: 7_002)
      try await freshCache.store(keepPayload, for: keepKey)
      try await freshCache.store(initialRewritePayload, for: rewriteKey)

      let namespace = keepKey.namespaceDigest
      let orphanAPayload = fixedBytes(24, tag: 7_101)
      let orphanAPath = try plantOrphanBlob(
        orphanAPayload, namespace: namespace, files: files, modifiedAt: base)
      let orphanBPath = try plantOrphanBlob(
        fixedBytes(16, tag: 7_102), namespace: namespace, files: files, modifiedAt: base)
      let orphanCPath = try plantOrphanBlob(
        fixedBytes(16, tag: 7_103), namespace: namespace, files: files, modifiedAt: base)
      let orphanDPath = try plantOrphanBlob(
        fixedBytes(16, tag: 7_104), namespace: namespace, files: files, modifiedAt: base)
      let orphanEPath = try plantOrphanBlob(
        fixedBytes(16, tag: 7_105), namespace: namespace, files: files, modifiedAt: base)

      let outsideFile = root.appendingPathComponent("sweep-outside-target")
      try Data("outside-keep".utf8).write(to: outsideFile)

      let worker = await database.mediaWorker()
      let scansBefore = await worker.fullMediaScans
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaCleanupTestHooks(duringSweepScan: { await gate.pauseOnFirstYield() })

      let cleaner = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { cleanupTime })
      let cleanupTask = Task { try await cleaner.cleanup() }
      await gate.waitUntilEntered()

      // Interleaved read runs while sweep is suspended off the media actor.
      #expect(try await cleaner.load(keepKey)?.data == keepPayload)

      // Same-key rewrite adopts orphanA (keeping its old mtime); serial re-check must keep it.
      try await cleaner.store(orphanAPayload, for: rewriteKey)

      // Mutate filesystem boundaries for B (symlink), C (within grace), and D (file -> directory).
      try FileManager.default.removeItem(at: orphanBPath)
      try FileManager.default.createSymbolicLink(at: orphanBPath, withDestinationURL: outsideFile)
      try FileManager.default.setAttributes(
        [.modificationDate: cleanupTime.addingTimeInterval(-5)], ofItemAtPath: orphanCPath.path)
      try FileManager.default.removeItem(at: orphanDPath)
      try FileManager.default.createDirectory(at: orphanDPath, withIntermediateDirectories: true)
      try FileManager.default.setAttributes(
        [.modificationDate: base], ofItemAtPath: orphanDPath.path)

      await worker.setMediaCleanupTestHooks()
      await gate.release()

      let result = try await cleanupTask.value
      #expect(
        result
          == MediaCacheCleanup(
            removedEntries: 0, removedOrphans: 1,
            indexedBytes: keepPayload.count + initialRewritePayload.count, skipped: false))
      #expect(await worker.fullMediaScans == scansBefore)
      #expect(await worker.mediaBudget?.bytes == Int64(keepPayload.count + orphanAPayload.count))
      #expect(FileManager.default.fileExists(atPath: orphanAPath.path))
      #expect((try? FileManager.default.attributesOfItem(atPath: orphanBPath.path)) != nil)
      #expect(FileManager.default.fileExists(atPath: outsideFile.path))
      #expect(FileManager.default.fileExists(atPath: orphanCPath.path))
      #expect(FileManager.default.fileExists(atPath: orphanDPath.path))
      #expect(!FileManager.default.fileExists(atPath: orphanEPath.path))
      #expect(try await cleaner.load(rewriteKey)?.data == orphanAPayload)

      let reopened = try MediaDiskCache(
        persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
        clock: { cleanupTime })
      #expect(try await reopened.load(keepKey)?.data == keepPayload)
      #expect(try await reopened.load(rewriteKey)?.data == orphanAPayload)
    }

    @Test func asyncSweepHandlesInvalidationMissingDirectoryCancellationAndChunkedRemoval()
      async throws
    {
      let baseRoot = root()
      defer { try? FileManager.default.removeItem(at: baseRoot) }
      let cachePolicy = policy(retention: 100, capacity: 256 * 1_024, entries: 500)
      let cleanupTime = base.addingTimeInterval(200)
      let freshTime = cleanupTime.addingTimeInterval(-10)
      let accountA = AccountRef(id: AccountID(userID: "sweep-a"), sessionGeneration: 1)
      let accountB = AccountRef(id: AccountID(userID: "sweep-b"), sessionGeneration: 1)

      // 1. clear(scope:) mid-sweep invalidates pre-clear candidates even if a store rebuilds budget.
      let root1 = baseRoot.appendingPathComponent("clear")
      try FileManager.default.createDirectory(at: root1, withIntermediateDirectories: true)
      let db1 = try await PersistenceActor.open(url: root1.appendingPathComponent("db.store"))
      let fresh1 = try MediaDiskCache(
        persistence: db1, root: root1, policy: cachePolicy, clock: { freshTime })
      let pubKey1 = key("pub-1")
      let acctKey1 = key("acct-1", scope: .account(accountA.id))
      try await fresh1.store(fixedBytes(16, tag: 8_001), for: pubKey1)
      try await fresh1.store(fixedBytes(16, tag: 8_002), for: acctKey1, owner: accountA)
      let files1 = MediaCacheFiles(root: root1)
      let pubOrphan1 = try plantOrphanBlob(
        fixedBytes(16, tag: 8_003), namespace: pubKey1.namespaceDigest, files: files1,
        modifiedAt: base)
      _ = try plantOrphanBlob(
        fixedBytes(16, tag: 8_004), namespace: acctKey1.namespaceDigest, files: files1,
        modifiedAt: base)

      let worker1 = await db1.mediaWorker()
      let gate1 = MediaCacheWorkGate()
      defer { Task { await gate1.release() } }
      await worker1.setMediaCleanupTestHooks(duringSweepScan: { await gate1.pauseOnFirstYield() })
      let cleaner1 = try MediaDiskCache(
        persistence: db1, root: root1, policy: cachePolicy, clock: { cleanupTime })
      let clearTask = Task { try await cleaner1.cleanup() }
      await gate1.waitUntilEntered()
      await worker1.setMediaCleanupTestHooks()
      try await cleaner1.clear(scope: .account(accountA.id), owner: accountA)
      let afterClearPayload = fixedBytes(20, tag: 8_005)
      try await cleaner1.store(afterClearPayload, for: key("after-clear"))
      await gate1.release()

      let clearResult = try await clearTask.value
      #expect(clearResult.removedOrphans == 0 && !clearResult.skipped)
      #expect(FileManager.default.fileExists(atPath: pubOrphan1.path))
      #expect(try await cleaner1.load(key("after-clear"))?.data == afterClearPayload)

      // 2. Account removal invalidates sweep candidates without deleting stale files.
      let root2 = baseRoot.appendingPathComponent("removal")
      try FileManager.default.createDirectory(at: root2, withIntermediateDirectories: true)
      let db2 = try await PersistenceActor.open(url: root2.appendingPathComponent("db.store"))
      let fresh2 = try MediaDiskCache(
        persistence: db2, root: root2, policy: cachePolicy, clock: { freshTime })
      let pubKey2 = key("pub-2")
      try await fresh2.store(fixedBytes(16, tag: 8_101), for: pubKey2)
      try await fresh2.store(
        fixedBytes(16, tag: 8_102), for: key("acct-2", scope: .account(accountB.id)),
        owner: accountB)
      let pubOrphan2 = try plantOrphanBlob(
        fixedBytes(16, tag: 8_103), namespace: pubKey2.namespaceDigest,
        files: MediaCacheFiles(root: root2), modifiedAt: base)

      let worker2 = await db2.mediaWorker()
      let gate2 = MediaCacheWorkGate()
      defer { Task { await gate2.release() } }
      await worker2.setMediaCleanupTestHooks(duringSweepScan: { await gate2.pauseOnFirstYield() })
      let cleaner2 = try MediaDiskCache(
        persistence: db2, root: root2, policy: cachePolicy, clock: { cleanupTime })
      let removalTask = Task { try await cleaner2.cleanup() }
      await gate2.waitUntilEntered()
      await worker2.setMediaCleanupTestHooks()
      await worker2.prepareRemoval(accountB.id, generation: 1)
      await gate2.release()

      let removalResult = try await removalTask.value
      #expect(removalResult.removedOrphans == 0 && !removalResult.skipped)
      #expect(FileManager.default.fileExists(atPath: pubOrphan2.path))

      // 3. retainAccounts removing an unretained namespace directory on disk is handled cleanly.
      let root3 = baseRoot.appendingPathComponent("retain")
      try FileManager.default.createDirectory(at: root3, withIntermediateDirectories: true)
      let db3 = try await PersistenceActor.open(url: root3.appendingPathComponent("db.store"))
      let fresh3 = try MediaDiskCache(
        persistence: db3, root: root3, policy: cachePolicy, clock: { freshTime })
      try await fresh3.store(fixedBytes(16, tag: 8_201), for: key("pub-3"))
      let unretainedNamespace = key("ghost", scope: .account(accountA.id)).namespaceDigest
      let ghostOrphan = try plantOrphanBlob(
        fixedBytes(16, tag: 8_202), namespace: unretainedNamespace,
        files: MediaCacheFiles(root: root3), modifiedAt: base)

      let worker3 = await db3.mediaWorker()
      let gate3 = MediaCacheWorkGate()
      defer { Task { await gate3.release() } }
      await worker3.setMediaCleanupTestHooks(duringSweepScan: { await gate3.pauseOnFirstYield() })
      let cleaner3 = try MediaDiskCache(
        persistence: db3, root: root3, policy: cachePolicy, clock: { cleanupTime })
      let retainTask = Task { try await cleaner3.cleanup() }
      await gate3.waitUntilEntered()
      await worker3.setMediaCleanupTestHooks()
      try await cleaner3.retainAccounts([])
      await gate3.release()

      let retainResult = try await retainTask.value
      #expect(retainResult.removedOrphans == 0 && !retainResult.skipped)
      #expect(!FileManager.default.fileExists(atPath: ghostOrphan.path))

      // 4. Cancellation mid-sweep propagates without deleting candidates.
      let root4 = baseRoot.appendingPathComponent("cancel")
      try FileManager.default.createDirectory(at: root4, withIntermediateDirectories: true)
      let db4 = try await PersistenceActor.open(url: root4.appendingPathComponent("db.store"))
      let fresh4 = try MediaDiskCache(
        persistence: db4, root: root4, policy: cachePolicy, clock: { freshTime })
      let pubKey4 = key("pub-4")
      try await fresh4.store(fixedBytes(16, tag: 8_301), for: pubKey4)
      let cancelOrphan = try plantOrphanBlob(
        fixedBytes(16, tag: 8_302), namespace: pubKey4.namespaceDigest,
        files: MediaCacheFiles(root: root4), modifiedAt: base)

      let worker4 = await db4.mediaWorker()
      let gate4 = MediaCacheWorkGate()
      defer { Task { await gate4.release() } }
      await worker4.setMediaCleanupTestHooks(duringSweepScan: { await gate4.pauseOnFirstYield() })
      let cleaner4 = try MediaDiskCache(
        persistence: db4, root: root4, policy: cachePolicy, clock: { cleanupTime })
      let cancelTask = Task { try await cleaner4.cleanup() }
      await gate4.waitUntilEntered()
      cancelTask.cancel()
      await worker4.setMediaCleanupTestHooks()
      await gate4.release()

      await #expect(throws: CancellationError.self) { _ = try await cancelTask.value }
      #expect(FileManager.default.fileExists(atPath: cancelOrphan.path))

      // 5. Large candidate deletion yields across chunks and keeps a blob re-referenced mid-sweep.
      let root5 = baseRoot.appendingPathComponent("chunked")
      try FileManager.default.createDirectory(at: root5, withIntermediateDirectories: true)
      let db5 = try await PersistenceActor.open(url: root5.appendingPathComponent("db.store"))
      let fresh5 = try MediaDiskCache(
        persistence: db5, root: root5, policy: cachePolicy, clock: { freshTime })
      let pubKey5 = key("pub-5")
      try await fresh5.store(fixedBytes(16, tag: 8_400), for: pubKey5)
      let files5 = MediaCacheFiles(root: root5)
      var planted: [(payload: Data, path: URL)] = []
      for index in 0..<20 {
        let payload = fixedBytes(16, tag: 8_410 + index)
        let path = try plantOrphanBlob(
          payload, namespace: pubKey5.namespaceDigest, files: files5, modifiedAt: base)
        planted.append((payload: payload, path: path))
      }

      let worker5 = await db5.mediaWorker()
      let gate5 = MediaCacheWorkGate()
      defer { Task { await gate5.release() } }
      await worker5.setMediaCleanupTestHooks(beforeYield: { await gate5.pauseOnFirstYield() })
      let cleaner5 = try MediaDiskCache(
        persistence: db5, root: root5, policy: cachePolicy, clock: { cleanupTime })
      let chunkTask = Task { try await cleaner5.cleanup() }
      await gate5.waitUntilEntered()

      let remaining = planted.filter { FileManager.default.fileExists(atPath: $0.path.path) }
      #expect(remaining.count == 4)
      let reborn = try #require(remaining.first)
      let rebornKey = key("reborn-orphan")
      try await cleaner5.store(reborn.payload, for: rebornKey)
      await worker5.setMediaCleanupTestHooks()
      await gate5.release()

      let chunkResult = try await chunkTask.value
      #expect(chunkResult.removedOrphans == 19 && !chunkResult.skipped)
      #expect(FileManager.default.fileExists(atPath: reborn.path.path))
      #expect(try await cleaner5.load(rebornKey)?.data == reborn.payload)
    }
  #endif

  @Test func sweepPreservesReferencesGracePeriodAndUnownedFiles() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let files = MediaCacheFiles(root: root)
    let cleanupTime = base.addingTimeInterval(200)
    let namespace = key("direct-sweep").namespaceDigest

    var references = MediaBudgetIndex()
    let empty = try await files.findSweepCandidates(
      references: references, now: cleanupTime, grace: 10)
    #expect(empty.isEmpty)

    let keepPayload = fixedBytes(16, tag: 9_001)
    let keepHash = MediaCacheFiles.digest(keepPayload)
    try files.write(keepPayload, namespace: namespace, blob: keepHash)
    try references.insert(
      MediaBlobIdentity(namespace: namespace, hash: keepHash), bytes: Int64(keepPayload.count))
    let keepPath = try files.location(namespace: namespace, blob: keepHash)
    try FileManager.default.setAttributes([.modificationDate: base], ofItemAtPath: keepPath.path)

    let oldOrphan = try plantOrphanBlob(
      fixedBytes(16, tag: 9_002), namespace: namespace, files: files, modifiedAt: base)
    let freshOrphan = try plantOrphanBlob(
      fixedBytes(16, tag: 9_003), namespace: namespace, files: files,
      modifiedAt: cleanupTime.addingTimeInterval(-5))

    let namespaceDir = files.root.appendingPathComponent(namespace, isDirectory: true)
    let oldTemp = namespaceDir.appendingPathComponent(
      MediaCacheFiles.temporaryPrefix + UUID().uuidString + MediaCacheFiles.temporarySuffix)
    let oldStagingDir = namespaceDir.appendingPathComponent(".staging-" + UUID().uuidString)
    let wrongTypeStagingFile = namespaceDir.appendingPathComponent(".staging-" + UUID().uuidString)
    let outsideFile = root.appendingPathComponent("direct-outside")
    let symlinkBlob = namespaceDir.appendingPathComponent(
      MediaCacheFiles.digest(Data("direct-symlink".utf8)) + ".blob")

    try Data("tmp".utf8).write(to: oldTemp)
    try FileManager.default.createDirectory(at: oldStagingDir, withIntermediateDirectories: true)
    try Data("file-not-dir".utf8).write(to: wrongTypeStagingFile)
    try Data("outside".utf8).write(to: outsideFile)
    try FileManager.default.createSymbolicLink(at: symlinkBlob, withDestinationURL: outsideFile)
    for url in [oldTemp, oldStagingDir, wrongTypeStagingFile] {
      try FileManager.default.setAttributes([.modificationDate: base], ofItemAtPath: url.path)
    }

    let candidates = try await files.findSweepCandidates(
      references: references, now: cleanupTime, grace: 10)
    #expect(candidates.count == 3)
    #expect(
      try files.removeSweepCandidates(
        candidates, references: references, now: cleanupTime, grace: 10) == 3)
    #expect(FileManager.default.fileExists(atPath: keepPath.path))
    #expect(!FileManager.default.fileExists(atPath: oldOrphan.path))
    #expect(FileManager.default.fileExists(atPath: freshOrphan.path))
    #expect(!FileManager.default.fileExists(atPath: oldTemp.path))
    #expect(!FileManager.default.fileExists(atPath: oldStagingDir.path))
    #expect(FileManager.default.fileExists(atPath: wrongTypeStagingFile.path))
    #expect((try? FileManager.default.attributesOfItem(atPath: symlinkBlob.path)) != nil)
    #expect(FileManager.default.fileExists(atPath: outsideFile.path))

    let symlinkRootBase = root.appendingPathComponent("symlink-root-parent")
    try FileManager.default.createDirectory(at: symlinkRootBase, withIntermediateDirectories: true)
    let symlinkFiles = MediaCacheFiles(root: symlinkRootBase)
    try FileManager.default.createSymbolicLink(
      at: symlinkFiles.root, withDestinationURL: outsideFile)
    await #expect(throws: MediaCacheError.unsafePath) {
      _ = try await symlinkFiles.findSweepCandidates(
        references: references, now: cleanupTime, grace: 10)
    }
  }
}

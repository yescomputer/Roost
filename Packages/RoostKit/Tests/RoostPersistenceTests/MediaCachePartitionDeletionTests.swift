import Foundation
import RoostIdentity
import SwiftData
import Testing

@testable import RoostMedia
@testable import RoostPersistence

#if DEBUG
  extension MediaPersistenceActor {
    fileprivate func setMediaRetiredRemovalTestHook(
      _ beforeRemoval: (@Sendable () async -> Void)? = nil
    ) {
      mediaWork.beforeRetiredDirectoryRemoval = beforeRemoval
    }
  }
#endif

struct MediaCachePartitionDeletionTests {
  private let instant = Date(timeIntervalSince1970: 50_000)

  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  private func key(_ value: String, scope: MediaCacheScope = .publicResource) -> MediaByteKey {
    MediaByteKey(scope: scope, resource: "partition-fixture:" + value, variant: "original")
  }

  private func policy(
    capacity: Int = 256 * 1_024, entries: Int = 1_000, maximumEntryBytes: Int = 4_096
  ) -> MediaCachePolicy {
    MediaCachePolicy(
      readFreshness: 60, retention: 1_000, cleanupInterval: 50, orphanGrace: 10,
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

  private func rowCount(in container: ModelContainer, namespace: String? = nil) throws -> Int {
    let context = ModelContext(container)
    if let namespace {
      return try context.fetchCount(
        FetchDescriptor<MediaCacheEntry>(predicate: #Predicate { $0.namespace == namespace }))
    }
    return try context.fetchCount(FetchDescriptor<MediaCacheEntry>())
  }

  private func retiredDirectoryEntries(under files: MediaCacheFiles) throws -> [String] {
    guard FileManager.default.fileExists(atPath: files.root.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: files.root.path).filter {
      $0.hasPrefix(MediaCacheFiles.retiredDirectoryPrefix)
    }
  }

  #if DEBUG
    @Test func clearStagesDirectoryOffActorInterleavesReadsProtectsConcurrentWritesAndReopens()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let smallSize = 16
      let cachePolicy = policy(capacity: 256 * 1_024, entries: 1_000, maximumEntryBytes: 4_096)
      let database = try await PersistenceActor.open(url: url)
      let cache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { instant })
      let files = MediaCacheFiles(root: root)

      let accountA = AccountRef(id: AccountID(userID: "clear-acct-a"), sessionGeneration: 1)
      let accountB = AccountRef(id: AccountID(userID: "clear-acct-b"), sessionGeneration: 1)

      let pub0 = fixedBytes(smallSize, tag: 1_001)
      let pub1 = fixedBytes(smallSize, tag: 1_002)
      let acctBPayload = fixedBytes(smallSize, tag: 1_003)
      try await cache.store(pub0, for: key("pub-0"))
      try await cache.store(pub1, for: key("pub-1"))
      let acctBKey = key("b-0", scope: .account(accountB.id))
      try await cache.store(acctBPayload, for: acctBKey, owner: accountB)

      var oldAPayloads: [Data] = []
      for index in 0..<40 {
        let payload = fixedBytes(smallSize, tag: 1_100 + index)
        oldAPayloads.append(payload)
        try await cache.store(
          payload, for: key("a-\(index)", scope: .account(accountA.id)), owner: accountA)
      }

      // Record unflushed touches across surviving public/accountB and cleared accountA.
      #expect(try await cache.load(key("pub-0"))?.data == pub0)
      #expect(try await cache.load(acctBKey, owner: accountB)?.data == acctBPayload)
      #expect(
        try await cache.load(key("a-0", scope: .account(accountA.id)), owner: accountA)?.data
          == oldAPayloads[0])

      let worker = await database.mediaWorker()
      #expect(await worker.pendingMediaTouchCount == 3)
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaRetiredRemovalTestHook { await gate.pauseOnFirstYield() }

      let clearTask = Task { try await cache.clear(scope: .account(accountA.id), owner: accountA) }
      await gate.waitUntilEntered()

      // While off-actor directory removal is paused, DB rows are gone, pending surviving touches
      // are committed, and MediaPersistenceActor immediately serves reads and concurrent writes.
      #expect(await worker.activeRetiredMediaDirectoryCount == 1)
      #expect(await worker.pendingMediaTouches == 0)
      #expect(await worker.pendingMediaTouchCount == 0)
      #expect(await !worker.hasPendingMediaSequence)
      #expect(await worker.mediaBudget == nil)
      #expect(try retiredDirectoryEntries(under: files).count == 1)

      #expect(try await cache.load(key("pub-1"))?.data == pub1)
      #expect(try await cache.load(acctBKey, owner: accountB)?.data == acctBPayload)
      #expect(
        try await cache.load(key("a-0", scope: .account(accountA.id)), owner: accountA) == nil)

      // Concurrent writes to the SAME cleared account (reusing an existing key and adding a new
      // one) must land in a fresh namespace directory and survive completion of the in-flight clear.
      let rewrittenA0 = fixedBytes(smallSize, tag: 1_900)
      let newAFresh = fixedBytes(smallSize, tag: 1_901)
      let a0Key = key("a-0", scope: .account(accountA.id))
      let aFreshKey = key("a-fresh", scope: .account(accountA.id))
      try await cache.store(rewrittenA0, for: a0Key, owner: accountA)
      try await cache.store(newAFresh, for: aFreshKey, owner: accountA)

      // Concurrent cleanup while the retired directory is active must not clash with it.
      let midCleanup = try await cache.cleanup(force: true)
      #expect(midCleanup.removedOrphans == 0)
      #expect(await worker.activeRetiredMediaDirectoryCount == 1)

      await worker.setMediaRetiredRemovalTestHook()
      await gate.release()
      try await clearTask.value

      #expect(await worker.activeRetiredMediaDirectoryCount == 0)
      #expect(try retiredDirectoryEntries(under: files).isEmpty)
      for index in 0..<oldAPayloads.count {
        let oldPath = try files.location(
          namespace: a0Key.namespaceDigest, blob: MediaCacheFiles.digest(oldAPayloads[index]))
        #expect(!FileManager.default.fileExists(atPath: oldPath.path))
      }

      // Reopen SQLite and verify survivors and concurrent writes.
      let tightPolicy = policy(capacity: 5 * smallSize, entries: 10, maximumEntryBytes: 4_096)
      let reopenedDB = try await PersistenceActor.open(url: url)
      let reopened = try MediaDiskCache(
        persistence: reopenedDB, root: root, policy: tightPolicy, clock: { instant })
      #expect(try await reopened.load(a0Key, owner: accountA)?.data == rewrittenA0)
      #expect(try await reopened.load(aFreshKey, owner: accountA)?.data == newAFresh)
      #expect(
        try await reopened.load(key("a-1", scope: .account(accountA.id)), owner: accountA) == nil)
      #expect(try await reopened.load(key("pub-0"))?.data == pub0)
      #expect(try await reopened.load(key("pub-1"))?.data == pub1)
      #expect(try await reopened.load(acctBKey, owner: accountB)?.data == acctBPayload)
      #expect(try rowCount(in: reopenedDB.modelContainer) == 5)
    }

    @Test func retainAccountsStagesOffActorProtectsConcurrentNewWritesAndPreservesSurvivingTouches()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let smallSize = 16
      let cachePolicy = policy(capacity: 256 * 1_024, entries: 1_000, maximumEntryBytes: 4_096)
      let database = try await PersistenceActor.open(url: url)
      let cache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { instant })
      let files = MediaCacheFiles(root: root)

      let keptAccount = AccountRef(id: AccountID(userID: "retain-kept"), sessionGeneration: 1)
      let orphanB = AccountRef(id: AccountID(userID: "retain-orphan-b"), sessionGeneration: 1)
      let orphanC = AccountRef(id: AccountID(userID: "retain-orphan-c"), sessionGeneration: 1)
      let freshAccountD = AccountRef(id: AccountID(userID: "retain-fresh-d"), sessionGeneration: 1)

      let pub0 = fixedBytes(smallSize, tag: 2_001)
      let pub1 = fixedBytes(smallSize, tag: 2_002)
      let keptPayload = fixedBytes(smallSize, tag: 2_003)
      try await cache.store(pub0, for: key("pub-0"))
      try await cache.store(pub1, for: key("pub-1"))
      let keptKey = key("kept-0", scope: .account(keptAccount.id))
      try await cache.store(keptPayload, for: keptKey, owner: keptAccount)

      var orphanBPayloads: [Data] = []
      for index in 0..<25 {
        let payload = fixedBytes(smallSize, tag: 2_100 + index)
        orphanBPayloads.append(payload)
        try await cache.store(
          payload, for: key("b-\(index)", scope: .account(orphanB.id)), owner: orphanB)
      }
      var orphanCPayloads: [Data] = []
      for index in 0..<25 {
        let payload = fixedBytes(smallSize, tag: 2_200 + index)
        orphanCPayloads.append(payload)
        try await cache.store(
          payload, for: key("c-\(index)", scope: .account(orphanC.id)), owner: orphanC)
      }

      // Touch pub-0 (order > pub-1) and an orphaned entry without flushing before retainAccounts.
      #expect(try await cache.load(key("pub-0"))?.data == pub0)
      #expect(
        try await cache.load(key("b-0", scope: .account(orphanB.id)), owner: orphanB)?.data
          == orphanBPayloads[0])

      let worker = await database.mediaWorker()
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaRetiredRemovalTestHook { await gate.pauseOnFirstYield() }

      let retainTask = Task { try await cache.retainAccounts([keptAccount.id]) }
      await gate.waitUntilEntered()

      #expect(await worker.activeRetiredMediaDirectoryCount == 2)
      #expect(await worker.pendingMediaTouches == 0)
      #expect(await worker.pendingMediaTouchCount == 0)
      #expect(await !worker.hasPendingMediaSequence)
      #expect(await worker.mediaBudget == nil)

      // Interleaved hits on public and kept account run without waiting for directory removal.
      #expect(try await cache.load(keptKey, owner: keptAccount)?.data == keptPayload)
      #expect(
        try await cache.load(key("b-0", scope: .account(orphanB.id)), owner: orphanB) == nil)
      #expect(
        try await cache.load(key("c-0", scope: .account(orphanC.id)), owner: orphanC) == nil)

      // Concurrent writes for both an unretained account (re-logged in) and a newly arrived
      // account not in `retainAccounts([keptAccount.id])` must NOT be deleted when staged dirs
      // are removed.
      let rebornBKey = key("b-0", scope: .account(orphanB.id))
      let rebornBPayload = fixedBytes(smallSize, tag: 2_901)
      let freshDKey = key("d-0", scope: .account(freshAccountD.id))
      let freshDPayload = fixedBytes(smallSize, tag: 2_902)
      try await cache.store(rebornBPayload, for: rebornBKey, owner: orphanB)
      try await cache.store(freshDPayload, for: freshDKey, owner: freshAccountD)

      await worker.setMediaRetiredRemovalTestHook()
      await gate.release()
      try await retainTask.value

      #expect(await worker.activeRetiredMediaDirectoryCount == 0)
      #expect(try retiredDirectoryEntries(under: files).isEmpty)
      for index in 0..<orphanBPayloads.count {
        let path = try files.location(
          namespace: rebornBKey.namespaceDigest,
          blob: MediaCacheFiles.digest(orphanBPayloads[index]))
        #expect(!FileManager.default.fileExists(atPath: path.path))
      }
      let cDir = files.root.appendingPathComponent(
        PersistenceActor.mediaNamespace(orphanC.id), isDirectory: false)
      #expect(!FileManager.default.fileExists(atPath: cDir.path))

      // Reopen SQLite: verify surviving entries, new concurrent writes, and persisted touch order
      // (pub-1 was untouched so it is evicted ahead of pub-0 which was touched before retain).
      let reopenedDB = try await PersistenceActor.open(url: url)
      let evictionPolicy = policy(capacity: 5 * smallSize, entries: 10, maximumEntryBytes: 4_096)
      let reopened = try MediaDiskCache(
        persistence: reopenedDB, root: root, policy: evictionPolicy, clock: { instant })
      let evictorPayload = fixedBytes(smallSize, tag: 2_999)
      try await reopened.store(evictorPayload, for: key("evictor"))

      #expect(try await reopened.load(key("pub-1")) == nil)
      #expect(try await reopened.load(key("pub-0"))?.data == pub0)
      #expect(try await reopened.load(keptKey, owner: keptAccount)?.data == keptPayload)
      #expect(try await reopened.load(rebornBKey, owner: orphanB)?.data == rebornBPayload)
      #expect(try await reopened.load(freshDKey, owner: freshAccountD)?.data == freshDPayload)
      #expect(try await reopened.load(key("evictor"))?.data == evictorPayload)
      #expect(
        try await reopened.load(key("b-1", scope: .account(orphanB.id)), owner: orphanB) == nil)
      #expect(
        try await reopened.load(key("c-0", scope: .account(orphanC.id)), owner: orphanC) == nil)
    }

    @Test func postDeleteCancellationCompletesAndEmptyClearInvalidatesActiveColdWriter()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
      let database = try await PersistenceActor.open(url: url)
      let cache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { instant })
      let files = MediaCacheFiles(root: root)
      let worker = await database.mediaWorker()

      let accountA = AccountRef(id: AccountID(userID: "post-cancel-a"), sessionGeneration: 1)
      let accountB = AccountRef(id: AccountID(userID: "post-cancel-b"), sessionGeneration: 1)
      let emptyAccount = AccountRef(id: AccountID(userID: "cold-empty"), sessionGeneration: 1)

      let pubPayload = fixedBytes(16, tag: 3_401)
      let acctAPayload = fixedBytes(16, tag: 3_402)
      let acctBPayload = fixedBytes(16, tag: 3_403)
      let pubKey = key("pub")
      let acctAKey = key("a", scope: .account(accountA.id))
      let acctBKey = key("b", scope: .account(accountB.id))
      try await cache.store(pubPayload, for: pubKey)
      try await cache.store(acctAPayload, for: acctAKey, owner: accountA)
      try await cache.store(acctBPayload, for: acctBKey, owner: accountB)

      // 1. Cancellation AFTER SQLite index delete + atomic staging must NOT falsely throw
      // CancellationError and must finish deleting the staged directory cleanly.
      let postDeleteGate = MediaCacheWorkGate()
      defer { Task { await postDeleteGate.release() } }
      await worker.setMediaRetiredRemovalTestHook { await postDeleteGate.pauseOnFirstYield() }
      let postCancelTask = Task {
        try await cache.clear(scope: .account(accountA.id), owner: accountA)
      }
      await postDeleteGate.waitUntilEntered()
      postCancelTask.cancel()
      await worker.setMediaRetiredRemovalTestHook()
      await postDeleteGate.release()
      try await postCancelTask.value

      #expect(await worker.activeRetiredMediaDirectoryCount == 0)
      #expect(try retiredDirectoryEntries(under: files).isEmpty)
      #expect(try await cache.load(acctAKey, owner: accountA) == nil)
      #expect(try await cache.load(acctBKey, owner: accountB)?.data == acctBPayload)
      #expect(try await cache.load(pubKey)?.data == pubPayload)

      // 2. Empty-namespace clear mid-cold-scan rejects an active writer for that namespace
      // without discarding the shared cold scan for unaffected namespaces.
      let url2 = root.appendingPathComponent("cold.store")
      let seedDB = try await PersistenceActor.open(url: url2)
      let seedPayload = fixedBytes(16, tag: 3_500)
      let seedHash = MediaCacheFiles.digest(seedPayload)
      let pubNamespace = pubKey.namespaceDigest
      try files.write(seedPayload, namespace: pubNamespace, blob: seedHash)
      do {
        let context = ModelContext(seedDB.modelContainer)
        context.autosaveEnabled = false
        for index in 0..<270 {
          context.insert(
            MediaCacheEntry(
              key: key("cold-\(index)").digest, namespace: pubNamespace, blob: seedHash,
              byteCount: Int64(seedPayload.count), storedAt: instant,
              expiresAt: instant.addingTimeInterval(600), accessOrder: Int64(index + 1)))
        }
        try context.save()
      }

      let coldDB = try await PersistenceActor.open(url: url2)
      let coldCache = try MediaDiskCache(
        persistence: coldDB, root: root, policy: cachePolicy, clock: { instant })
      let coldWorker = await coldDB.mediaWorker()
      let scanGate = MediaCacheWorkGate()
      defer { Task { await scanGate.release() } }
      await coldWorker.setMediaBudgetTestHooks(
        beforeScanYield: { await scanGate.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await scanGate.recordWaiterCount(count) } })

      let staleEmptyKey = key("stale-empty", scope: .account(emptyAccount.id))
      let keepPubKey = key("keep-pub")
      let keepPubPayload = fixedBytes(16, tag: 3_501)
      let staleWriter = Task {
        try await coldCache.store(
          fixedBytes(16, tag: 3_502), for: staleEmptyKey, owner: emptyAccount)
      }
      let keepWriter = Task { try await coldCache.store(keepPubPayload, for: keepPubKey) }
      await scanGate.waitUntilEntered()
      await scanGate.waitUntilWaiters(2)
      await coldWorker.setMediaBudgetTestHooks()
      try await coldCache.clear(scope: .account(emptyAccount.id), owner: emptyAccount)
      await #expect(throws: MediaCacheError.superseded) { _ = try await staleWriter.value }
      await scanGate.release()
      _ = try await keepWriter.value

      #expect(await coldWorker.fullMediaScans == 1)
      #expect(try await coldCache.load(staleEmptyKey, owner: emptyAccount) == nil)
      #expect(try await coldCache.load(keepPubKey)?.data == keepPubPayload)
    }
  #endif

  @Test func clearAndRetainHonorPreCancellationEmptyFastPathAndOwnerGuards() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    let files = MediaCacheFiles(root: root)
    let worker = await database.mediaWorker()

    let accountA = AccountRef(id: AccountID(userID: "guard-a"), sessionGeneration: 1)
    let accountB = AccountRef(id: AccountID(userID: "guard-b"), sessionGeneration: 1)
    let emptyAccount = AccountRef(id: AccountID(userID: "guard-empty"), sessionGeneration: 1)

    // 1. Empty database fast path: zero commits, zero scans, root directory is not created.
    try await cache.clear(scope: .publicResource)
    try await cache.clear(scope: .account(accountA.id), owner: accountA)
    try await cache.retainAccounts([])
    #expect(await worker.mediaCommits == 0)
    #expect(await worker.fullMediaScans == 0)
    #expect(await worker.activeRetiredMediaDirectoryCount == 0)
    #expect(!FileManager.default.fileExists(atPath: files.root.path))

    // Seed public, accountA, and accountB entries plus an unflushed touch on public.
    let pubPayload = fixedBytes(16, tag: 3_001)
    let acctAPayload = fixedBytes(16, tag: 3_002)
    let acctBPayload = fixedBytes(16, tag: 3_003)
    let pubKey = key("pub")
    let acctAKey = key("a", scope: .account(accountA.id))
    let acctBKey = key("b", scope: .account(accountB.id))
    try await cache.store(pubPayload, for: pubKey)
    try await cache.store(acctAPayload, for: acctAKey, owner: accountA)
    try await cache.store(acctBPayload, for: acctBKey, owner: accountB)
    #expect(try await cache.load(pubKey)?.data == pubPayload)

    let commitsBeforeNoOps = await worker.mediaCommits
    let scansBeforeNoOps = await worker.fullMediaScans

    // 2. Empty-partition clear and no-orphan retain keep warm budget, pending touches, and commits.
    try await cache.clear(scope: .account(emptyAccount.id), owner: emptyAccount)
    try await cache.retainAccounts([accountA.id, accountB.id])
    #expect(await worker.mediaBudget != nil)
    #expect(await worker.mediaCommits == commitsBeforeNoOps)
    #expect(await worker.fullMediaScans == scansBeforeNoOps)
    #expect(await worker.pendingMediaTouchCount == 1)

    // 3. Owner and session generation guards reject unauthorized clears before deleting anything.
    await #expect(throws: MediaCacheError.wrongOwner) {
      try await cache.clear(scope: .publicResource, owner: accountA)
    }
    await #expect(throws: MediaCacheError.wrongOwner) {
      try await cache.clear(scope: .account(accountA.id), owner: nil)
    }
    await #expect(throws: MediaCacheError.wrongOwner) {
      try await cache.clear(scope: .account(accountA.id), owner: accountB)
    }
    let accountAGen2 = AccountRef(id: accountA.id, sessionGeneration: 2)
    await cache.synchronizeAccount(accountAGen2)
    await #expect(throws: MediaCacheError.superseded) {
      try await cache.clear(scope: .account(accountA.id), owner: accountA)
    }
    #expect(try await cache.load(acctAKey, owner: accountAGen2)?.data == acctAPayload)

    // 4. Pre-cancelled clear and retainAccounts leave rows, files, budget, and touches intact.
    let cancelClearGate = MediaCacheWorkGate()
    let preCancelledClear = Task {
      await cancelClearGate.pauseOnFirstYield()
      try await cache.clear(scope: .account(accountA.id), owner: accountAGen2)
    }
    preCancelledClear.cancel()
    await cancelClearGate.release()
    await #expect(throws: CancellationError.self) { try await preCancelledClear.value }

    let cancelRetainGate = MediaCacheWorkGate()
    let preCancelledRetain = Task {
      await cancelRetainGate.pauseOnFirstYield()
      try await cache.retainAccounts([])
    }
    preCancelledRetain.cancel()
    await cancelRetainGate.release()
    await #expect(throws: CancellationError.self) { try await preCancelledRetain.value }

    #expect(await worker.mediaBudget != nil)
    #expect(await worker.mediaCommits == commitsBeforeNoOps)
    #expect(try await cache.load(acctAKey, owner: accountAGen2)?.data == acctAPayload)
    #expect(try await cache.load(acctBKey, owner: accountB)?.data == acctBPayload)
  }

  @Test func crashLeftoverRecoveryAndFilesystemSecurityBoundaries() async throws {
    let baseRoot = root()
    defer { try? FileManager.default.removeItem(at: baseRoot) }
    let manager = FileManager.default

    // 1. Crash-leftover `.removing-<UUID>` directories are reclaimed by cleanup, clear, and retain,
    // while symlinks, regular files, non-UUID names, and outside targets stay completely untouched.
    let root1 = baseRoot.appendingPathComponent("recovery")
    try manager.createDirectory(at: root1, withIntermediateDirectories: true)
    let url1 = root1.appendingPathComponent("db.store")
    let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
    let files1 = MediaCacheFiles(root: root1)
    let accountA = AccountRef(id: AccountID(userID: "boundary-a"), sessionGeneration: 1)
    let accountB = AccountRef(id: AccountID(userID: "boundary-b"), sessionGeneration: 1)

    let outsideDir = baseRoot.appendingPathComponent("outside-dir", isDirectory: true)
    let outsideFile = baseRoot.appendingPathComponent("outside-file")
    try manager.createDirectory(at: outsideDir, withIntermediateDirectories: true)
    let outsideSentinel = outsideDir.appendingPathComponent("sentinel")
    try Data("keep-dir".utf8).write(to: outsideSentinel)
    try Data("keep-file".utf8).write(to: outsideFile)

    let seedDB = try await PersistenceActor.open(url: url1)
    let seedCache = try MediaDiskCache(
      persistence: seedDB, root: root1, policy: cachePolicy, clock: { instant })
    let pubPayload = fixedBytes(16, tag: 4_001)
    let acctAPayload = fixedBytes(16, tag: 4_002)
    try await seedCache.store(pubPayload, for: key("pub"))
    let acctAKey = key("a", scope: .account(accountA.id))
    try await seedCache.store(acctAPayload, for: acctAKey, owner: accountA)

    // Plant boundary entries inside files1.root that must never be deleted.
    let symlinkRetired = files1.root.appendingPathComponent(
      MediaCacheFiles.retiredDirectoryPrefix + UUID().uuidString, isDirectory: false)
    let fileRetired = files1.root.appendingPathComponent(
      MediaCacheFiles.retiredDirectoryPrefix + UUID().uuidString, isDirectory: false)
    let badNameDir = files1.root.appendingPathComponent(
      MediaCacheFiles.retiredDirectoryPrefix + "not-a-uuid", isDirectory: false)
    let unownedDir = files1.root.appendingPathComponent("unowned-dir", isDirectory: false)
    try manager.createSymbolicLink(at: symlinkRetired, withDestinationURL: outsideDir)
    try Data("not-a-dir".utf8).write(to: fileRetired)
    try manager.createDirectory(at: badNameDir, withIntermediateDirectories: true)
    try manager.createDirectory(at: unownedDir, withIntermediateDirectories: true)

    // Plant a symlink INSIDE accountA's namespace pointing to outsideFile.
    let innerSymlink = files1.root
      .appendingPathComponent(acctAKey.namespaceDigest, isDirectory: false)
      .appendingPathComponent("inner-link.blob", isDirectory: false)
    try manager.createSymbolicLink(at: innerSymlink, withDestinationURL: outsideFile)

    func plantLeftover() throws -> URL {
      let leftover = files1.root.appendingPathComponent(
        MediaCacheFiles.retiredDirectoryPrefix + UUID().uuidString, isDirectory: false)
      try manager.createDirectory(at: leftover, withIntermediateDirectories: true)
      try Data("leftover-blob".utf8).write(to: leftover.appendingPathComponent("dead.blob"))
      return leftover
    }

    // Reopen to simulate crash restart: cleanup reclaims leftover `.removing-<UUID>`.
    let leftoverForCleanup = try plantLeftover()
    let reopened1 = try await PersistenceActor.open(url: url1)
    let cache1 = try MediaDiskCache(
      persistence: reopened1, root: root1, policy: cachePolicy, clock: { instant })
    let cleanupResult = try await cache1.cleanup(force: true)
    #expect(cleanupResult.removedOrphans == 1)
    #expect(!manager.fileExists(atPath: leftoverForCleanup.path))

    // clear(scope:) reclaims leftover `.removing-<UUID>` and deletes accountA without following
    // the inner symlink to outsideFile.
    let leftoverForClear = try plantLeftover()
    try await cache1.clear(scope: .account(accountA.id), owner: accountA)
    #expect(!manager.fileExists(atPath: leftoverForClear.path))
    #expect(try await cache1.load(acctAKey, owner: accountA) == nil)
    #expect(try Data(contentsOf: outsideFile) == Data("keep-file".utf8))

    // retainAccounts reclaims leftover `.removing-<UUID>`.
    let leftoverForRetain = try plantLeftover()
    try await cache1.retainAccounts([])
    #expect(!manager.fileExists(atPath: leftoverForRetain.path))

    // All non-owned / boundary entries and outside targets remain intact.
    #expect((try? manager.attributesOfItem(atPath: symlinkRetired.path)) != nil)
    #expect(manager.fileExists(atPath: fileRetired.path))
    #expect(manager.fileExists(atPath: badNameDir.path))
    #expect(manager.fileExists(atPath: unownedDir.path))
    #expect(try Data(contentsOf: outsideSentinel) == Data("keep-dir".utf8))
    #expect(try Data(contentsOf: outsideFile) == Data("keep-file".utf8))
    #expect(try await cache1.load(key("pub"))?.data == pubPayload)

    // 2. Direct path-traversal rejection in removeRetiredDirectories.
    for invalidName in [
      "../outside-dir",
      MediaCacheFiles.retiredDirectoryPrefix + "../outside-dir",
      MediaCacheFiles.retiredDirectoryPrefix + "not-a-uuid",
      MediaCacheFiles.retiredDirectoryPrefix + UUID().uuidString + "/..",
    ] {
      await #expect(throws: MediaCacheError.unsafePath) {
        _ = try await files1.removeRetiredDirectories([invalidName])
      }
    }

    // 3. Symlink at target namespace directory throws unsafePath BEFORE deleting SQLite rows.
    let root2 = baseRoot.appendingPathComponent("symlink-namespace")
    try manager.createDirectory(at: root2, withIntermediateDirectories: true)
    let url2 = root2.appendingPathComponent("db.store")
    let db2 = try await PersistenceActor.open(url: url2)
    let cache2 = try MediaDiskCache(
      persistence: db2, root: root2, policy: cachePolicy, clock: { instant })
    let files2 = MediaCacheFiles(root: root2)
    let acctBKey = key("sym-b", scope: .account(accountB.id))
    try await cache2.store(fixedBytes(16, tag: 4_100), for: acctBKey, owner: accountB)
    let nsBDir = files2.root.appendingPathComponent(acctBKey.namespaceDigest, isDirectory: false)
    try manager.removeItem(at: nsBDir)
    try manager.createSymbolicLink(at: nsBDir, withDestinationURL: outsideDir)

    await #expect(throws: MediaCacheError.unsafePath) {
      try await cache2.clear(scope: .account(accountB.id), owner: accountB)
    }
    await #expect(throws: MediaCacheError.unsafePath) {
      try await cache2.retainAccounts([])
    }
    #expect(try rowCount(in: db2.modelContainer, namespace: acctBKey.namespaceDigest) == 1)
    #expect(try Data(contentsOf: outsideSentinel) == Data("keep-dir".utf8))

    // 4. Symlink at files.root pointing to an outside directory throws unsafePath BEFORE deleting.
    let root3 = baseRoot.appendingPathComponent("symlink-root")
    try manager.createDirectory(at: root3, withIntermediateDirectories: true)
    let url3 = root3.appendingPathComponent("db.store")
    let db3 = try await PersistenceActor.open(url: url3)
    let cache3 = try MediaDiskCache(
      persistence: db3, root: root3, policy: cachePolicy, clock: { instant })
    let files3 = MediaCacheFiles(root: root3)
    let pubKey3 = key("sym-pub")
    try await cache3.store(fixedBytes(16, tag: 4_200), for: pubKey3)
    try manager.removeItem(at: files3.root)
    try manager.createSymbolicLink(
      at: URL(fileURLWithPath: files3.root.path, isDirectory: false),
      withDestinationURL: outsideDir)

    await #expect(throws: MediaCacheError.unsafePath) {
      try await cache3.clear(scope: .publicResource)
    }
    await #expect(throws: MediaCacheError.unsafePath) {
      try await cache3.retainAccounts([])
    }
    #expect(try rowCount(in: db3.modelContainer, namespace: pubKey3.namespaceDigest) == 1)
    #expect(try Data(contentsOf: outsideSentinel) == Data("keep-dir".utf8))
  }

  @Test func clearPublicScopeIsolatesAccountsAndPersistsAccountTouchesAcrossReopen() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallSize = 16
    let cachePolicy = policy(capacity: 256 * 1_024, entries: 1_000, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })

    let accountA = AccountRef(id: AccountID(userID: "pub-clear-a"), sessionGeneration: 1)
    let accountB = AccountRef(id: AccountID(userID: "pub-clear-b"), sessionGeneration: 1)
    let a0 = fixedBytes(smallSize, tag: 5_001)
    let a1 = fixedBytes(smallSize, tag: 5_002)
    let b0 = fixedBytes(smallSize, tag: 5_003)
    let a0Key = key("a-0", scope: .account(accountA.id))
    let a1Key = key("a-1", scope: .account(accountA.id))
    let b0Key = key("b-0", scope: .account(accountB.id))

    try await cache.store(a0, for: a0Key, owner: accountA)
    try await cache.store(a1, for: a1Key, owner: accountA)
    try await cache.store(b0, for: b0Key, owner: accountB)
    for index in 0..<20 {
      try await cache.store(fixedBytes(smallSize, tag: 5_100 + index), for: key("pub-\(index)"))
    }

    // Touch a-0 (making it newer than a-1) and pub-0 without flushing, then clear public scope.
    #expect(try await cache.load(a0Key, owner: accountA)?.data == a0)
    #expect(try await cache.load(key("pub-0")) != nil)
    try await cache.clear(scope: .publicResource)

    // Reopen with tight capacity so storing one new entry evicts the oldest surviving row (a-1).
    let reopenedDB = try await PersistenceActor.open(url: url)
    let tightPolicy = policy(capacity: 3 * smallSize, entries: 10, maximumEntryBytes: 4_096)
    let reopened = try MediaDiskCache(
      persistence: reopenedDB, root: root, policy: tightPolicy, clock: { instant })
    let newPub = fixedBytes(smallSize, tag: 5_999)
    try await reopened.store(newPub, for: key("pub-new"))

    #expect(try await reopened.load(key("pub-0")) == nil)
    #expect(try await reopened.load(key("pub-19")) == nil)
    #expect(try await reopened.load(key("pub-new"))?.data == newPub)
    #expect(try await reopened.load(a1Key, owner: accountA) == nil)
    #expect(try await reopened.load(a0Key, owner: accountA)?.data == a0)
    #expect(try await reopened.load(b0Key, owner: accountB)?.data == b0)
  }
}

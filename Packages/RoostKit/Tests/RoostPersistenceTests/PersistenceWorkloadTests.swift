import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

struct PersistenceWorkloadTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-workload"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 1_000)
  private func event(_ index: Int) -> SeenObservation {
    SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(
          query: QueryIdentity(account: owner.id, timeline: .home), entryID: "row-\(index)"),
        post: PostIdentity(postID: "post-\(index)"), sortIndex: "opaque"), observedAt: now)
  }

  @Test func exposuresAndSummariesUseOneCommitAndWarmCapacityChecks() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let ticket = try #require(try await seen.readingHistory.ticket(owner: owner, startedAt: now))
    let worker = await database.readingWorker()
    let before = await worker.commitCount
    let batch = (0..<32).map {
      SeenHistoryObservation(
        event: event($0),
        content: ReadingHistoryContent(
          text: "Synthetic summary \($0)", authorName: nil, authorHandle: nil, kinds: [.text]),
        ticket: ticket)
    }
    let receipts = try await seen.observe(batch)
    let after = await worker.commitCount
    let countQueries = await worker.seenCountQueries
    #expect(after == before + 1 && countQueries == 2)
    #expect(receipts.map(\.observationOrder) == Array(Int64(1)...32))
    #expect(try await seen.observe(batch).allSatisfy(\.duplicate))
    let afterDuplicates = await worker.commitCount
    #expect(afterDuplicates == after)
    #expect(try await seen.snapshot(owner: owner).occurrences.count == 32)
    #expect(try await seen.readingHistory.read(owner: owner, now: now).entries.count == 32)
  }

  @Test func exposureStartTimesAreCheckedAgainstTheHistoryPolicyInsideTheBatch() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let early = SeenHistoryObservation(
      event: event(0),
      content: ReadingHistoryContent(
        text: "Started before the clear", authorName: nil, authorHandle: nil, kinds: [.text]),
      startedAt: now.addingTimeInterval(-10))
    try await seen.readingHistory.delete(nil, owner: owner, now: now.addingTimeInterval(-5))
    let late = SeenHistoryObservation(
      event: event(1),
      content: ReadingHistoryContent(
        text: "Started after the clear", authorName: nil, authorHandle: nil, kinds: [.text]),
      startedAt: now.addingTimeInterval(-1))
    let unseen = SeenHistoryObservation(event: event(2), content: nil, startedAt: nil)
    let worker = await database.readingWorker()
    let before = await worker.commitCount
    #expect(try await seen.observe([early, late, unseen]).count == 3)
    #expect(await worker.commitCount == before + 1)
    let entries = try await seen.readingHistory.read(owner: owner, now: now).entries
    #expect(entries.map(\.id.postID) == ["post-1"])
    #expect(try await seen.snapshot(owner: owner).occurrences.count == 3)
  }

  @Test func aBatchCapacityFailureRollsBackBothStoresAndTheirInMemoryCounters() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(
      persistence: database,
      policy: SeenPolicy(
        retention: 100, cleanupInterval: 10, maximumOccurrences: 1, maximumEvents: 1))
    let ticket = try #require(try await seen.readingHistory.ticket(owner: owner, startedAt: now))
    let batch = [0, 1].map {
      SeenHistoryObservation(event: event($0), content: nil, ticket: ticket)
    }
    await #expect(throws: SeenError.capacity) { try await seen.observe(batch) }
    #expect(try await seen.snapshot(owner: owner).occurrences.isEmpty)
    #expect(try await seen.readingHistory.read(owner: owner, now: now).entries.isEmpty)
    #expect(try await seen.observe([batch[0]]).first?.observationOrder == 1)
    #expect(try await seen.snapshot(owner: owner).occurrences.count == 1)
    #expect(try await seen.readingHistory.read(owner: owner, now: now).entries.count == 1)
  }

  @Test func concurrentFacadeInitializationSharesGenerationGuards() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try SeenStore(persistence: database)
    let b = try SeenStore(persistence: database)
    async let first = a.snapshot(owner: owner)
    async let second = b.snapshot(owner: owner)
    _ = try await (first, second)
    await a.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: SeenError.superseded) { try await b.observe(event(0)) }
  }

  @MainActor private func installMediaRows(_ database: PersistenceActor, root: URL) throws {
    let context = ModelContext(database.modelContainer)
    context.autosaveEnabled = false
    let bytes = Data("shared bytes".utf8)
    let hash = MediaCacheFiles.digest(bytes)
    let namespace = MediaByteKey(scope: .publicResource, resource: "", variant: "").namespaceDigest
    try MediaCacheFiles(root: root).write(bytes, namespace: namespace, blob: hash)
    for index in 0..<20_000 {
      let key = MediaByteKey(scope: .publicResource, resource: "seed-\(index)", variant: "original")
      context.insert(
        MediaCacheEntry(
          key: key.digest, namespace: namespace, blob: hash, byteCount: Int64(bytes.count),
          storedAt: now, expiresAt: now.addingTimeInterval(60), accessOrder: Int64(index + 1)))
    }
    try context.save()
  }
  @Test func cleanupReadsTheIndexOnceAndRetentionWithoutOrphansKeepsTheBudget() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root)
    for name in ["a", "b"] {
      try await cache.store(
        Data("bytes-\(name)".utf8),
        for: MediaByteKey(scope: .publicResource, resource: name, variant: "original"))
    }
    let worker = await database.mediaWorker()
    let scans = await worker.fullMediaScans
    let cleanup = try await cache.cleanup(force: true)
    #expect(cleanup.removedEntries == 0 && cleanup.indexedBytes == 14)
    #expect(await worker.fullMediaScans == scans + 1)
    // Only the public namespace exists, so retention finds nothing and the budget survives.
    try await cache.retainAccounts([])
    try await cache.store(
      Data("bytes-c".utf8),
      for: MediaByteKey(scope: .publicResource, resource: "c", variant: "original"))
    #expect(await worker.fullMediaScans == scans + 1)
  }

  @Test func twentyThousandMediaRowsNeedOneBootstrapAndBoundedEvictionFetches() async throws {

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(inMemory: true)
    try await installMediaRows(database, root: root)
    let cache = try MediaDiskCache(persistence: database, root: root)
    let first = MediaByteKey(scope: .publicResource, resource: "new-a", variant: "original")
    let second = MediaByteKey(scope: .publicResource, resource: "new-b", variant: "original")
    try await cache.store(Data("new bytes".utf8), for: first)
    try await cache.store(Data("new bytes".utf8), for: second)
    let worker = await database.mediaWorker()
    let scans = await worker.fullMediaScans
    let fetches = await worker.evictionFetches
    let commits = await worker.mediaCommits
    #expect(scans == 1 && fetches == 2 && commits == 2)
    for _ in 0..<100 { #expect(try await cache.load(first)?.data == Data("new bytes".utf8)) }
    let afterHits = await worker.mediaCommits
    let afterScans = await worker.fullMediaScans
    #expect(afterHits == commits && afterScans == scans)
    try await cache.flushAccesses()
    let afterFlush = await worker.mediaCommits
    #expect(afterFlush == commits + 1)
  }

  @MainActor private func mainActorDatabase() async throws -> PersistenceActor {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    return PersistenceActor(modelContainer: container)
  }

  @Test(.serialized, arguments: [false, true])
  func blockedMediaFileIOAllowsAnAccountTransactionOnItsOwnExecutor(createdOnMain: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database =
      try await createdOnMain ? mainActorDatabase() : PersistenceActor.open(inMemory: true)
    let gate = DispatchSemaphore(value: 0)
    let finishedWaiting = Mutex(false)
    let started = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var starts = started.stream.makeAsyncIterator()
    let cache = try MediaDiskCache(
      persistence: database, root: root,
      writer: AtomicCacheFile { bytes, url in
        started.continuation.yield(Thread.isMainThread)
        // Only a deadlock watchdog; successful synchronization uses the explicit gate.
        let result = gate.wait(timeout: .now() + 30)
        finishedWaiting.withLock { $0 = true }
        guard result == .success else { throw CocoaError(.fileWriteUnknown) }
        try AtomicCacheFile.writeStage(bytes, url)
      }, beforeIndexCommit: {})
    let work = Task {
      try await cache.store(
        Data("synthetic bytes".utf8),
        for: MediaByteKey(scope: .publicResource, resource: "blocked", variant: "original"))
    }
    guard let ranOnMain = await starts.next() else { throw CocoaError(.fileWriteUnknown) }
    #expect(!ranOnMain)
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    #expect(try await database.pendingLogins().count == 1)
    #expect(!finishedWaiting.withLock { $0 })
    gate.signal()
    _ = try await work.value
    try await database.rollbackLogin(contextID: context)
  }
}

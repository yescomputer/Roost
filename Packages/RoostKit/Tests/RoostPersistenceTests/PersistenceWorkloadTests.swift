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
    let worker = try await database.readingWorker()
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
    let worker = try await database.readingWorker()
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

  private func installMediaRows(_ cache: MediaDiskCache, root: URL) async throws {
    let bytes = Data("shared bytes".utf8)
    try await cache.worker.seedSharedBlobEntries(
      cacheRoot: root, scope: .publicResource, data: bytes, count: 20_000, storedAt: now,
      expiresAt: now.addingTimeInterval(60))
  }
  @Test func cleanupPreservesIndexedBytesAndRetentionWithoutOrphansKeepsTheBudget() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root)
    for name in ["a", "b"] {
      try await cache.store(
        Data("bytes-\(name)".utf8),
        for: MediaByteKey(scope: .publicResource, resource: name, variant: "original"))
    }
    let cleanup = try await cache.cleanup(force: true)
    #expect(cleanup.removedEntries == 0 && cleanup.indexedBytes == 14)
    try await cache.retainAccounts([])
    try await cache.store(
      Data("bytes-c".utf8),
      for: MediaByteKey(scope: .publicResource, resource: "c", variant: "original"))
    let budget = try await cache.worker.indexedBudget(cacheRoot: root)
    #expect(budget.count == 3 && budget.bytes == 21)
  }

  @Test func twentyThousandMediaRowsUseSqlBudgetWithoutPerHitCommits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root)
    try await installMediaRows(cache, root: root)
    let start = ContinuousClock.now
    let initialBudget = try await cache.worker.indexedBudget(cacheRoot: root)
    let elapsed = ContinuousClock.now - start
    #expect(initialBudget.count == 20_000)
    #expect(initialBudget.bytes == Int64(Data("shared bytes".utf8).count))
    // Cold SQL budget aggregation over 20,000 deduplicated rows must stay well under 20 ms.
    #expect(elapsed < .milliseconds(200))

    let first = MediaByteKey(scope: .publicResource, resource: "new-a", variant: "original")
    let second = MediaByteKey(scope: .publicResource, resource: "new-b", variant: "original")
    try await cache.store(Data("new bytes".utf8), for: first)
    try await cache.store(Data("new bytes".utf8), for: second)
    let commits = await cache.worker.mediaCommits
    #expect(commits == 2)
    for _ in 0..<100 { #expect(try await cache.load(first)?.data == Data("new bytes".utf8)) }
    let afterHits = await cache.worker.mediaCommits
    #expect(afterHits == commits)
    try await cache.flushAccesses()
    let afterFlush = await cache.worker.mediaCommits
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

import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

private actor ReadPauseGate {
  private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
  private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
  private var enteredCount = 0
  private var releasedCount = 0
  private var closed = false
  private var observedMainThread: [Bool] = []

  func pause(onMainThread: Bool) async {
    observedMainThread.append(onMainThread)
    enteredCount += 1
    if !enteredContinuations.isEmpty {
      let waiters = enteredContinuations
      enteredContinuations.removeAll()
      for waiter in waiters { waiter.resume() }
    }
    if closed { return }
    if releasedCount > 0 {
      releasedCount -= 1
      return
    }
    await withCheckedContinuation { continuation in
      releaseContinuations.append(continuation)
    }
  }

  func waitUntilEntered(count: Int = 1) async {
    while enteredCount < count {
      await withCheckedContinuation { continuation in
        enteredContinuations.append(continuation)
      }
    }
  }

  func releaseNext() {
    if !releaseContinuations.isEmpty {
      let waiter = releaseContinuations.removeFirst()
      waiter.resume()
    } else {
      releasedCount += 1
    }
  }

  func close() {
    closed = true
    let waiters = releaseContinuations
    releaseContinuations.removeAll()
    for waiter in waiters { waiter.resume() }
  }

  func mainThreadObservations() -> [Bool] {
    observedMainThread
  }
}

struct ReadingHistoryConcurrentReadTests {
  private let a = AccountRef(id: AccountID(userID: "concurrent-a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "concurrent-b"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func event(
    _ post: String, owner: AccountRef? = nil, date: Date? = nil, position: String = "one"
  ) -> SeenObservation {
    let owner = owner ?? a
    return SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(
          query: QueryIdentity(account: owner.id, timeline: .home), entryID: position + post),
        post: PostIdentity(postID: post), sortIndex: position),
      observedAt: date ?? now)
  }

  private func content(_ text: String, kinds: Set<ReadingHistoryKind> = [.text])
    -> ReadingHistoryContent
  {
    ReadingHistoryContent(
      text: text, authorName: "Author", authorHandle: "author", kinds: kinds)
  }

  private func record(
    _ post: String, text: String, owner: AccountRef? = nil, date: Date? = nil, seen: SeenStore
  ) async throws {
    let owner = owner ?? a
    let observedAt = date ?? now
    let observation = event(post, owner: owner, date: observedAt)
    let ticket = try #require(
      try await seen.readingHistory.ticket(
        owner: owner, startedAt: observedAt.addingTimeInterval(-1)))
    let receipt = try await seen.observe(observation)
    try await seen.readingHistory.record(
      observation, receipt: receipt, content: content(text), ticket: ticket)
  }

  private func recordBatch(
    _ items: [(post: String, date: Date, text: String)], owner: AccountRef? = nil, seen: SeenStore
  ) async throws {
    let owner = owner ?? a
    let ticket = try #require(
      try await seen.readingHistory.ticket(owner: owner, startedAt: now.addingTimeInterval(-1)))
    for start in stride(from: 0, to: items.count, by: 200) {
      let end = min(start + 200, items.count)
      let batch = items[start..<end].map { item in
        SeenHistoryObservation(
          event: event(item.post, owner: owner, date: item.date),
          content: content(item.text), ticket: ticket)
      }
      _ = try await seen.observe(batch)
    }
  }

  @Test
  func offloadedSearchAndLargeEntriesDoNotBlockTicketOrExposureAndSmallReadsStaySerial()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("concurrent-reads.store")
    let database = try await PersistenceActor.open(url: url)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    let count = ReadingPersistenceActor.historyLookupChunkSize + 10
    let items = (0..<count).map { index in
      (post: "p-\(index)", date: now, text: index == 42 ? "中文 needle 命中" : "body-\(index)")
    }
    try await recordBatch(items, owner: a, seen: seen)

    let worker = await database.readingWorker()
    let smallPosts = (0..<ReadingPersistenceActor.historyLookupChunkSize).map {
      PostIdentity(postID: "p-\($0)")
    }
    #expect(try await history.read(owner: a, now: now).entries.count == 50)
    #expect(
      try await history.read(owner: a, query: .init(text: "   "), now: now).entries.count == 50)
    #expect(try await history.entries(smallPosts, owner: a, now: now).count == smallPosts.count)
    #expect(await worker.historyOffloadedReadAttempts == 0)

    let searchGate = ReadPauseGate()
    defer { Task { await searchGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await searchGate.pause(onMainThread: onMain)
        }
      }))

    let searchTask = Task {
      try await history.read(owner: a, query: .init(text: "needle"), now: now)
    }
    await searchGate.waitUntilEntered(count: 1)

    // Both ticket and exposure-only writes proceed while the search read is paused off-actor.
    let ticketDuringSearch = try await history.ticket(owner: a, startedAt: now)
    #expect(ticketDuringSearch != nil)
    let exposureDuringSearch = try await seen.observe(event("exposure-during-search"))
    #expect(!exposureDuringSearch.duplicate)

    try await record("other", text: "needle", owner: b, seen: seen)
    await searchGate.releaseNext()
    let searchPage = try await searchTask.value
    #expect(searchPage.entries.map(\.id.postID) == ["p-42"])
    #expect(await searchGate.mainThreadObservations() == [false])
    #expect(await worker.historyOffloadedReadAttempts == 1)
    #expect(await worker.historyReadFallbackCount == 0)

    let entriesGate = ReadPauseGate()
    defer { Task { await entriesGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterEntriesChunk: { attempt, chunkIndex, onMain in
        if attempt == 0 && chunkIndex == 0 {
          await entriesGate.pause(onMainThread: onMain)
        }
      }))

    let allPosts = (0..<count).map { PostIdentity(postID: "p-\($0)") }
    let entriesTask = Task {
      try await history.entries(allPosts, owner: a, now: now)
    }
    await entriesGate.waitUntilEntered(count: 1)

    let ticketDuringEntries = try await history.ticket(owner: a, startedAt: now)
    #expect(ticketDuringEntries != nil)
    let exposureDuringEntries = try await seen.observe(event("exposure-during-entries"))
    #expect(!exposureDuringEntries.duplicate)

    try await recordBatch([("p-42", now, "other account")], owner: b, seen: seen)
    await entriesGate.releaseNext()
    let loadedEntries = try await entriesTask.value
    #expect(loadedEntries.map(\.id.postID) == allPosts.map(\.postID))
    #expect(await entriesGate.mainThreadObservations() == [false])
    #expect(await worker.historyOffloadedReadAttempts == 2)
    #expect(await worker.historyReadFallbackCount == 0)
  }

  @Test func deleteAndStatusErasureDuringSearchNeverReturnDeletedBodies() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    try await record("erased", text: "secret-one", seen: seen)
    try await record("status-deleted", text: "secret-two", seen: seen)

    let worker = await database.readingWorker()

    // 1. User delete during an offloaded search discards stale attempt-0 hits and retries.
    let deleteGate = ReadPauseGate()
    defer { Task { await deleteGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await deleteGate.pause(onMainThread: onMain)
        }
      }))

    let deleteSearch = Task {
      try await history.read(owner: a, query: .init(text: "secret-one"), now: now)
    }
    await deleteGate.waitUntilEntered(count: 1)
    try await history.delete(
      PostIdentity(postID: "erased"), owner: a, now: now.addingTimeInterval(1))
    await deleteGate.releaseNext()

    let afterDelete = try await deleteSearch.value
    #expect(afterDelete.entries.isEmpty)
    #expect(await worker.historyOffloadedReadAttempts == 2)

    // 2. Status -> .deleted during an offloaded search never returns the erased body.
    let statusGate = ReadPauseGate()
    defer { Task { await statusGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await statusGate.pause(onMainThread: onMain)
        }
      }))

    let statusSearch = Task {
      try await history.read(owner: a, query: .init(text: "secret-two"), now: now)
    }
    await statusGate.waitUntilEntered(count: 1)
    try await history.updateStatuses([PostIdentity(postID: "status-deleted"): .deleted], owner: a)
    await statusGate.releaseNext()

    let afterStatus = try await statusSearch.value
    #expect(afterStatus.entries.isEmpty)
    #expect(await worker.historyOffloadedReadAttempts == 4)
  }

  @Test func retentionChangeWithCursorAndTTLBatchCleanupInvalidateInFlightSearch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("ttl-search.store")
    let database = try await PersistenceActor.open(url: url)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    for id in ["m1", "m2", "m3"] {
      try await record(id, text: "paged-needle \(id)", seen: seen)
    }
    let firstPage = try await history.read(
      owner: a, query: .init(text: "paged-needle"), limit: 2, now: now)
    let cursor = try #require(firstPage.next)

    let worker = await database.readingWorker()
    let retentionGate = ReadPauseGate()
    defer { Task { await retentionGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await retentionGate.pause(onMainThread: onMain)
        }
      }))

    let cursorSearch = Task {
      try await history.read(
        owner: a, query: .init(text: "paged-needle"), cursor: cursor, limit: 2, now: now)
    }
    await retentionGate.waitUntilEntered(count: 1)
    try await history.setRetention(days: 7, owner: a, now: now.addingTimeInterval(1))
    await retentionGate.releaseNext()

    await #expect(throws: ReadingHistoryError.changed) {
      _ = try await cursorSearch.value
    }

    // Seed an entry for `b` visible at `now` (80 days old) that batch TTL cleanup deletes at
    // `now + 15 days` without incrementing `commitCount`.
    let expiringDate = now.addingTimeInterval(-80 * 86_400)
    try await record("expiring", text: "ttl-needle", owner: b, date: expiringDate, seen: seen)

    let cleanupGate = ReadPauseGate()
    defer { Task { await cleanupGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await cleanupGate.pause(onMainThread: onMain)
        }
      }))

    let ttlSearch = Task {
      try await history.read(owner: b, query: .init(text: "ttl-needle"), now: now)
    }
    await cleanupGate.waitUntilEntered(count: 1)
    let commitsBeforeCleanup = await worker.commitCount
    try await history.cleanup(owner: b, now: now.addingTimeInterval(15 * 86_400))
    #expect(await worker.commitCount == commitsBeforeCleanup)
    await cleanupGate.releaseNext()

    let afterTTL = try await ttlSearch.value
    #expect(afterTTL.entries.isEmpty)
  }

  @Test func multiChunkEntriesRetriesInsteadOfMixingChunksAcrossConcurrentWrite() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    let count = ReadingPersistenceActor.historyLookupChunkSize + 10
    let items = (0..<count).map { index in (post: "p-\(index)", date: now, text: "body-\(index)") }
    try await recordBatch(items, owner: a, seen: seen)

    let worker = await database.readingWorker()
    let gate = ReadPauseGate()
    defer { Task { await gate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterEntriesChunk: { attempt, chunkIndex, onMain in
        if attempt == 0 && chunkIndex == 0 {
          await gate.pause(onMainThread: onMain)
        }
      }))

    let requested = (0..<count).map { PostIdentity(postID: "p-\($0)") }
    let readTask = Task {
      try await history.entries(requested, owner: a, now: now)
    }
    await gate.waitUntilEntered(count: 1)

    // Chunk 0 already read p-0 and p-1 as .saved; mutate both chunks before chunk 1 executes.
    let secondChunkPost = PostIdentity(postID: "p-\(count - 1)")
    try await history.updateStatuses(
      [PostIdentity(postID: "p-0"): .deleted, secondChunkPost: .deleted], owner: a)
    try await history.delete(PostIdentity(postID: "p-1"), owner: a, now: now.addingTimeInterval(1))
    await gate.releaseNext()

    let entries = try await readTask.value
    let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id.postID, $0) })
    #expect(entries.count == count - 1)
    #expect(byID["p-1"] == nil)
    #expect(byID["p-0"]?.status == .deleted && byID["p-0"]?.content == nil)
    #expect(byID["p-\(count - 1)"]?.status == .deleted && byID["p-\(count - 1)"]?.content == nil)
    #expect(byID["p-2"]?.status == .saved && byID["p-2"]?.content?.text == "body-2")
    #expect(await worker.historyOffloadedReadAttempts == 2)
    #expect(await worker.historyReadFallbackCount == 0)
  }

  @Test func sessionAdvanceAccountRemovalAndCancellationRejectInFlightReads() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    let count = ReadingPersistenceActor.historyLookupChunkSize + 5
    let items = (0..<count).map { index in (post: "p-\(index)", date: now, text: "shared-needle") }
    try await recordBatch(items, owner: a, seen: seen)
    try await record("b-post", text: "shared-needle", owner: b, seen: seen)

    let worker = await database.readingWorker()

    // 1. Cancellation during an offloaded search fails with CancellationError without retrying.
    let cancelGate = ReadPauseGate()
    defer { Task { await cancelGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await cancelGate.pause(onMainThread: onMain)
        }
      }))

    let cancelledTask = Task {
      try await history.read(owner: a, query: .init(text: "shared-needle"), now: now)
    }
    await cancelGate.waitUntilEntered(count: 1)
    cancelledTask.cancel()
    await cancelGate.releaseNext()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledTask.value
    }
    #expect(await worker.historyOffloadedReadAttempts == 1)

    // 2. Advancing session generation during an offloaded search rejects stale owner.
    let sessionGate = ReadPauseGate()
    defer { Task { await sessionGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { attempt, onMain in
        if attempt == 0 {
          await sessionGate.pause(onMainThread: onMain)
        }
      }))

    let sessionTask = Task {
      try await history.read(owner: a, query: .init(text: "shared-needle"), now: now)
    }
    await sessionGate.waitUntilEntered(count: 1)
    await history.synchronize(AccountRef(id: a.id, sessionGeneration: 2))
    await sessionGate.releaseNext()
    await #expect(throws: ReadingHistoryError.superseded) {
      _ = try await sessionTask.value
    }

    // 3. Account removal during a large batch entries read rejects the removed account.
    let aGen2 = AccountRef(id: a.id, sessionGeneration: 2)
    let removalGate = ReadPauseGate()
    defer { Task { await removalGate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterEntriesChunk: { attempt, chunkIndex, onMain in
        if attempt == 0 && chunkIndex == 0 {
          await removalGate.pause(onMainThread: onMain)
        }
      }))

    let allPosts = (0..<count).map { PostIdentity(postID: "p-\($0)") }
    let removalTask = Task {
      try await history.entries(allPosts, owner: aGen2, now: now)
    }
    await removalGate.waitUntilEntered(count: 1)
    try await history.retainAccounts([b.id])
    await removalGate.releaseNext()
    await #expect(throws: ReadingHistoryError.superseded) {
      _ = try await removalTask.value
    }
  }

  @Test func continuousWritesExhaustRetryBudgetAndFallBackToSerialPath() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory

    try await record("seed", text: "fallback-needle", seen: seen)

    let worker = await database.readingWorker()
    let gate = ReadPauseGate()
    defer { Task { await gate.close() } }
    await worker.setHistoryReadHooks(
      .init(afterSearchFetch: { _, onMain in
        await gate.pause(onMainThread: onMain)
      }))

    let searchTask = Task {
      try await history.read(owner: a, query: .init(text: "fallback-needle"), now: now)
    }
    for step in 1...ReadingPersistenceActor.maxOffloadedReadAttempts {
      await gate.waitUntilEntered(count: step)
      try await record("extra-\(step)", text: "fallback-needle", seen: seen)
      await gate.releaseNext()
    }

    let page = try await searchTask.value
    #expect(
      await worker.historyOffloadedReadAttempts == ReadingPersistenceActor.maxOffloadedReadAttempts)
    #expect(await worker.historyReadFallbackCount == 1)
    #expect(page.entries.map(\.id.postID) == ["extra-3", "extra-2", "extra-1", "seed"])
  }
}

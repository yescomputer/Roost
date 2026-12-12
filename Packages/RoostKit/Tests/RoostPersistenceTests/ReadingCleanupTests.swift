import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct ReadingCleanupTests {
  private let a = AccountRef(id: AccountID(userID: "cleanup-a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "cleanup-b"), sessionGeneration: 1)
  private let base = Date(timeIntervalSince1970: 1_800_000_000)
  private let day: TimeInterval = 86_400

  private var cleanupNow: Date { base.addingTimeInterval(90 * day) }

  private func policy(maxOccurrences: Int = 10, maxEvents: Int = 20) -> SeenPolicy {
    SeenPolicy(
      retention: 90 * day, cleanupInterval: day,
      maximumOccurrences: maxOccurrences, maximumEvents: maxEvents)
  }

  private func event(_ post: String, owner: AccountRef, at date: Date) -> SeenObservation {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let occurrence = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "entry-" + post),
      post: PostIdentity(postID: post), sortIndex: "one")
    return SeenObservation(owner: owner, occurrence: occurrence, observedAt: date)
  }

  private func recordBoth(
    _ post: String, owner: AccountRef, at date: Date, seen: SeenStore
  ) async throws {
    let observation = event(post, owner: owner, at: date)
    let ticket = try #require(
      try await seen.readingHistory.ticket(
        owner: owner, startedAt: date.addingTimeInterval(-1)))
    let receipt = try await seen.observe(observation)
    try await seen.readingHistory.record(
      observation, receipt: receipt,
      content: ReadingHistoryContent(
        text: "body-\(post)", authorName: nil, authorHandle: nil, kinds: [.text]),
      ticket: ticket)
  }

  @MainActor
  private func deleteMetadata(in container: ModelContainer, accountKey: String) throws {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    for row in try context.fetch(
      FetchDescriptor<SeenSequenceRecord>(predicate: #Predicate { $0.accountKey == accountKey }))
    {
      context.delete(row)
    }
    for row in try context.fetch(
      FetchDescriptor<ReadingHistoryPolicyRecord>(
        predicate: #Predicate { $0.accountKey == accountKey }))
    {
      context.delete(row)
    }
    try context.save()
  }

  @Test func sqliteCleanupPreservesBoundariesAccountsCachesRepeatedPassesAndReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("cleanup.store")
    let testPolicy = policy(maxOccurrences: 3, maxEvents: 4)

    do {
      let database = try await PersistenceActor.open(url: url)
      let seen = try SeenStore(persistence: database, policy: testPolicy)
      let history = seen.readingHistory

      try await recordBoth("expired", owner: a, at: base.addingTimeInterval(-1), seen: seen)
      try await recordBoth("boundary", owner: a, at: base, seen: seen)
      try await recordBoth("reexposed", owner: a, at: base.addingTimeInterval(-1), seen: seen)
      try await recordBoth("reexposed", owner: a, at: base.addingTimeInterval(10), seen: seen)
      try await recordBoth("other-expired", owner: b, at: base.addingTimeInterval(-10), seen: seen)

      // Warm reads and in-memory caches before cleanup.
      #expect(try await seen.snapshot(owner: a).occurrences.count == 3)
      #expect(try await history.read(owner: a, now: base).entries.count == 3)
      let worker = await database.readingWorker()
      #expect(await worker.seenCapacity[a.id] != nil)
      #expect(await worker.seenCapacity[b.id] != nil)
      #expect(await worker.historyCounts[a.id] == 3)
      #expect(await worker.historyCounts[b.id] == 1)

      let cleaned = try await seen.cleanup(owner: a, now: cleanupNow)
      #expect(cleaned == SeenCleanup(occurrences: 1, events: 2, skipped: false))
      #expect(await worker.seenCapacity[a.id] == nil)
      #expect(await worker.seenCapacity[b.id] != nil)

      try await history.cleanup(owner: a, now: cleanupNow)
      #expect(await worker.historyCounts[a.id] == nil)
      #expect(await worker.historyCounts[b.id] == 1)

      #expect(
        try await seen.snapshot(owner: a).occurrences.map(\.identity.post.postID)
          == ["reexposed", "boundary"])
      #expect(
        try await history.read(owner: a, now: cleanupNow).entries.map(\.id.postID)
          == ["reexposed", "boundary"])
      #expect(
        try await seen.snapshot(owner: b).occurrences.map(\.identity.post.postID)
          == ["other-expired"])
      #expect(
        try await history.read(owner: b, now: base).entries.map(\.id.postID) == ["other-expired"])

      // Capacity cache was invalidated and deleted keys can be observed again monotonically.
      let reobserved = try await seen.observe(
        event("expired", owner: a, at: cleanupNow.addingTimeInterval(1)))
      #expect(reobserved.observationOrder == 5)
      try await history.cleanup(owner: a, now: cleanupNow)

      // Repeated cleanup within interval skips; force and clock rollback do not skip.
      #expect(
        try await seen.cleanup(owner: a, now: cleanupNow.addingTimeInterval(10))
          == SeenCleanup(occurrences: 0, events: 0, skipped: true))
      // Force a pass at the original cutoff. Only moving it forward expires "boundary",
      // while the second observation of "reexposed" is exactly at the new cutoff.
      #expect(
        try await seen.cleanup(owner: a, now: cleanupNow, force: true)
          == SeenCleanup(occurrences: 0, events: 0, skipped: false))
      #expect(
        try await seen.cleanup(owner: a, now: cleanupNow.addingTimeInterval(10), force: true)
          == SeenCleanup(occurrences: 1, events: 1, skipped: false))
      #expect(
        try await seen.snapshot(owner: a).occurrences.map(\.identity.post.postID)
          == ["expired", "reexposed"])
      let rolledBack = cleanupNow.addingTimeInterval(-5)
      #expect(
        try await seen.cleanup(owner: a, now: rolledBack)
          == SeenCleanup(occurrences: 0, events: 0, skipped: false))
      #expect(
        try await seen.cleanup(owner: a, now: rolledBack.addingTimeInterval(2))
          == SeenCleanup(occurrences: 0, events: 0, skipped: true))
    }

    let reopened = try await PersistenceActor.open(url: url)
    let seen = try SeenStore(persistence: reopened, policy: testPolicy)
    #expect(
      try await seen.snapshot(owner: a).occurrences.map(\.identity.post.postID)
        == ["expired", "reexposed"])
    #expect(
      try await seen.readingHistory.read(owner: a, now: cleanupNow).entries.map(\.id.postID)
        == ["reexposed", "boundary"])
    #expect(
      try await seen.snapshot(owner: b).occurrences.map(\.identity.post.postID)
        == ["other-expired"])
    #expect(
      try await seen.cleanup(owner: a, now: cleanupNow.addingTimeInterval(-3))
        == SeenCleanup(occurrences: 0, events: 0, skipped: true))
    let next = try await seen.observe(
      event("boundary", owner: a, at: cleanupNow.addingTimeInterval(2)))
    #expect(next.observationOrder == 6)
  }

  @Test func sqliteEmptyStoreAndMissingSequenceRowPreserveHighWaterMark() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("missing-seq.store")
    let testPolicy = policy()

    do {
      let database = try await PersistenceActor.open(url: url)
      let seen = try SeenStore(persistence: database, policy: testPolicy)
      let history = seen.readingHistory

      // Empty tables succeed and schedule subsequent skip cleanly.
      #expect(
        try await seen.cleanup(owner: a, now: base)
          == SeenCleanup(occurrences: 0, events: 0, skipped: false))
      #expect(
        try await seen.cleanup(owner: a, now: base.addingTimeInterval(10))
          == SeenCleanup(occurrences: 0, events: 0, skipped: true))
      try await history.cleanup(owner: a, now: base)
      try await history.cleanup(owner: a, now: base)
      #expect(try await seen.observe(event("first", owner: a, at: base)).observationOrder == 1)

      // Seed expired rows for b, then remove its sequence and policy metadata rows.
      for id in ["old-1", "old-2", "old-3"] {
        try await recordBoth(id, owner: b, at: base.addingTimeInterval(-5), seen: seen)
      }
      try await deleteMetadata(in: database.modelContainer, accountKey: b.id.storageKey)
    }

    do {
      let reopened = try await PersistenceActor.open(url: url)
      let seen = try SeenStore(persistence: reopened, policy: testPolicy)
      let cleaned = try await seen.cleanup(owner: b, now: cleanupNow)
      #expect(cleaned == SeenCleanup(occurrences: 3, events: 3, skipped: false))
      try await seen.readingHistory.cleanup(owner: b, now: cleanupNow)
      #expect(try await seen.snapshot(owner: b).occurrences.isEmpty)
      #expect(try await seen.readingHistory.read(owner: b, now: cleanupNow).entries.isEmpty)
    }

    let finalStore = try SeenStore(
      persistence: await PersistenceActor.open(url: url), policy: testPolicy)
    let after = try await finalStore.observe(event("fresh", owner: b, at: cleanupNow))
    #expect(after.observationOrder == 4)
  }

  @Test func sqliteCancellationAndMidFlightFailureInvalidateCachesAndRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("failure.store")
    let testPolicy = policy()

    let database = try await PersistenceActor.open(url: url)
    let seen = try SeenStore(persistence: database, policy: testPolicy)
    let history = seen.readingHistory

    try await recordBoth("expired", owner: a, at: base.addingTimeInterval(-5), seen: seen)
    try await recordBoth("fresh", owner: a, at: base.addingTimeInterval(10), seen: seen)
    try await recordBoth("other-expired", owner: b, at: base.addingTimeInterval(-5), seen: seen)

    // Pre-cancelled cleanup throws without deleting rows or advancing lastCleanup.
    let preCancelSeen: (any Error)? = await withTaskGroup(of: (any Error)?.self) { group in
      group.cancelAll()
      group.addTask {
        do {
          _ = try await seen.cleanup(owner: a, now: cleanupNow)
          return nil
        } catch {
          return error
        }
      }
      return await group.next() ?? nil
    }
    #expect(preCancelSeen is CancellationError)

    let preCancelHistory: (any Error)? = await withTaskGroup(of: (any Error)?.self) { group in
      group.cancelAll()
      group.addTask {
        do {
          try await history.cleanup(owner: a, now: cleanupNow)
          return nil
        } catch {
          return error
        }
      }
      return await group.next() ?? nil
    }
    #expect(preCancelHistory is CancellationError)
    #expect(try await seen.snapshot(owner: a).occurrences.count == 2)
    #expect(try await history.read(owner: a, now: base).entries.count == 2)

    // Mid-flight failure after occurrence batch delete leaves lastCleanup unchanged and retries.
    let worker = await database.readingWorker()
    await #expect(throws: CancellationError.self) {
      try await worker.cleanupSeen(
        owner: a, policy: testPolicy, now: cleanupNow, force: false,
        afterOccurrenceDelete: { throw CancellationError() })
    }
    #expect(await worker.seenCapacity.isEmpty)
    #expect(await worker.historyCounts.isEmpty)
    #expect(await worker.historyPolicies.isEmpty)

    let retriedSeen = try await seen.cleanup(owner: a, now: cleanupNow)
    #expect(retriedSeen == SeenCleanup(occurrences: 0, events: 1, skipped: false))
    #expect(
      try await seen.cleanup(owner: a, now: cleanupNow.addingTimeInterval(10))
        == SeenCleanup(occurrences: 0, events: 0, skipped: true))

    // Mid-flight failure after history batch delete clears caches and retries idempotently.
    #expect(try await history.read(owner: a, now: base).entries.count == 2)
    await #expect(throws: CancellationError.self) {
      try await worker.cleanupReadingHistory(
        owner: a, now: cleanupNow, afterDelete: { throw CancellationError() })
    }
    #expect(await worker.historyCounts.isEmpty)
    #expect(await worker.historyPolicies.isEmpty)
    try await history.cleanup(owner: a, now: cleanupNow)

    let reopened = try SeenStore(
      persistence: await PersistenceActor.open(url: url), policy: testPolicy)
    #expect(
      try await reopened.snapshot(owner: a).occurrences.map(\.identity.post.postID)
        == ["fresh"])
    #expect(
      try await reopened.readingHistory.read(owner: a, now: base).entries.map(\.id.postID)
        == ["fresh"])
    #expect(
      try await reopened.snapshot(owner: b).occurrences.map(\.identity.post.postID)
        == ["other-expired"])
    #expect(
      try await reopened.readingHistory.read(owner: b, now: base).entries.map(\.id.postID)
        == ["other-expired"])
    #expect(
      try await reopened.observe(event("next", owner: a, at: cleanupNow)).observationOrder
        == 3)
  }
}

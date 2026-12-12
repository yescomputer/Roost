import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct SeenHistoryBatchEvictionTests {
  private let a = AccountRef(id: AccountID(userID: "batch-a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "batch-b"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 1_800_000_000)

  private func observation(
    _ post: String, owner: AccountRef? = nil, id: UUID = UUID(), date: Date? = nil,
    position: String = "one"
  ) -> SeenObservation {
    let owner = owner ?? a
    return SeenObservation(
      id: id, owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(
          query: QueryIdentity(account: owner.id, timeline: .home), entryID: position + "-" + post),
        post: PostIdentity(postID: post), sortIndex: position),
      observedAt: date ?? now)
  }

  private func summary(_ text: String) -> ReadingHistoryContent {
    ReadingHistoryContent(
      text: text, authorName: "Author", authorHandle: "author", kinds: [.text])
  }

  @MainActor
  private func historyCount(for account: AccountID, in database: PersistenceActor) throws -> Int {
    let key = account.storageKey
    let context = ModelContext(database.modelContainer)
    return try context.fetchCount(
      FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
  }

  @MainActor
  private func seedHistory(
    account: AccountID, prefix: String, orders: ClosedRange<Int>,
    deletedOrders: Set<Int> = [], in database: PersistenceActor
  ) throws {
    let context = ModelContext(database.modelContainer)
    let encoder = JSONEncoder()
    let encodedSummary = try encoder.encode(summary("seeded"))
    let accountKey = account.storageKey
    var inserted = 0
    for order in orders {
      let post = PostIdentity(postID: "\(prefix)-\(order)")
      let row = ReadingHistoryRecord(
        accountKey: accountKey, postKey: "x:" + post.postID,
        identity: try encoder.encode(post), date: now, order: Int64(order))
      if deletedOrders.contains(order) {
        row.status = ReadingHistoryStatus.deleted.rawValue
      } else {
        row.content = encodedSummary
        row.status = ReadingHistoryStatus.saved.rawValue
      }
      context.insert(row)
      inserted += 1
      if inserted.isMultiple(of: 1000) { try context.save() }
    }
    try context.save()
  }

  @MainActor
  private func setSequence(
    account: AccountID, value: Int64, in database: PersistenceActor
  ) throws {
    let context = ModelContext(database.modelContainer)
    let key = account.storageKey
    var descriptor = FetchDescriptor<SeenSequenceRecord>(
      predicate: #Predicate { $0.accountKey == key })
    descriptor.fetchLimit = 1
    if let existing = try context.fetch(descriptor).first {
      existing.value = value
    } else {
      let sequence = SeenSequenceRecord(accountKey: key)
      sequence.value = value
      context.insert(sequence)
    }
    try context.save()
  }

  @Test @MainActor
  func fullCapacityBatchInsertRevisitDuplicateAndReopen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("seen.store")
    let cap = ReadingPersistenceActor.maximumHistoryRows

    let database = try await PersistenceActor.open(url: url)
    try setSequence(account: a.id, value: Int64(cap), in: database)
    try seedHistory(account: a.id, prefix: "old", orders: 1...cap, in: database)
    try seedHistory(account: b.id, prefix: "b", orders: 1...3, in: database)

    let seen = try SeenStore(persistence: database)
    let batchSize = 32
    let freshPosts = (1...batchSize).map { PostIdentity(postID: "fresh-\($0)") }
    let coldBatch = (1...batchSize).map { index in
      SeenHistoryObservation(
        event: observation("fresh-\(index)", owner: a, date: now),
        content: summary("cold-\(index)"), startedAt: now)
    }

    let freshReceipts = try await seen.observe(coldBatch)
    #expect(freshReceipts.map(\.observationOrder) == Array(Int64(cap + 1)...Int64(cap + batchSize)))
    #expect(freshReceipts.allSatisfy { !$0.duplicate })
    #expect(try historyCount(for: a.id, in: database) == cap)
    #expect(try historyCount(for: b.id, in: database) == 3)

    let coldEntries = try await seen.readingHistory.entries(freshPosts, owner: a, now: now)
    #expect(coldEntries.map(\.id) == freshPosts)
    #expect(coldEntries.map(\.observationOrder) == Array(Int64(cap + 1)...Int64(cap + batchSize)))
    let evictedOld = (1...batchSize).map { PostIdentity(postID: "old-\($0)") }
    #expect(try await seen.readingHistory.entries(evictedOld, owner: a, now: now).isEmpty)
    #expect(
      try await seen.readingHistory.entries(
        [PostIdentity(postID: "old-\(batchSize + 1)"), PostIdentity(postID: "old-\(cap)")],
        owner: a, now: now
      ).map(\.id.postID) == ["old-\(batchSize + 1)", "old-\(cap)"])

    let hotDate = now.addingTimeInterval(5)
    let hotBatch = (1...batchSize).map { index in
      SeenHistoryObservation(
        event: observation("fresh-\(index)", owner: a, date: hotDate),
        content: summary("hot-\(index)"), startedAt: now)
    }
    let revisitedReceipts = try await seen.observe(hotBatch)
    let expectedHotOrders = Array(Int64(cap + batchSize + 1)...Int64(cap + 2 * batchSize))
    #expect(revisitedReceipts.map(\.observationOrder) == expectedHotOrders)
    #expect(revisitedReceipts.allSatisfy { !$0.duplicate })
    #expect(try historyCount(for: a.id, in: database) == cap)

    let worker = await database.readingWorker()
    let commitsBeforeDuplicate = await worker.commitCount
    let duplicateReceipts = try await seen.observe(hotBatch)
    #expect(duplicateReceipts.allSatisfy { $0.duplicate })
    #expect(duplicateReceipts.map(\.observationOrder) == expectedHotOrders)
    #expect(await worker.commitCount == commitsBeforeDuplicate)

    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = try SeenStore(persistence: reopenedDatabase)
    #expect(try historyCount(for: a.id, in: reopenedDatabase) == cap)
    #expect(try historyCount(for: b.id, in: reopenedDatabase) == 3)

    let reopenedFresh = try await reopened.readingHistory.entries(freshPosts, owner: a, now: now)
    #expect(reopenedFresh.map(\.id) == freshPosts)
    #expect(reopenedFresh.map(\.observationOrder) == expectedHotOrders)
    #expect(reopenedFresh.map { $0.content?.text } == (1...batchSize).map { "hot-\($0)" })
    #expect(try await reopened.readingHistory.entries(evictedOld, owner: a, now: now).isEmpty)
    #expect(
      try await reopened.readingHistory.entries(
        [PostIdentity(postID: "old-\(batchSize + 1)")], owner: a, now: now
      ).count == 1)
    #expect(
      try await reopened.readingHistory.entries(
        (1...3).map { PostIdentity(postID: "b-\($0)") }, owner: b, now: now
      ).map(\.id.postID) == ["b-1", "b-2", "b-3"])
    let snapshot = try await reopened.snapshot(owner: a)
    #expect(snapshot.occurrences.count == batchSize)
    #expect(snapshot.occurrences.allSatisfy { $0.exposures == 2 })
  }

  @Test @MainActor
  func mixedOldUpdateExpiredDuplicateMultiAccountAndDirectRecordEviction() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("seen.store")
    let cap = ReadingPersistenceActor.maximumHistoryRows

    let bootstrapDB = try await PersistenceActor.open(url: url)
    let bootstrapSeen = try SeenStore(persistence: bootstrapDB)
    let expiredEvent = observation("expired-old", owner: a, date: now)
    let expiredReceipt = try await bootstrapSeen.observe(expiredEvent)
    #expect(expiredReceipt.observationOrder == 1)

    try setSequence(account: a.id, value: Int64(cap + 100), in: bootstrapDB)
    try seedHistory(
      account: a.id, prefix: "a", orders: 101...(cap + 100), deletedOrders: [105], in: bootstrapDB)
    try setSequence(account: b.id, value: Int64(cap), in: bootstrapDB)
    try seedHistory(account: b.id, prefix: "b", orders: 1...cap, in: bootstrapDB)

    let database = try await PersistenceActor.open(url: url)
    let seen = try SeenStore(persistence: database)
    let later = now.addingTimeInterval(10)
    let mixedBatch: [SeenHistoryObservation] = [
      SeenHistoryObservation(
        event: observation("a-101", owner: a, date: later),
        content: summary("revived-101"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-102", owner: a, date: later),
        content: summary("revived-102"), startedAt: now),
      SeenHistoryObservation(
        event: expiredEvent, content: summary("expired-should-evict"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-105", owner: a, date: later),
        content: summary("deleted-must-not-revive"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-new-1", owner: a, date: now),
        content: summary("a-new-1-v1"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-new-1", owner: a, date: later, position: "two"),
        content: summary("a-new-1-v2"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-new-2", owner: a, date: later),
        content: summary("a-new-2"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-new-3", owner: a, date: later),
        content: summary("a-new-3"), startedAt: now),
      SeenHistoryObservation(
        event: observation("a-new-4", owner: a, date: later),
        content: summary("a-new-4"), startedAt: now),
      SeenHistoryObservation(
        event: observation("b-1", owner: b, date: later),
        content: summary("b-revived-1"), startedAt: now),
      SeenHistoryObservation(
        event: observation("b-new-1", owner: b, date: later),
        content: summary("b-new-1"), startedAt: now),
      SeenHistoryObservation(
        event: observation("b-new-2", owner: b, date: later),
        content: summary("b-new-2"), startedAt: now),
    ]

    let receipts = try await seen.observe(mixedBatch)
    #expect(receipts[2].duplicate && receipts[2].observationOrder == 1)
    #expect(receipts[0].observationOrder == Int64(cap + 101))
    #expect(receipts[1].observationOrder == Int64(cap + 102))
    #expect(receipts[5].observationOrder == Int64(cap + 105))
    #expect(receipts[9].observationOrder == Int64(cap + 1))
    #expect(receipts[11].observationOrder == Int64(cap + 3))

    #expect(try historyCount(for: a.id, in: database) == cap)
    #expect(try historyCount(for: b.id, in: database) == cap)

    let aChecked = try await seen.readingHistory.entries(
      [
        PostIdentity(postID: "a-101"),
        PostIdentity(postID: "a-102"),
        PostIdentity(postID: "expired-old"),
        PostIdentity(postID: "a-103"),
        PostIdentity(postID: "a-104"),
        PostIdentity(postID: "a-105"),
        PostIdentity(postID: "a-106"),
        PostIdentity(postID: "a-107"),
        PostIdentity(postID: "a-new-1"),
        PostIdentity(postID: "a-new-2"),
        PostIdentity(postID: "a-new-3"),
        PostIdentity(postID: "a-new-4"),
      ], owner: a, now: later)
    #expect(
      aChecked.map(\.id.postID) == [
        "a-101", "a-102", "a-107", "a-new-1", "a-new-2", "a-new-3", "a-new-4",
      ])
    #expect(aChecked[0].observationOrder == Int64(cap + 101))
    #expect(aChecked[0].content?.text == "revived-101")
    #expect(aChecked[1].observationOrder == Int64(cap + 102))
    #expect(aChecked[1].content?.text == "revived-102")
    #expect(aChecked[3].observationOrder == Int64(cap + 105))
    #expect(aChecked[3].content?.text == "a-new-1-v2")

    let bChecked = try await seen.readingHistory.entries(
      [
        PostIdentity(postID: "b-1"),
        PostIdentity(postID: "b-2"),
        PostIdentity(postID: "b-3"),
        PostIdentity(postID: "b-4"),
        PostIdentity(postID: "b-new-1"),
        PostIdentity(postID: "b-new-2"),
      ], owner: b, now: later)
    #expect(bChecked.map(\.id.postID) == ["b-1", "b-4", "b-new-1", "b-new-2"])
    #expect(bChecked[0].observationOrder == Int64(cap + 1))
    #expect(bChecked[0].content?.text == "b-revived-1")

    let ticket = try #require(try await seen.readingHistory.ticket(owner: a, startedAt: now))
    try await seen.readingHistory.record(
      expiredEvent, receipt: expiredReceipt, content: summary("stale-direct"), ticket: ticket)
    #expect(try historyCount(for: a.id, in: database) == cap)
    #expect(
      try await seen.readingHistory.entries(
        [PostIdentity(postID: "expired-old"), PostIdentity(postID: "a-107")], owner: a, now: later
      ).map(\.id.postID) == ["a-107"])

    let directEvent = observation("a-direct", owner: a, date: later.addingTimeInterval(5))
    let directReceipt = try await seen.observe(directEvent)
    try await seen.readingHistory.record(
      directEvent, receipt: directReceipt, content: summary("direct"), ticket: ticket)
    #expect(try historyCount(for: a.id, in: database) == cap)
    #expect(
      try await seen.readingHistory.entries(
        [
          PostIdentity(postID: "a-107"), PostIdentity(postID: "a-108"),
          PostIdentity(postID: "a-direct"),
        ], owner: a, now: later
      ).map(\.id.postID) == ["a-108", "a-direct"])
  }

  @Test
  func sameBatchDuplicatesCrossAccountCollisionGenerationAndRollback() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("seen.store"))
    let seen = try SeenStore(persistence: database)

    _ = try await seen.observe([
      SeenHistoryObservation(
        event: observation("deleted-post", owner: a, date: now),
        content: summary("secret"), startedAt: now)
    ])
    try await seen.readingHistory.updateStatuses(
      [PostIdentity(postID: "deleted-post"): .deleted], owner: a)

    let dupEvent = observation("dup-post", owner: a, date: now)
    let later = now.addingTimeInterval(15)
    let occ1 = observation("occ-post", owner: a, date: now)
    let occ2 = observation("occ-post", owner: a, date: later)
    let deletedAgain = observation("deleted-post", owner: a, date: later)
    let receipts = try await seen.observe([
      SeenHistoryObservation(event: dupEvent, content: summary("dup-1"), startedAt: now),
      SeenHistoryObservation(event: dupEvent, content: summary("dup-2"), startedAt: now),
      SeenHistoryObservation(event: occ1, content: summary("occ-1"), startedAt: now),
      SeenHistoryObservation(event: occ2, content: summary("occ-2"), startedAt: now),
      SeenHistoryObservation(event: deletedAgain, content: summary("revived"), startedAt: now),
    ])
    #expect(receipts.map(\.duplicate) == [false, true, false, false, false])
    #expect(receipts.map(\.observationOrder) == [2, 2, 3, 4, 5])

    let snapshot = try await seen.snapshot(owner: a)
    let dupSeen = try #require(
      snapshot.occurrences.first { $0.identity.post == PostIdentity(postID: "dup-post") })
    #expect(dupSeen.exposures == 1 && dupSeen.observationOrder == 2)
    let occSeen = try #require(
      snapshot.occurrences.first { $0.identity.post == PostIdentity(postID: "occ-post") })
    #expect(
      occSeen.exposures == 2 && occSeen.observationOrder == 4 && occSeen.lastObservedAt == later)

    let historyEntries = try await seen.readingHistory.entries(
      [
        PostIdentity(postID: "dup-post"), PostIdentity(postID: "occ-post"),
        PostIdentity(postID: "deleted-post"),
      ], owner: a, now: later)
    #expect(historyEntries.count == 3)
    #expect(historyEntries[0].content?.text == "dup-1" && historyEntries[0].observationOrder == 2)
    #expect(historyEntries[1].content?.text == "occ-2" && historyEntries[1].observationOrder == 4)
    #expect(historyEntries[2].status == .deleted && historyEntries[2].content == nil)

    let sharedID = UUID()
    await #expect(throws: SeenError.wrongOwner) {
      _ = try await seen.observe([
        SeenHistoryObservation(
          event: observation("collide-a", owner: a, id: sharedID, date: later),
          content: summary("a"), startedAt: now),
        SeenHistoryObservation(
          event: observation("collide-b", owner: b, id: sharedID, date: later),
          content: summary("b"), startedAt: now),
      ])
    }
    #expect(
      try await seen.readingHistory.entries(
        [PostIdentity(postID: "collide-a")], owner: a, now: later
      ).isEmpty)
    #expect(try await seen.snapshot(owner: b).occurrences.isEmpty)

    await #expect(throws: SeenError.wrongOwner) {
      _ = try await seen.observe([
        SeenHistoryObservation(
          event: observation("b-persisted-rollback", owner: b, date: later),
          content: summary("b"), startedAt: now),
        SeenHistoryObservation(
          event: observation("b-stolen-id", owner: b, id: dupEvent.id, date: later),
          content: summary("b"), startedAt: now),
      ])
    }
    #expect(try await seen.snapshot(owner: b).occurrences.isEmpty)
    #expect(try await seen.readingHistory.read(owner: b, now: later).entries.isEmpty)

    let bGen2 = AccountRef(id: b.id, sessionGeneration: 2)
    await #expect(throws: SeenError.superseded) {
      _ = try await seen.observe([
        SeenHistoryObservation(
          event: observation("b-gen2", owner: bGen2, date: later),
          content: summary("gen2"), startedAt: now),
        SeenHistoryObservation(
          event: observation("b-gen1", owner: b, date: later),
          content: summary("gen1"), startedAt: now),
      ])
    }
    #expect(try await seen.snapshot(owner: bGen2).occurrences.isEmpty)
    #expect(try await seen.readingHistory.read(owner: bGen2, now: later).entries.isEmpty)

    let aTicket = try #require(try await seen.readingHistory.ticket(owner: a, startedAt: now))
    await #expect(throws: ReadingHistoryError.invalid) {
      _ = try await seen.observe([
        SeenHistoryObservation(
          event: observation("b-ticket-rollback", owner: bGen2, date: later),
          content: summary("ok"), startedAt: now),
        SeenHistoryObservation(
          event: observation("b-wrong-ticket", owner: bGen2, date: later),
          content: summary("bad"), ticket: aTicket),
      ])
    }
    #expect(try await seen.snapshot(owner: bGen2).occurrences.isEmpty)
    #expect(try await seen.readingHistory.read(owner: bGen2, now: later).entries.isEmpty)
  }
}

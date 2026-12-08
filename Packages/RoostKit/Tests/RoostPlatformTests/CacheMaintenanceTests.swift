import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

struct CacheMaintenanceTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private let start = Date(timeIntervalSince1970: 1_000)

  private func archive(_ text: String, query: QueryIdentity, at date: Date) async throws
    -> TimelineArchive
  {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: text), sortIndex: "opaque",
      content: .item(.label(text)))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: date)
    return try await store.archive(binding)
  }

  @Test func clearingRemovesPagesAndMediaButKeepsReadingHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let timelines = try TimelineFileCache(root: root)
    let media = try MediaDiskCache(persistence: database, root: root)
    let seen = try SeenStore(persistence: database)
    let maintenance = CacheMaintenance(timelines: timelines, media: media, seen: seen)
    #expect(await maintenance.usage() == 0)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let ticket = try await timelines.prepareWrite(query: query, owner: owner)
    try await timelines.write(archive("home", query: query, at: Date()), ticket: ticket)
    let publicKey = MediaByteKey(scope: .publicResource, resource: "fixture:a", variant: "orig")
    let privateKey = MediaByteKey(
      scope: .account(owner.id), resource: "fixture:b", variant: "orig")
    try await media.store(Data(repeating: 1, count: 4_000), for: publicKey)
    try await media.store(Data(repeating: 2, count: 4_000), for: privateKey, owner: owner)
    let occurrence = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "entry"), post: PostIdentity(postID: "seen"),
      sortIndex: "one")
    let observation = SeenObservation(owner: owner, occurrence: occurrence, observedAt: Date())
    let historyTicket = try #require(
      try await seen.readingHistory.ticket(owner: owner, startedAt: observation.observedAt))
    let receipt = try await seen.observe(observation)
    try await seen.readingHistory.record(
      observation, receipt: receipt,
      content: ReadingHistoryContent(
        text: "searchable after clearing caches", authorName: nil, authorHandle: nil, kinds: [.text]
      ), ticket: historyTicket)
    let before = try #require(await maintenance.usage())
    #expect(before >= 8_000)
    let parts = await maintenance.usageBreakdown()
    #expect(parts.pagesBytes == (try await timelines.storedBytes()))
    #expect(parts.mediaBytes == (try media.storedBytes()))
    #expect(parts.totalBytes == before)
    #expect(await maintenance.clear(accounts: [owner]))
    #expect(await maintenance.usage() == 0)
    #expect(await maintenance.usageBreakdown() == CacheStorageUsage(pagesBytes: 0, mediaBytes: 0))
    guard case .miss = try await timelines.read(query: query, owner: owner) else {
      Issue.record("A saved page survived clearing")
      return
    }
    #expect(try await media.load(publicKey) == nil)
    #expect(try await media.load(privateKey, owner: owner) == nil)
    // Reading history is not a cache.
    #expect(try await seen.snapshot(owner: owner).occurrences.count == 1)
    #expect(
      try await seen.readingHistory.read(owner: owner, query: .init(text: "searchable")).entries
        .count == 1)
    // Clearing waits for a pass in progress instead of failing.
    async let pass = maintenance.run(accounts: [owner])
    async let cleared = maintenance.clear(accounts: [owner])
    _ = await pass
    #expect(await cleared)
  }

  @Test func onePassAppliesEachRetentionAndLaterPassesWaitForTheirInterval() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let clock = Mutex(start)
    let timelines = try TimelineFileCache(
      root: root.appendingPathComponent("timelines"),
      policy: TimelineCachePolicy(
        readFreshness: 10, retention: 100, cleanupInterval: 50, byteCapacity: 100_000,
        maximumEntryBytes: 50_000, memoryEntries: 2))
    let media = try MediaDiskCache(
      persistence: database, root: root.appendingPathComponent("media"),
      policy: MediaCachePolicy(
        readFreshness: 10, retention: 100, cleanupInterval: 50, orphanGrace: 10,
        byteCapacity: 1_000, maximumEntryBytes: 1_000, maximumEntries: 10),
      clock: { clock.withLock { $0 } })
    let seen = try SeenStore(
      persistence: database,
      policy: SeenPolicy(
        retention: 100, cleanupInterval: 50, maximumOccurrences: 10, maximumEvents: 20))
    let maintenance = CacheMaintenance(timelines: timelines, media: media, seen: seen)

    // An old page, old media and old reading history, with a recent page beside them.
    let old = QueryIdentity(account: owner.id, timeline: .home)
    let recent = QueryIdentity(account: owner.id, timeline: .bookmarks)
    for (query, date) in [(old, start), (recent, start.addingTimeInterval(90))] {
      let ticket = try await timelines.prepareWrite(query: query, owner: owner)
      try await timelines.write(
        archive(query.timeline.rawValue, query: query, at: date), ticket: ticket, now: date)
    }
    let key = MediaByteKey(scope: .publicResource, resource: "fixture:old", variant: "original")
    try await media.store(Data("old bytes".utf8), for: key)
    let occurrence = OccurrenceIdentity(
      entry: EntryIdentity(query: old, entryID: "entry"), post: PostIdentity(postID: "seen"),
      sortIndex: "one")
    _ = try await seen.observe(
      SeenObservation(owner: owner, occurrence: occurrence, observedAt: start))

    clock.withLock { $0 = start.addingTimeInterval(150) }
    let report = try #require(
      await maintenance.run(accounts: [owner], now: start.addingTimeInterval(150)))
    #expect(
      report
        == CacheMaintenanceReport(
          timelineFiles: 1, mediaEntries: 1, seenOccurrences: 1, failures: 0))
    guard case .miss(.absent) = try await timelines.read(query: old, owner: owner) else {
      Issue.record("The expired page was kept")
      return
    }
    guard case .hit = try await timelines.read(query: recent, owner: owner) else {
      Issue.record("A page within its retention was removed")
      return
    }
    #expect(try await media.load(key) == nil)
    #expect(try await seen.snapshot(owner: owner).occurrences.isEmpty)

    // Within every cache's interval a new pass removes nothing and says it skipped.
    clock.withLock { $0 = start.addingTimeInterval(160) }
    #expect(
      await maintenance.run(accounts: [owner], now: start.addingTimeInterval(160))
        == CacheMaintenanceReport(
          timelineFiles: nil, mediaEntries: nil, seenOccurrences: 0, failures: 0))
  }
}

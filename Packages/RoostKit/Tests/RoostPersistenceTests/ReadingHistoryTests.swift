import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct ReadingHistoryTests {
  @Test(arguments: ["read", "cleanup", "retention", "delete"])
  func exposureRecordsDoNotCreateReadingHistory(_ operation: String) async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    _ = try await seen.observe(event("exposure-only"))
    try await record(event("read"), seen: seen, content: content("kept"))
    let history = seen.readingHistory
    switch operation {
    case "cleanup": try await history.cleanup(owner: a, now: now)
    case "retention": try await history.setRetention(days: 7, owner: a, now: now)
    case "delete": try await history.delete(PostIdentity(postID: "read"), owner: a, now: now)
    default: break
    }
    let page = try await history.read(owner: a, now: now)
    #expect(page.entries.map(\.id.postID) == (operation == "delete" ? [] : ["read"]))
    #expect(try await seen.snapshot(owner: a).occurrences.count == 2)
  }

  @Test @MainActor func corruptSummariesAndIdentitiesAreReportedAndCanBeCleared() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let context = ModelContext(database.modelContainer)
    let good = ReadingHistoryRecord(
      accountKey: a.id.storageKey, postKey: "x:A",
      identity: try JSONEncoder().encode(PostIdentity(postID: "A")), date: now, order: 2)
    good.content = Data([0xFF])
    good.status = "saved"
    context.insert(good)
    context.insert(
      ReadingHistoryRecord(
        accountKey: a.id.storageKey, postKey: "x:B", identity: Data([0xFF]), date: now, order: 1))
    try context.save()
    let history = ReadingHistoryStore(persistence: database)
    let page = try await history.read(owner: a, now: now)
    #expect(page.unreadableCount == 2)
    #expect(page.entries.first?.status == .missing)
    try await history.delete(nil, owner: a, now: now)
    #expect(try await history.read(owner: a, now: now).entries.isEmpty)
  }
  private let a = AccountRef(id: AccountID(userID: "history-a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "history-b"), sessionGeneration: 1)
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
        post: PostIdentity(postID: post), sortIndex: position), observedAt: date ?? now)
  }
  private func content(_ text: String, kinds: Set<ReadingHistoryKind> = [.text])
    -> ReadingHistoryContent
  {
    ReadingHistoryContent(
      text: text, authorName: "Café 梧桐", authorHandle: "RiverBird", kinds: kinds)
  }
  private func record(_ event: SeenObservation, seen: SeenStore, content: ReadingHistoryContent?)
    async throws
  {
    let ticket = try #require(
      try await seen.readingHistory.ticket(
        owner: event.owner, startedAt: event.observedAt.addingTimeInterval(-1)))
    let receipt = try await seen.observe(event)
    try await seen.readingHistory.record(event, receipt: receipt, content: content, ticket: ticket)
  }
  private func recordBatch(
    _ items: [(post: String, date: Date, content: ReadingHistoryContent)],
    owner: AccountRef? = nil, seen: SeenStore
  ) async throws {
    let owner = owner ?? a
    let ticket = try #require(
      try await seen.readingHistory.ticket(owner: owner, startedAt: now.addingTimeInterval(-1)))
    for start in stride(from: 0, to: items.count, by: 200) {
      let end = min(start + 200, items.count)
      let batch = items[start..<end].map { item in
        SeenHistoryObservation(
          event: event(item.post, owner: owner, date: item.date),
          content: item.content, ticket: ticket)
      }
      _ = try await seen.observe(batch)
    }
  }
  @Test func aggregationUnicodeSearchTypesAndTimeDoNotChangeObservationOrder() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    let first = event("opaque:A")
    try await record(
      first, seen: seen, content: content("中文阅读 e\u{301}lan 🦜", kinds: [.photo, .video]))
    try await record(event("B"), seen: seen, content: content("other", kinds: [.gif]))
    try await record(
      event("opaque:A", position: "two"), seen: seen,
      content: content("中文阅读 e\u{301}lan 🦜", kinds: [.photo, .video]))
    try await record(first, seen: seen, content: content("duplicate must not replace"))
    let history = seen.readingHistory
    let all = try await history.read(owner: a, now: now)
    #expect(all.entries.map(\.id.postID) == ["opaque:A", "B"])
    #expect(all.entries.map(\.observationOrder) == [3, 2])
    for term in ["中文", "ÉLAN", "🦜", "CAFE", "riverbird"] {
      #expect(
        try await history.read(owner: a, query: .init(text: term, kind: .video), now: now).entries
          .map(\.id.postID) == ["opaque:A"])
    }
    #expect(
      try await history.read(owner: a, query: .init(kind: .gif), now: now).entries.map(\.id.postID)
        == ["B"])
    #expect(
      try await history.read(owner: a, query: .init(since: now.addingTimeInterval(1)), now: now)
        .entries.isEmpty)
    #expect(try await seen.snapshot(owner: a).occurrences.map(\.observationOrder) == [3, 2, 1])
  }
  @Test func cursorBindsQueryAndRevisionAndKeepsAStableCeiling() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    for id in ["A", "B", "C", "D"] { try await record(event(id), seen: seen, content: content(id)) }
    let first = try await seen.readingHistory.read(owner: a, limit: 2, now: now)
    let cursor = try #require(first.next)
    #expect(first.entries.map(\.id.postID) == ["D", "C"])
    try await record(event("E"), seen: seen, content: content("new"))
    let older = try await seen.readingHistory.read(owner: a, cursor: cursor, limit: 2, now: now)
    #expect(older.entries.map(\.id.postID) == ["B", "A"])
    #expect(older.next == nil)
    await #expect(throws: ReadingHistoryError.changed) {
      try await seen.readingHistory.read(
        owner: a, query: .init(text: "C"), cursor: cursor, now: now)
    }
    try await seen.readingHistory.delete(nil, owner: a, now: now)
    await #expect(throws: ReadingHistoryError.changed) {
      try await seen.readingHistory.read(owner: a, cursor: cursor, now: now)
    }
  }
  @Test func eraseRejectsLateExposureAndLateTicketWithoutErasingSeen() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    try await record(event("A"), seen: seen, content: content("A"))
    try await record(event("B"), seen: seen, content: content("B"))
    let stale = try #require(try await seen.readingHistory.ticket(owner: a, startedAt: now))
    try await seen.readingHistory.delete(
      PostIdentity(postID: "A"), owner: a, now: now.addingTimeInterval(1))
    let late = event("A", date: now.addingTimeInterval(2))
    let receipt = try await seen.observe(late)
    try await seen.readingHistory.record(
      late, receipt: receipt, content: content("late"), ticket: stale)
    #expect(try await seen.readingHistory.ticket(owner: a, startedAt: now) == nil)
    #expect(
      try await seen.readingHistory.read(owner: a, now: now).entries.map(\.id.postID) == ["B"])
    try await seen.readingHistory.delete(nil, owner: a, now: now.addingTimeInterval(3))
    #expect(try await seen.readingHistory.read(owner: a, now: now).entries.isEmpty)
    #expect(try await seen.snapshot(owner: a).occurrences.count == 2)
    try await record(
      event("A", date: now.addingTimeInterval(5)), seen: seen, content: content("new exposure"))
    #expect(
      try await seen.readingHistory.read(owner: a, now: now.addingTimeInterval(5)).entries.count
        == 1)
  }
  @Test func retentionIsStrictIndependentAndDoesNotRestoreDiscardedSummaries() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    try await record(
      event("old", date: now.addingTimeInterval(-80 * 86_400)), seen: seen,
      content: content("retained beyond page cache"))
    try await record(event("recent"), seen: seen, content: content("recent"))
    #expect(try await seen.readingHistory.read(owner: a, now: now).entries.count == 2)
    try await seen.readingHistory.setRetention(days: 7, owner: a, now: now)
    #expect(
      try await seen.readingHistory.read(owner: a, now: now).entries.map(\.id.postID) == ["recent"])
    try await seen.readingHistory.setRetention(days: 90, owner: a, now: now.addingTimeInterval(1))
    #expect(try await seen.readingHistory.read(owner: a, now: now).entries.count == 1)
    #expect(try await seen.snapshot(owner: a).occurrences.count == 2)
    #expect(
      try await seen.readingHistory.read(owner: a, now: now.addingTimeInterval(91 * 86_400)).entries
        .isEmpty)
  }
  @Test func accountSearchRemovalAndOldSessionWritesStayIsolated() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    try await record(event("same"), seen: seen, content: content("private A"))
    try await record(event("same", owner: b), seen: seen, content: content("private B"))
    #expect(
      try await seen.readingHistory.read(owner: b, query: .init(text: "private A"), now: now)
        .entries.isEmpty)
    let stale = try #require(try await seen.readingHistory.ticket(owner: a, startedAt: now))
    try await seen.readingHistory.retainAccounts([b.id])
    await #expect(throws: ReadingHistoryError.superseded) {
      try await seen.readingHistory.record(
        event("late"),
        receipt: SeenReceipt(observationID: UUID(), observationOrder: 10, duplicate: false),
        content: content("late"), ticket: stale)
    }
    #expect(
      try await seen.readingHistory.read(owner: b, now: now).entries.first?.content?.text
        == "private B")
    await seen.readingHistory.synchronize(AccountRef(id: b.id, sessionGeneration: 2))
    await #expect(throws: ReadingHistoryError.superseded) {
      try await seen.readingHistory.read(owner: b, now: now)
    }
  }
  @Test func unavailableAndConfirmedDeletionEraseSearchableBodiesWithoutInventingDeletion()
    async throws
  {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    for id in ["missing", "restricted", "deleted"] {
      try await record(
        event(id), seen: seen, content: id == "missing" ? nil : content("secret " + id))
    }
    try await seen.readingHistory.updateStatuses(
      [
        PostIdentity(postID: "restricted"): .unavailable, PostIdentity(postID: "deleted"): .deleted,
      ], owner: a)
    let page = try await seen.readingHistory.read(owner: a, now: now)
    #expect(page.entries.map(\.status) == [.deleted, .unavailable, .missing])
    #expect(page.entries.allSatisfy { $0.content == nil })
    #expect(
      try await seen.readingHistory.read(owner: a, query: .init(text: "secret"), now: now).entries
        .isEmpty)
    try await record(
      event("deleted", date: now.addingTimeInterval(5)), seen: seen,
      content: content("stale restored"))
    #expect(
      try await seen.readingHistory.entries([PostIdentity(postID: "deleted")], owner: a, now: now)
        .first?.status == .deleted)
  }
  @Test @MainActor
  func batchEntriesLookupPreservesOrderDuplicatesCutoffCorruptAndAccountIsolation() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let context = ModelContext(database.modelContainer)
    let corruptContent = ReadingHistoryRecord(
      accountKey: a.id.storageKey, postKey: "x:corrupt-content",
      identity: try JSONEncoder().encode(PostIdentity(postID: "corrupt-content")), date: now,
      order: 1)
    corruptContent.content = Data([0xFF])
    corruptContent.status = "saved"
    context.insert(corruptContent)
    context.insert(
      ReadingHistoryRecord(
        accountKey: a.id.storageKey, postKey: "x:corrupt-id", identity: Data([0xFF]), date: now,
        order: 2))
    try context.save()

    let seen = try SeenStore(persistence: database)
    let count = ReadingPersistenceActor.historyLookupChunkSize + 5
    let cutoff = now.addingTimeInterval(-90 * 86_400)
    let items = (0..<count).map { index in
      let date: Date =
        switch index {
        case 0: cutoff
        case 1: cutoff.addingTimeInterval(-1)
        default: now
        }
      return (post: "p-\(index)", date: date, content: content("account-a-\(index)"))
    }
    try await recordBatch(items, owner: a, seen: seen)
    try await recordBatch(
      [
        (post: "p-2", date: now, content: content("account-b-2")),
        (post: "b-only", date: now, content: content("account-b-only")),
      ], owner: b, seen: seen)

    let lastID = "p-\(count - 1)"
    var requested: [PostIdentity] = [
      PostIdentity(postID: lastID),
      PostIdentity(postID: "p-0"),
      PostIdentity(postID: "p-1"),
      PostIdentity(postID: lastID),
      PostIdentity(postID: "absent"),
      PostIdentity(postID: "b-only"),
      PostIdentity(postID: "corrupt-content"),
      PostIdentity(postID: "corrupt-id"),
    ]
    requested.append(
      contentsOf: (2..<(count - 1)).reversed().map { PostIdentity(postID: "p-\($0)") })
    requested.append(PostIdentity(postID: "p-2"))

    let entries = try await seen.readingHistory.entries(requested, owner: a, now: now)
    var expectedIDs = [lastID, "p-0", lastID, "corrupt-content"]
    expectedIDs.append(contentsOf: (2..<(count - 1)).reversed().map { "p-\($0)" })
    expectedIDs.append("p-2")
    #expect(entries.map(\.id.postID) == expectedIDs)
    #expect(entries[3].status == .missing && entries[3].content == nil)
    #expect(entries.last?.content?.text == "account-a-2")
    #expect(try await seen.readingHistory.entries([], owner: a, now: now).isEmpty)

    await seen.readingHistory.synchronize(AccountRef(id: a.id, sessionGeneration: 2))
    await #expect(throws: ReadingHistoryError.superseded) {
      _ = try await seen.readingHistory.entries([PostIdentity(postID: "p-0")], owner: a, now: now)
    }
    await #expect(throws: ReadingHistoryError.superseded) {
      _ = try await seen.readingHistory.entries([], owner: a, now: now)
    }
  }
  @Test func batchStatusUpdatesSpanChunksPreserveDeletionPriorityAndIsolation() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    let count = ReadingPersistenceActor.historyLookupChunkSize + 5
    let items = (0..<count).map { (post: "p-\($0)", date: now, content: content("secret-\($0)")) }
    try await recordBatch(items, owner: a, seen: seen)
    try await recordBatch(
      [(post: "p-0", date: now, content: content("b-secret"))], owner: b, seen: seen)
    try await seen.readingHistory.updateStatuses([PostIdentity(postID: "p-0"): .deleted], owner: a)

    var states: [PostIdentity: ReadingHistoryStatus] = [
      PostIdentity(postID: "p-0"): .unavailable,
      PostIdentity(postID: "p-1"): .saved,
      PostIdentity(postID: "p-2"): .missing,
      PostIdentity(postID: "absent"): .deleted,
    ]
    for index in 3..<count {
      states[PostIdentity(postID: "p-\(index)")] =
        index.isMultiple(of: 2) ? .deleted : .unavailable
    }

    let worker = await database.readingWorker()
    let before = await worker.commitCount
    try await seen.readingHistory.updateStatuses(states, owner: a)
    #expect(await worker.commitCount == before + 1)

    let checked = try await seen.readingHistory.entries(
      [
        PostIdentity(postID: "p-0"),
        PostIdentity(postID: "p-1"),
        PostIdentity(postID: "p-2"),
        PostIdentity(postID: "p-3"),
        PostIdentity(postID: "p-4"),
        PostIdentity(postID: "p-\(count - 1)"),
        PostIdentity(postID: "absent"),
      ], owner: a, now: now)
    #expect(checked.map(\.id.postID) == ["p-0", "p-1", "p-2", "p-3", "p-4", "p-\(count - 1)"])
    #expect(
      checked.map(\.status) == [
        .deleted, .saved, .saved, .unavailable, .deleted,
        (count - 1).isMultiple(of: 2) ? .deleted : .unavailable,
      ])
    #expect(checked.map { $0.content == nil } == [true, false, false, true, true, true])
    #expect(
      try await seen.readingHistory.entries([PostIdentity(postID: "p-0")], owner: b, now: now)
        .first?.content?.text == "b-secret")
    #expect(
      try await seen.readingHistory.read(owner: a, query: .init(text: "secret-3"), now: now).entries
        .isEmpty)

    await seen.readingHistory.synchronize(AccountRef(id: a.id, sessionGeneration: 2))
    await #expect(throws: ReadingHistoryError.superseded) {
      try await seen.readingHistory.updateStatuses([:], owner: a)
    }
  }
  @Test @MainActor
  func repeatedStatusUpdatesSkipCleanRowsAndRepairMalformedUnavailable() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let context = ModelContext(database.modelContainer)
    let encoder = JSONEncoder()
    let encodedBody = try encoder.encode(content("secret-body", kinds: [.photo]))
    func insertRow(
      postID: String, account: AccountID, status: ReadingHistoryStatus,
      body: Data? = nil, searchText: String = "", kinds: String = "",
      date: Date? = nil, order: Int64
    ) throws {
      let row = ReadingHistoryRecord(
        accountKey: account.storageKey, postKey: "x:" + postID,
        identity: try encoder.encode(PostIdentity(postID: postID)),
        date: date ?? now, order: order)
      row.content = body
      row.searchText = searchText
      row.kinds = kinds
      row.status = status.rawValue
      context.insert(row)
    }

    try insertRow(
      postID: "dirty-content", account: a.id, status: .unavailable, body: encodedBody, order: 1)
    try insertRow(
      postID: "dirty-search", account: a.id, status: .unavailable, searchText: "leaked-search",
      order: 2)
    try insertRow(
      postID: "dirty-kinds", account: a.id, status: .unavailable, kinds: "|photo|", order: 3)
    try insertRow(postID: "clean-unavailable", account: a.id, status: .unavailable, order: 4)
    try insertRow(postID: "already-deleted", account: a.id, status: .deleted, order: 5)
    try insertRow(
      postID: "expired-saved", account: a.id, status: .saved, body: encodedBody,
      searchText: "expired-secret", kinds: "|text|",
      date: now.addingTimeInterval(-120 * 86_400), order: 6)
    try insertRow(
      postID: "dirty-content", account: b.id, status: .unavailable, body: encodedBody,
      searchText: "b-secret", kinds: "|video|", order: 7)
    try context.save()

    let seen = try SeenStore(persistence: database)
    let worker = await database.readingWorker()
    let initialCommits = await worker.commitCount

    // Single-key clean rows and ignored statuses must not dirty or commit the context.
    try await seen.readingHistory.updateStatuses(
      [PostIdentity(postID: "already-deleted"): .deleted], owner: a)
    try await seen.readingHistory.updateStatuses(
      [PostIdentity(postID: "already-deleted"): .unavailable], owner: a)
    try await seen.readingHistory.updateStatuses(
      [PostIdentity(postID: "clean-unavailable"): .unavailable], owner: a)
    try await seen.readingHistory.updateStatuses(
      [
        PostIdentity(postID: "expired-saved"): .saved,
        PostIdentity(postID: "dirty-content"): .missing,
      ], owner: a)
    #expect(await worker.commitCount == initialCommits)

    let unavailableBatch: [PostIdentity: ReadingHistoryStatus] = [
      PostIdentity(postID: "dirty-content"): .unavailable,
      PostIdentity(postID: "dirty-search"): .unavailable,
      PostIdentity(postID: "dirty-kinds"): .unavailable,
      PostIdentity(postID: "clean-unavailable"): .unavailable,
      PostIdentity(postID: "already-deleted"): .unavailable,
      PostIdentity(postID: "expired-saved"): .unavailable,
    ]
    try await seen.readingHistory.updateStatuses(unavailableBatch, owner: a)
    #expect(await worker.commitCount == initialCommits + 1)

    struct RawRowState {
      let status: String
      let hasContent: Bool
      let searchText: String
      let kinds: String
    }
    func rawRows(for account: AccountID) throws -> [String: RawRowState] {
      let key = account.storageKey
      let readContext = ModelContext(database.modelContainer)
      let rows = try readContext.fetch(
        FetchDescriptor<ReadingHistoryRecord>(predicate: #Predicate { $0.accountKey == key }))
      return Dictionary(
        uniqueKeysWithValues: rows.map {
          (
            $0.postKey,
            RawRowState(
              status: $0.status, hasContent: $0.content != nil, searchText: $0.searchText,
              kinds: $0.kinds)
          )
        })
    }

    let rowsAfterUnavailable = try rawRows(for: a.id)
    let erasedIDs = [
      "dirty-content", "dirty-search", "dirty-kinds", "clean-unavailable", "expired-saved",
    ]
    for id in erasedIDs {
      let row = try #require(rowsAfterUnavailable["x:" + id])
      #expect(row.status == ReadingHistoryStatus.unavailable.rawValue)
      #expect(!row.hasContent && row.searchText.isEmpty && row.kinds.isEmpty)
    }
    #expect(
      rowsAfterUnavailable["x:already-deleted"]?.status == ReadingHistoryStatus.deleted.rawValue)

    let bRow = try #require(try rawRows(for: b.id)["x:dirty-content"])
    #expect(bRow.hasContent && bRow.searchText == "b-secret" && bRow.kinds == "|video|")

    // Redelivering the now-clean unavailable batch is a zero-commit no-op.
    try await seen.readingHistory.updateStatuses(unavailableBatch, owner: a)
    #expect(await worker.commitCount == initialCommits + 1)

    // `.unavailable` (including expired) advances to `.deleted`; `.saved`/`.missing` are ignored.
    try await seen.readingHistory.updateStatuses(
      [
        PostIdentity(postID: "clean-unavailable"): .deleted,
        PostIdentity(postID: "expired-saved"): .deleted,
        PostIdentity(postID: "already-deleted"): .deleted,
        PostIdentity(postID: "dirty-content"): .saved,
        PostIdentity(postID: "dirty-search"): .missing,
      ], owner: a)
    #expect(await worker.commitCount == initialCommits + 2)

    let rowsAfterDelete = try rawRows(for: a.id)
    for id in ["clean-unavailable", "expired-saved", "already-deleted"] {
      let row = try #require(rowsAfterDelete["x:" + id])
      #expect(row.status == ReadingHistoryStatus.deleted.rawValue)
      #expect(!row.hasContent && row.searchText.isEmpty && row.kinds.isEmpty)
    }
    #expect(
      rowsAfterDelete["x:dirty-content"]?.status == ReadingHistoryStatus.unavailable.rawValue)
    #expect(rowsAfterDelete["x:dirty-search"]?.status == ReadingHistoryStatus.unavailable.rawValue)

    try await seen.readingHistory.updateStatuses(
      [
        PostIdentity(postID: "clean-unavailable"): .deleted,
        PostIdentity(postID: "expired-saved"): .unavailable,
      ], owner: a)
    #expect(await worker.commitCount == initialCommits + 2)
  }
  @Test
  func repeatedMultiChunkStatusUpdatesAreZeroCommitNoOpsAndHonorCancellation() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let seen = try SeenStore(persistence: database)
    // Span one full chunk plus a trailing single-key chunk in both `.deleted` and `.unavailable`.
    let chunkSpan = ReadingPersistenceActor.historyLookupChunkSize + 1
    var items: [(post: String, date: Date, content: ReadingHistoryContent)] = []
    items.reserveCapacity(chunkSpan * 2 + 1)
    for index in 0..<chunkSpan {
      items.append((post: "d-\(index)", date: now, content: content("del-\(index)")))
      items.append((post: "u-\(index)", date: now, content: content("unavail-\(index)")))
    }
    items.append((post: "keep", date: now, content: content("keep")))
    try await recordBatch(items, owner: a, seen: seen)

    var states: [PostIdentity: ReadingHistoryStatus] = [
      PostIdentity(postID: "keep"): .saved,
      PostIdentity(postID: "absent"): .deleted,
    ]
    for index in 0..<chunkSpan {
      states[PostIdentity(postID: "d-\(index)")] = .deleted
      states[PostIdentity(postID: "u-\(index)")] = .unavailable
    }

    let worker = await database.readingWorker()
    let before = await worker.commitCount
    try await seen.readingHistory.updateStatuses(states, owner: a)
    #expect(await worker.commitCount == before + 1)

    let firstCheck = try await seen.readingHistory.entries(
      [
        PostIdentity(postID: "d-0"),
        PostIdentity(postID: "d-\(chunkSpan - 1)"),
        PostIdentity(postID: "u-0"),
        PostIdentity(postID: "u-\(chunkSpan - 1)"),
        PostIdentity(postID: "keep"),
      ], owner: a, now: now)
    #expect(firstCheck.map(\.status) == [.deleted, .deleted, .unavailable, .unavailable, .saved])
    #expect(firstCheck.map { $0.content == nil } == [true, true, true, true, false])

    try await seen.readingHistory.updateStatuses(states, owner: a)
    #expect(await worker.commitCount == before + 1)

    let promoteUnavailable = Dictionary(
      uniqueKeysWithValues: (0..<chunkSpan).map {
        (PostIdentity(postID: "u-\($0)"), ReadingHistoryStatus.deleted)
      })
    try await seen.readingHistory.updateStatuses(promoteUnavailable, owner: a)
    #expect(await worker.commitCount == before + 2)

    let promoted = try await seen.readingHistory.entries(
      [PostIdentity(postID: "u-0"), PostIdentity(postID: "u-\(chunkSpan - 1)")], owner: a, now: now)
    #expect(promoted.map(\.status) == [.deleted, .deleted])

    try await seen.readingHistory.updateStatuses(promoteUnavailable, owner: a)
    try await seen.readingHistory.updateStatuses(states, owner: a)
    #expect(await worker.commitCount == before + 2)

    let history = seen.readingHistory
    let owner = a
    await withThrowingTaskGroup(of: Void.self) { group in
      group.cancelAll()
      group.addTask {
        try await history.updateStatuses([PostIdentity(postID: "keep"): .deleted], owner: owner)
      }
      await #expect(throws: CancellationError.self) {
        _ = try await group.next()
      }
    }
    #expect(await worker.commitCount == before + 2)
    let kept = try await seen.readingHistory.entries(
      [PostIdentity(postID: "keep")], owner: a, now: now)
    #expect(kept.first?.status == .saved && kept.first?.content?.text == "keep")
  }
}

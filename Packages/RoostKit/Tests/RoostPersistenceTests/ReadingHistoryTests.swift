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
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Testing

@testable import RoostUI

private actor HeldReadingHistory: ReadingHistoryStoring {
  private let began = AsyncStream<Void>.makeStream()
  private var pending: CheckedContinuation<ReadingHistoryPage, Never>?
  private var hold = false
  private var holdErase = false
  private var pendingErase: CheckedContinuation<Void, Never>?
  private(set) var deletions: [AccountRef] = []
  func started() -> AsyncStream<Void> { began.stream }
  func holdNext() { hold = true }
  func holdDelete() { holdErase = true }
  func releaseDelete() {
    pendingErase?.resume()
    pendingErase = nil
  }
  func release() {
    pending?.resume(
      returning: ReadingHistoryPage(entries: [], next: nil, retentionDays: 7, unreadableCount: 3))
    pending = nil
  }
  func read(
    owner: AccountRef, query: ReadingHistoryQuery, cursor: ReadingHistoryCursor?, limit: Int,
    now: Date
  ) async -> ReadingHistoryPage {
    if hold {
      hold = false
      return await withCheckedContinuation {
        pending = $0
        began.continuation.yield(())
      }
    }
    return ReadingHistoryPage(entries: [], next: nil, retentionDays: 30, unreadableCount: 0)
  }
  func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) -> [ReadingHistoryEntry] {
    []
  }
  func delete(_ post: PostIdentity?, owner: AccountRef, now: Date) async {
    deletions.append(owner)
    if holdErase {
      holdErase = false
      await withCheckedContinuation {
        pendingErase = $0
        began.continuation.yield(())
      }
    }
  }
  func setRetention(days: Int, owner: AccountRef, now: Date) {}
}

@MainActor struct ReadingHistoryModelTests {
  private let a = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "B"), sessionGeneration: 1)
  @Test func lateSearchCannotReplaceNewerResultsOrAChangedAccount() async throws {
    let store = HeldReadingHistory()
    let model = ReadingHistoryModel(store: store, owner: a)
    var started = await store.started().makeAsyncIterator()
    await store.holdNext()
    let old = Task { await model.load(.init(text: "old")) }
    _ = await started.next()
    await model.load(.init(text: "new"))
    await store.release()
    await old.value
    #expect(model.query.text == "new")
    #expect(model.retentionDays == 30 && model.unreadableCount == 0 && !model.loading)
    await store.holdNext()
    let oldAccount = Task { await model.load(.init(text: "A only")) }
    _ = await started.next()
    model.invalidate()
    let modelB = ReadingHistoryModel(store: store, owner: b)
    await modelB.load(.init(text: "B only"))
    await store.release()
    await oldAccount.value
    #expect(modelB.owner == b && modelB.query.text == "B only" && modelB.retentionDays == 30)
  }
  @Test func anOldReadCannotRepopulateAfterClear() async {
    let store = HeldReadingHistory()
    let model = ReadingHistoryModel(store: store, owner: a)
    var started = await store.started().makeAsyncIterator()
    await store.holdNext()
    let old = Task { await model.load(.init()) }
    _ = await started.next()
    await model.erase(nil)
    await store.release()
    await old.value
    #expect(await store.deletions == [a])
    #expect(model.unreadableCount == 0 && model.retentionDays == 30 && !model.changing)
  }
  @Test func editingSearchWhileClearingKeepsTheMutationAndAppliesTheLatestQuery() async {
    let store = HeldReadingHistory()
    let model = ReadingHistoryModel(store: store, owner: a)
    var started = await store.started().makeAsyncIterator()
    await store.holdDelete()
    let clear = Task { await model.erase(nil) }
    _ = await started.next()
    #expect(model.changing)
    model.search(.init(text: "latest"))
    await store.releaseDelete()
    await clear.value
    #expect(!model.changing && !model.loading && model.query.text == "latest")
    #expect(await store.deletions == [a])
  }
  @Test func returningToUnknownTypeKeepsHistoryWithoutSummaries() async throws {
    let seen = try SeenStore(persistence: await PersistenceActor.open(inMemory: true))
    let post = PostIdentity(postID: "history")
    let event = SeenObservation(
      owner: a,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(
          query: QueryIdentity(account: a.id, timeline: .home), entryID: "history"),
        post: post, sortIndex: "opaque"), observedAt: Date())
    let receipt = try await seen.observe(event)
    let model = ReadingHistoryModel(store: seen.readingHistory, owner: a)
    await model.load(.init(kind: .unknown))
    #expect(model.entries.isEmpty && !model.failed)
    let ticket = try #require(try await seen.readingHistory.ticket(owner: a))
    try await seen.readingHistory.record(event, receipt: receipt, content: nil, ticket: ticket)
    await model.load(.init(kind: .unknown))
    #expect(model.entries.map(\.id) == [post] && model.entries.first?.status == .missing)
    await model.refreshExisting()
    #expect(model.entries.map(\.id) == [post] && !model.failed)
    #expect(try await seen.snapshot(owner: a).occurrences.first?.observationOrder == 1)
  }
}

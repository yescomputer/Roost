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
  private var pageEntries: [ReadingHistoryEntry] = []
  private var nextCursor: ReadingHistoryCursor?
  private var pageUnreadableCount = 0
  private var nextEntries: [ReadingHistoryEntry] = []
  private var holdRefresh = false
  private var pendingRefresh: CheckedContinuation<[ReadingHistoryEntry], any Error>?
  private(set) var deletions: [AccountRef] = []
  private(set) var entriesCalls = 0
  private(set) var lastEntriesIDs: [PostIdentity] = []
  func started() -> AsyncStream<Void> { began.stream }
  func holdNext() { hold = true }
  func holdDelete() { holdErase = true }
  func setPageEntries(_ entries: [ReadingHistoryEntry]) { setPage(entries) }
  func setPage(
    _ entries: [ReadingHistoryEntry], next: ReadingHistoryCursor? = nil, unreadableCount: Int = 0
  ) {
    pageEntries = entries
    nextCursor = next
    pageUnreadableCount = unreadableCount
  }
  func setNextEntries(_ entries: [ReadingHistoryEntry]) { nextEntries = entries }
  func holdEntries() { holdRefresh = true }
  func releaseEntries(_ entries: [ReadingHistoryEntry]) {
    pendingRefresh?.resume(returning: entries)
    pendingRefresh = nil
  }
  func failEntries(_ error: any Error) {
    pendingRefresh?.resume(throwing: error)
    pendingRefresh = nil
  }
  func releaseDelete() {
    pendingErase?.resume()
    pendingErase = nil
  }
  func release(
    entries: [ReadingHistoryEntry] = [], next: ReadingHistoryCursor? = nil,
    retentionDays: Int = 7, unreadableCount: Int = 3
  ) {
    pending?.resume(
      returning: ReadingHistoryPage(
        entries: entries, next: next, retentionDays: retentionDays,
        unreadableCount: unreadableCount))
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
    return ReadingHistoryPage(
      entries: pageEntries, next: nextCursor, retentionDays: 30,
      unreadableCount: pageUnreadableCount)
  }
  func entries(_ posts: [PostIdentity], owner: AccountRef, now: Date) async throws
    -> [ReadingHistoryEntry]
  {
    entriesCalls += 1
    lastEntriesIDs = posts
    if holdRefresh {
      holdRefresh = false
      return try await withCheckedThrowingContinuation {
        pendingRefresh = $0
        began.continuation.yield(())
      }
    }
    return nextEntries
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
  private func entry(
    _ id: String, observedAt: Date, order: Int64, text: String?, authorName: String? = nil,
    authorHandle: String? = nil, kinds: Set<ReadingHistoryKind> = [.text],
    status: ReadingHistoryStatus = .saved
  ) -> ReadingHistoryEntry {
    ReadingHistoryEntry(
      id: PostIdentity(postID: id), lastObservedAt: observedAt, observationOrder: order,
      content: status == .saved
        ? ReadingHistoryContent(
          text: text, authorName: authorName, authorHandle: authorHandle, kinds: kinds)
        : nil, status: status)
  }
  @Test func refreshExistingSkipsEmptyAndAppliesFiltersInOrder() async {
    let store = HeldReadingHistory()
    let now = Date(timeIntervalSince1970: 2_000)
    let model = ReadingHistoryModel(store: store, owner: a)
    await model.refreshExisting()
    #expect(await store.entriesCalls == 0)

    let first = entry(
      "first", observedAt: now, order: 3, text: "hello", authorName: "Café 梧桐",
      authorHandle: "RiverBird", kinds: [.photo])
    let second = entry(
      "second", observedAt: now.addingTimeInterval(-100), order: 2, text: "older",
      authorName: "Café 梧桐", authorHandle: "RiverBird", kinds: [.photo])
    let third = entry(
      "third", observedAt: now, order: 1, text: "other", authorName: "Other",
      authorHandle: "other", kinds: [.video])
    await store.setPageEntries([first, second, third])

    await model.load(.init(text: "  \n\t "))
    let deletedFirst = entry("first", observedAt: now, order: 3, text: nil, status: .deleted)
    await store.setNextEntries([third, deletedFirst])
    await model.refreshExisting()
    #expect(model.entries == [deletedFirst, third])

    await model.load(
      .init(text: "  cafe  ", kind: .photo, since: now.addingTimeInterval(-10)))
    let updatedFirst = entry(
      "first", observedAt: now, order: 3, text: "updated", authorName: "Café 梧桐",
      authorHandle: "RiverBird", kinds: [.photo])
    let updatedThird = entry(
      "third", observedAt: now, order: 1, text: nil, status: .unavailable)
    await store.setNextEntries([updatedFirst, second, updatedThird])
    await model.refreshExisting()
    #expect(model.entries == [updatedFirst])

    await model.load(.init(text: "updated\ncafe"))
    await store.setNextEntries([updatedFirst, second])
    await model.refreshExisting()
    #expect(model.entries == [updatedFirst])
  }
  @Test func staleRefreshCannotOverwriteSearchInvalidationOrCancellation() async {
    let store = HeldReadingHistory()
    let now = Date(timeIntervalSince1970: 2_000)
    let kept = entry("kept", observedAt: now, order: 1, text: "body")
    let deleted = entry("kept", observedAt: now, order: 1, text: nil, status: .deleted)
    await store.setPageEntries([kept])
    var started = await store.started().makeAsyncIterator()

    let searchModel = ReadingHistoryModel(store: store, owner: a)
    await searchModel.load(.init())
    await store.holdEntries()
    let staleSearch = Task { await searchModel.refreshExisting() }
    _ = await started.next()
    searchModel.search(.init(text: "next"))
    await store.releaseEntries([deleted])
    await staleSearch.value
    #expect(searchModel.entries == [kept] && !searchModel.failed)
    searchModel.invalidate()

    let switchedModel = ReadingHistoryModel(store: store, owner: a)
    await switchedModel.load(.init())
    await store.holdEntries()
    let staleSwitch = Task { await switchedModel.refreshExisting() }
    _ = await started.next()
    switchedModel.invalidate()
    await store.failEntries(ReadingHistoryError.superseded)
    await staleSwitch.value
    #expect(switchedModel.entries.isEmpty && !switchedModel.failed)

    let cancelledModel = ReadingHistoryModel(store: store, owner: b)
    await cancelledModel.load(.init())
    await store.holdEntries()
    let cancelled = Task { await cancelledModel.refreshExisting() }
    _ = await started.next()
    cancelled.cancel()
    await store.releaseEntries([deleted])
    await cancelled.value
    #expect(cancelledModel.entries == [kept] && !cancelledModel.failed)
  }
  @Test func largePageLoadMoreAndRefreshExistingPreserveOrderAndFilterMutations() async {
    let store = HeldReadingHistory()
    let now = Date(timeIntervalSince1970: 5_000)
    let since = now.addingTimeInterval(-100)
    let query = ReadingHistoryQuery(text: "  cafe  ", kind: .photo, since: since)
    let pageOne = (0..<600).map { index in
      entry(
        "p-\(index)", observedAt: now, order: Int64(1_000 - index),
        text: "body \(index)", authorName: "Café 梧桐", authorHandle: "RiverBird",
        kinds: [.photo])
    }
    let cursor = ReadingHistoryCursor(revision: UUID(), query: query, order: 400, ceiling: 1_000)
    await store.setPage(pageOne, next: cursor, unreadableCount: 1)

    let model = ReadingHistoryModel(store: store, owner: a)
    await model.load(query)
    #expect(model.entries.count == 600 && model.hasMore && model.unreadableCount == 1)

    let overlap = Array(pageOne.suffix(20))
    let added = (600..<630).map { index in
      entry(
        "p-\(index)", observedAt: now, order: Int64(1_000 - index),
        text: "body \(index)", authorName: "Café 梧桐", authorHandle: "RiverBird",
        kinds: [.photo])
    }
    await store.setPage(overlap + added, next: nil, unreadableCount: 2)
    await model.load(query, more: true)
    let loadedIDs = (0..<630).map { PostIdentity(postID: "p-\($0)") }
    #expect(model.entries.map(\.id) == loadedIDs)
    #expect(model.unreadableCount == 3 && !model.hasMore && !model.loading && !model.failed)

    var updated: [ReadingHistoryEntry] = []
    var expected: [ReadingHistoryEntry] = []
    for index in (0..<630).reversed() {
      switch index % 10 {
      case 0:
        continue
      case 1:
        updated.append(
          entry(
            "p-\(index)", observedAt: now, order: Int64(1_000 - index), text: nil,
            status: .deleted))
      case 2:
        let stale = entry(
          "p-\(index)", observedAt: now, order: Int64(1_000 - index), text: "stale",
          authorName: "Other", authorHandle: "other", kinds: [.text])
        let latest = entry(
          "p-\(index)", observedAt: now, order: Int64(1_000 - index), text: "latest \(index)",
          authorName: "Café 梧桐", authorHandle: "RiverBird", kinds: [.photo])
        updated.append(stale)
        updated.append(latest)
        expected.append(latest)
      case 3:
        updated.append(
          entry(
            "p-\(index)", observedAt: since.addingTimeInterval(-1), order: Int64(1_000 - index),
            text: "too old", authorName: "Café 梧桐", authorHandle: "RiverBird", kinds: [.photo]))
      default:
        let current = entry(
          "p-\(index)", observedAt: now, order: Int64(1_000 - index), text: "fresh \(index)",
          authorName: "Café 梧桐", authorHandle: "RiverBird", kinds: [.photo])
        updated.append(current)
        expected.append(current)
      }
    }
    expected.reverse()
    await store.setNextEntries(updated)
    await model.refreshExisting()
    #expect(await store.lastEntriesIDs == loadedIDs)
    #expect(model.entries == expected && !model.failed)

    let unfilteredPage = (0..<300).map { index in
      entry("u-\(index)", observedAt: now, order: Int64(300 - index), text: "plain \(index)")
    }
    await store.setPage(unfilteredPage)
    await model.load(.init(text: " \n\t "))
    var unfilteredUpdated: [ReadingHistoryEntry] = []
    var unfilteredExpected: [ReadingHistoryEntry] = []
    for index in (0..<300).reversed() {
      if index.isMultiple(of: 15) { continue }
      let next =
        index.isMultiple(of: 5)
        ? entry(
          "u-\(index)", observedAt: now, order: Int64(300 - index), text: nil, status: .deleted)
        : entry("u-\(index)", observedAt: now, order: Int64(300 - index), text: "updated \(index)")
      unfilteredUpdated.append(next)
      unfilteredExpected.append(next)
    }
    unfilteredExpected.reverse()
    await store.setNextEntries(unfilteredUpdated)
    await model.refreshExisting()
    #expect(model.entries == unfilteredExpected && !model.failed)
  }
  @Test func interleavedEraseFailureAndLoadMoreCancellationKeepConsistentState() async {
    let store = HeldReadingHistory()
    let now = Date(timeIntervalSince1970: 6_000)
    let first = entry("first", observedAt: now, order: 2, text: "one")
    let second = entry("second", observedAt: now, order: 1, text: "two")
    let updatedFirst = entry("first", observedAt: now, order: 2, text: "one-updated")
    let updatedSecond = entry("second", observedAt: now, order: 1, text: "two-updated")
    let model = ReadingHistoryModel(store: store, owner: a)
    var started = await store.started().makeAsyncIterator()

    await store.setPage([first, second])
    await model.load(.init())
    await store.holdEntries()
    let staleRefresh = Task { await model.refreshExisting() }
    _ = await started.next()
    await model.erase(first.id)
    #expect(model.entries == [second] && !model.failed)
    await store.releaseEntries([updatedFirst, updatedSecond])
    await staleRefresh.value
    #expect(model.entries == [second] && !model.failed)

    await store.holdEntries()
    let failingRefresh = Task { await model.refreshExisting() }
    _ = await started.next()
    await store.failEntries(ReadingHistoryError.invalid)
    await failingRefresh.value
    #expect(model.entries == [second] && model.failed)

    let cursor = ReadingHistoryCursor(revision: UUID(), query: .init(), order: 2, ceiling: 2)
    await store.setPage([first], next: cursor, unreadableCount: 0)
    await model.load(.init())
    #expect(model.entries == [first] && model.hasMore && !model.failed)

    await store.holdNext()
    let cancelledMore = Task { await model.load(.init(), more: true) }
    _ = await started.next()
    cancelledMore.cancel()
    await store.release(entries: [first, second], next: nil, retentionDays: 7, unreadableCount: 5)
    await cancelledMore.value
    #expect(model.entries == [first] && model.hasMore && model.unreadableCount == 0)
    #expect(!model.loading && !model.failed)
  }
}

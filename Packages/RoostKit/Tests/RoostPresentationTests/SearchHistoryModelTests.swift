import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostUI
import Testing

private actor HistoryFixture: SearchHistoryStoring {
  private let events = AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
  private var values: [AccountID: [RecentSearch]] = [:]
  private var heldReads: Set<AccountID> = []
  private var reads: [AccountID: CheckedContinuation<Void, Never>] = [:]
  private var holdWrite = false
  private var write: CheckedContinuation<Void, Never>?
  private var readFailure = false
  private(set) var operations: [String] = []
  private struct Unavailable: Error {}

  func stream() -> AsyncStream<String> { events.stream }
  func synchronize(_ owner: AccountRef) {}
  func seed(_ entries: [RecentSearch], owner: AccountRef) { values[owner.id] = entries }
  func holdRead(_ owner: AccountRef) { heldReads.insert(owner.id) }
  func releaseRead(_ owner: AccountRef) {
    heldReads.remove(owner.id)
    reads.removeValue(forKey: owner.id)?.resume()
  }
  func holdNextWrite() { holdWrite = true }
  func releaseWrite() {
    write?.resume()
    write = nil
  }
  func failReads(_ fail: Bool) { readFailure = fail }
  func read(owner: AccountRef) async throws -> [RecentSearch] {
    let captured = values[owner.id] ?? []
    if heldReads.contains(owner.id) {
      await withCheckedContinuation {
        reads[owner.id] = $0
        events.continuation.yield("read:" + owner.id.userID)
      }
    } else {
      events.continuation.yield("read:" + owner.id.userID)
    }
    if readFailure { throw Unavailable() }
    return captured
  }
  func record(_ term: String, filter: SearchResultFilter, owner: AccountRef) async -> [RecentSearch]
  {
    if holdWrite {
      holdWrite = false
      await withCheckedContinuation {
        write = $0
        events.continuation.yield("record:" + term)
      }
    } else {
      events.continuation.yield("record:" + term)
    }
    operations.append(term)
    let entry = RecentSearch(id: UUID(), term: term, filter: filter, lastUsedAt: Date())
    values[owner.id, default: []].insert(entry, at: 0)
    return values[owner.id] ?? []
  }
  func clear(owner: AccountRef) {
    operations.append("clear")
    values[owner.id] = []
    events.continuation.yield("clear")
  }
  func remove(_ id: UUID, owner: AccountRef) -> [RecentSearch] {
    operations.append("remove")
    values[owner.id]?.removeAll { $0.id == id }
    events.continuation.yield("remove")
    return values[owner.id] ?? []
  }
}

@MainActor struct SearchHistoryModelTests {
  private let a = AccountRef(id: AccountID(userID: "a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "b"), sessionGeneration: 1)
  private func entry(_ term: String) -> RecentSearch {
    RecentSearch(id: UUID(), term: term, filter: .people, lastUsedAt: Date())
  }
  private func settle(_ model: SearchHistoryModel, until done: @MainActor () -> Bool) async throws {
    while !done() {
      try Task.checkCancellation()
      let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      withObservationTracking {
        _ = model.entries
        _ = model.loading
        _ = model.failed
      } onChange: {
        pair.continuation.yield(())
        pair.continuation.finish()
      }
      for await _ in pair.stream { break }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func oneRecentSearchCanBeRemovedAlone() async throws {
    let store = HistoryFixture()
    let old = entry("old")
    await store.seed([entry("kept"), old], owner: a)
    var events = await store.stream().makeAsyncIterator()
    let model = SearchHistoryModel(store: store, owner: a)
    model.reload()
    #expect(await events.next() == "read:a")
    try await settle(model) { model.entries.count == 2 }
    model.remove(old)
    #expect(await events.next() == "remove")
    try await settle(model) { model.entries.count == 1 }
    #expect(model.entries.map(\.term) == ["kept"])
  }

  @Test(.timeLimit(.minutes(1)))
  func aDelayedReadCannotReplaceAnExplicitSubmission() async throws {
    let store = HistoryFixture()
    await store.seed([entry("old")], owner: a)
    await store.holdRead(a)
    var events = await store.stream().makeAsyncIterator()
    let model = SearchHistoryModel(store: store, owner: a)
    model.reload()
    #expect(await events.next() == "read:a")
    model.record("new", filter: .latest)
    #expect(await events.next() == "record:new")
    try await settle(model) { model.entries.first?.term == "new" }
    await store.releaseRead(a)
    model.reload()
    #expect(await events.next() == "read:a")
    try await settle(model) { !model.loading }
    #expect(model.entries.map(\.term) == ["new", "old"])
  }

  /// Leaving the page (a pushed result or another tab) only pauses the history: entries stay,
  /// a held read is dropped, and reload and record work when the page appears again.
  @Test(.timeLimit(.minutes(1)))
  func disappearingAndReappearingKeepsHistoryUsable() async throws {
    let store = HistoryFixture()
    await store.seed([entry("kept")], owner: a)
    var events = await store.stream().makeAsyncIterator()
    let model = SearchHistoryModel(store: store, owner: a)
    model.reload()
    #expect(await events.next() == "read:a")
    try await settle(model) { !model.loading }
    await store.holdRead(a)
    model.reload()
    #expect(await events.next() == "read:a")
    model.suspend()
    #expect(!model.loading)
    #expect(model.entries.map(\.term) == ["kept"])
    await store.releaseRead(a)
    model.reload()
    #expect(await events.next() == "read:a")
    try await settle(model) { !model.loading }
    #expect(model.entries.map(\.term) == ["kept"])
    model.record("next", filter: .top)
    #expect(await events.next() == "record:next")
    try await settle(model) { model.entries.first?.term == "next" }
    #expect(model.entries.map(\.term) == ["next", "kept"])
  }

  @Test(.timeLimit(.minutes(1)))
  func switchingAccountsAndClosingDropOldReadPresentation() async throws {
    let store = HistoryFixture()
    await store.seed([entry("private-a")], owner: a)
    await store.seed([entry("private-b")], owner: b)
    await store.holdRead(a)
    var events = await store.stream().makeAsyncIterator()
    let modelA = SearchHistoryModel(store: store, owner: a)
    modelA.reload()
    #expect(await events.next() == "read:a")
    modelA.invalidate()
    let modelB = SearchHistoryModel(store: store, owner: b)
    modelB.reload()
    #expect(await events.next() == "read:b")
    try await settle(modelB) { !modelB.loading }
    #expect(modelB.entries.map(\.term) == ["private-b"])
    await store.releaseRead(a)
    modelB.invalidate()
    #expect(modelB.entries.isEmpty)
    #expect(!modelB.loading)
    #expect(!modelB.failed)
  }

  @Test(.timeLimit(.minutes(1)))
  func clearQueuesAfterSubmissionsAndCompletesForItsCapturedAccount() async throws {
    let store = HistoryFixture()
    var events = await store.stream().makeAsyncIterator()
    let model = SearchHistoryModel(store: store, owner: a)
    model.reload()
    #expect(await events.next() == "read:a")
    try await settle(model) { !model.loading }
    await store.holdNextWrite()
    model.record("one", filter: .top)
    #expect(await events.next() == "record:one")
    model.record("two", filter: .people)
    model.clear()
    model.invalidate()
    let modelB = SearchHistoryModel(store: store, owner: b)
    modelB.reload()
    await store.releaseWrite()
    #expect(await events.next() == "read:b")
    #expect(await events.next() == "record:two")
    #expect(await events.next() == "clear")
    try await settle(modelB) { !modelB.loading }
    #expect(await store.operations == ["one", "two", "clear"])
    #expect(modelB.entries.isEmpty)
    #expect(try await store.read(owner: a).isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func optionalHistoryRecoversFromReadFailureAndMatchesLocally() async throws {
    let store = HistoryFixture()
    await store.seed([entry("Swift Café"), entry("中文")], owner: a)
    await store.failReads(true)
    let model = SearchHistoryModel(store: store, owner: a)
    model.reload()
    try await settle(model) { model.failed }
    #expect(model.entries.isEmpty)
    await store.failReads(false)
    model.reload()
    try await settle(model) { !model.loading }
    #expect(!model.failed)
    #expect(model.matches(" swift ").map(\.term) == ["Swift Café"])
    #expect(model.matches("中文").map(\.term) == ["中文"])
    #expect(model.matches("").count == 2)
    // The entry for exactly the search on screen is not offered back over its own results.
    #expect(model.matches("swift café", current: .people).isEmpty)
    #expect(model.matches("swift café", current: .top).isEmpty)
    #expect(model.matches("swift", current: .people).map(\.term) == ["Swift Café"])
  }
}

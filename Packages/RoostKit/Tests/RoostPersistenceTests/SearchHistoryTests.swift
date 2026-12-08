import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct SearchHistoryTests {
  private func install(_ name: String, database: PersistenceActor) async throws -> AccountRef {
    let owner = AccountRef(id: AccountID(userID: name), sessionGeneration: 1)
    let context = UUID()
    let metadata = AccountMetadata(
      registration: AccountRegistration(id: owner.id, loginContextID: context),
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(metadata)
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return owner
  }

  @Test func oneTermKeepsItsLatestFilterAcrossRestartAndAccounts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("search.store")
    let database = try await PersistenceActor.open(url: url)
    let a = try await install("a", database: database)
    let b = try await install("b", database: database)
    let store = SearchHistoryStore(persistence: database)
    let first = try await store.record("  Swift from:reader\n", filter: .top, owner: a)
    _ = try await store.record("Swift from:reader", filter: .people, owner: a)
    _ = try await store.record("auth_token", filter: .latest, owner: b)
    let reopened = SearchHistoryStore(persistence: try await PersistenceActor.open(url: url))
    let entries = try await reopened.read(owner: a)
    #expect(entries.map(\.term) == ["Swift from:reader"])
    #expect(entries.map(\.filter) == [.people])
    #expect(entries.last?.id == first.first?.id)
    #expect(try await reopened.read(owner: b).map(\.term) == ["auth_token"])
  }

  @Test @MainActor func duplicateCategoriesCollapseOnReadAndAreRemovedOnResubmission() async throws
  {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let database = PersistenceActor(modelContainer: container)
    let owner = try await install("SYNTHETIC-reader", database: database)
    let context = ModelContext(container)
    for (index, filter) in [SearchResultFilter.top, .people, .photos, .videos].enumerated() {
      context.insert(
        SearchTokenRecord(
          accountKey: owner.id.storageKey, term: "SYNTHETIC query",
          resultContext: filter.rawValue, useOrder: Int64(index + 1),
          now: Date(timeIntervalSince1970: 1000)))
    }
    try context.save()
    let store = SearchHistoryStore(persistence: database)
    let read = try await store.read(owner: owner)
    #expect(read.count == 1 && read.first?.filter == .videos)
    let saved = try await store.record("SYNTHETIC query", filter: .people, owner: owner)
    #expect(saved.count == 1 && saved.first?.filter == .people)
    #expect(saved.first?.id == read.first?.id)
    let rows = try ModelContext(container).fetch(FetchDescriptor<SearchTokenRecord>())
    #expect(rows.count == 1)
  }

  @Test func historyIsBoundedAndRecencyDoesNotDependOnClockOrReadOrder() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("reader", database: database)
    let store = SearchHistoryStore(persistence: database)
    let now = Date(timeIntervalSince1970: 1_000)
    for index in 0...SearchHistoryStore.maximumEntries {
      _ = try await database.recordSearch(
        "query-\(index)", filter: .top, owner: owner,
        now: now.addingTimeInterval(-Double(index)))
    }
    let before = try await store.read(owner: owner)
    #expect(before.count == SearchHistoryStore.maximumEntries)
    #expect(before.first?.term == "query-30")
    #expect(!before.contains { $0.term == "query-0" })
    #expect(try await store.read(owner: owner) == before)
    let originalID = try #require(before.first { $0.term == "query-1" }?.id)
    let after = try await database.recordSearch(
      "query-1", filter: .top, owner: owner, now: now.addingTimeInterval(-500))
    #expect(after.count == SearchHistoryStore.maximumEntries)
    #expect(after.first?.id == originalID)
    #expect(after.first?.term == "query-1")
  }

  @Test func clearingSearchesKeepsAccountsPreferencesAndOtherAccountsSearches() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("a", database: database)
    let b = try await install("b", database: database)
    let store = SearchHistoryStore(persistence: database)
    let preferences = PreferenceStore(persistence: database)
    _ = try await store.record("token", filter: .top, owner: a)
    _ = try await store.record("cursor_token", filter: .top, owner: b)
    _ = try await preferences.write("latest", key: .homeSort, scope: .account(a.id), owner: a)
    let accounts = try await database.loadAccounts().accounts
    try await store.clear(owner: a)
    #expect(try await store.read(owner: a).isEmpty)
    #expect(try await store.read(owner: b).map(\.term) == ["cursor_token"])
    #expect(try await database.loadAccounts().accounts == accounts)
    #expect(try await preferences.read(.account(a.id), owner: a).value(.homeSort) == "latest")
  }

  @Test func oldOwnersAndRemovedAccountsCannotReadOrRecreateHistory() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("reader", database: database)
    let other = try await install("other", database: database)
    let store = SearchHistoryStore(persistence: database)
    _ = try await store.record("mine", filter: .top, owner: owner)
    _ = try await store.record("theirs", filter: .top, owner: other)
    let newer = AccountRef(id: owner.id, sessionGeneration: 2)
    await store.synchronize(newer)
    await #expect(throws: SearchHistoryError.self) { try await store.read(owner: owner) }
    await #expect(throws: SearchHistoryError.self) { try await store.clear(owner: owner) }
    await #expect(throws: SearchHistoryError.self) {
      try await store.record("stale", filter: .top, owner: owner)
    }
    let metadata = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == owner.id })
    let removal = try await database.beginRemoval(account: owner.id, expected: metadata.revision)
    await #expect(throws: SearchHistoryError.self) {
      try await store.record("pending", filter: .top, owner: newer)
    }
    try await database.completeRemoval(account: owner.id, expected: removal.revision)
    await #expect(throws: SearchHistoryError.self) { try await store.read(owner: newer) }
    #expect(try await store.read(owner: other).map(\.term) == ["theirs"])
  }

  @Test func invalidTermsDoNotChangeHistoryAndQuerySyntaxIsNotRewritten() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("reader", database: database)
    let store = SearchHistoryStore(persistence: database)
    let before = try await store.record("#中文 OR \"Mixed CASE\"", filter: .photos, owner: owner)
    for term in ["", " \n ", String(repeating: "😀", count: 513)] {
      await #expect(throws: SearchHistoryError.self) {
        try await store.record(term, filter: .top, owner: owner)
      }
    }
    #expect(try await store.read(owner: owner) == before)
    #expect(before.first?.term == "#中文 OR \"Mixed CASE\"")
  }

  @Test @MainActor func futureMetadataIsNotReinterpretedOrOverwritten() async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let database = PersistenceActor(modelContainer: container)
    let owner = try await install("reader", database: database)
    let context = ModelContext(container)
    let future = SearchTokenRecord(
      accountKey: owner.id.storageKey, term: "future", resultContext: "top", useOrder: 1,
      now: Date())
    future.formatVersion = 2
    context.insert(future)
    try context.save()
    let store = SearchHistoryStore(persistence: database)
    #expect(try await store.read(owner: owner).isEmpty)
    await #expect(throws: SearchHistoryError.self) {
      try await store.record("future", filter: .top, owner: owner)
    }
    _ = try await store.record("current", filter: .top, owner: owner)
    let rows = try ModelContext(container).fetch(FetchDescriptor<SearchTokenRecord>())
    #expect(rows.first { $0.term == "future" }?.formatVersion == 2)
    #expect(try await store.read(owner: owner).map(\.term) == ["current"])
  }

  @Test @MainActor func anExhaustedOrderFailsWithoutReplacingHistory() async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let database = PersistenceActor(modelContainer: container)
    let owner = try await install("reader", database: database)
    let context = ModelContext(container)
    context.insert(
      SearchTokenRecord(
        accountKey: owner.id.storageKey, term: "last", resultContext: "top",
        useOrder: Int64.max, now: Date()))
    try context.save()
    let store = SearchHistoryStore(persistence: database)
    let before = try await store.read(owner: owner)
    await #expect(throws: SearchHistoryError.self) {
      try await store.record("next", filter: .top, owner: owner)
    }
    #expect(try await store.read(owner: owner) == before)
  }

}

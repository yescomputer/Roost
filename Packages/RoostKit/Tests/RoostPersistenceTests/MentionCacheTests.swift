import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostPersistence

struct MentionCacheTests {
  private let a = AccountRef(id: AccountID(userID: "a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "b"), sessionGeneration: 1)
  private let instant = Date(timeIntervalSince1970: 1_000)
  private func user(
    _ id: String, username: String, name: String? = nil, visibility: UserVisibility = .visible,
    date: Date? = nil
  ) -> UserPatch {
    var value = UserPatch(id: UserIdentity(userID: id), fetchedAt: date ?? instant)
    value.username = .value(username)
    value.name = name.map(FieldInput.value) ?? .missing
    value.visibility = .value(visibility)
    return value
  }
  private func save(
    _ users: [UserPatch], owner: AccountRef, page: String, cache: TimelineFileCache,
    date: Date? = nil
  ) async throws {
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: page)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var entities = EntityDelta()
    entities.users = users
    let entries = users.map {
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "user-" + $0.id.userID), sortIndex: "opaque",
        content: .item(.user($0.id)))
    }
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: date ?? instant)
    let write = try await cache.prepareWrite(query: query, owner: owner)
    try await cache.write(store.archive(binding), ticket: write, now: date ?? instant)
  }

  @Test func cachedSuggestionsStayInTheirAccountAndPreferMatchingHandles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    try await save(
      [
        user("1", username: "reader"), user("2", username: "ReaderTwo"),
        user("3", username: "writer", name: "Reader friend"),
      ], owner: a, page: "a", cache: cache)
    try await save([user("4", username: "privateB")], owner: b, page: "b", cache: cache)
    let results = try await cache.mentionSuggestions(prefix: "READ", owner: a, now: instant)
    #expect(results.map(\.username) == ["reader", "ReaderTwo", "writer"])
    #expect(try await cache.mentionSuggestions(prefix: "private", owner: a, now: instant).isEmpty)
    #expect(
      try await cache.mentionSuggestions(prefix: "private", owner: b, now: instant).map(\.username)
        == ["privateB"])
  }

  @Test func newerUnavailableUsersSuppressOlderVisibleCopiesAndOldOwnersAreRejected() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    try await save([user("1", username: "reader")], owner: a, page: "old", cache: cache)
    let later = instant.addingTimeInterval(1)
    try await save(
      [user("1", username: "reader", visibility: .unavailable("gone"), date: later)],
      owner: a, page: "new", cache: cache, date: later)
    #expect(try await cache.mentionSuggestions(prefix: "rea", owner: a, now: later).isEmpty)
    await cache.synchronizeAccount(AccountRef(id: a.id, sessionGeneration: 2))
    await #expect(throws: TimelineCacheError.self) {
      try await cache.mentionSuggestions(prefix: "rea", owner: a, now: later)
    }
  }

  @Test func resultCountAndUsernamesAreBoundedWithoutGuessingMissingHandles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let users =
      (0..<20).map { user("\($0)", username: "reader\($0)") }
      + [user("invalid", username: "not a handle"), user("long", username: "abcdefghijklmnop")]
    try await save(users, owner: a, page: "users", cache: cache)
    let result = try await cache.mentionSuggestions(prefix: "", owner: a, now: instant)
    #expect(result.count == 8)
    #expect(result.allSatisfy { $0.username.hasPrefix("reader") })
    #expect(
      try await cache.mentionSuggestions(
        prefix: "abcdefghijklmnop", owner: a, now: instant
      ).isEmpty)
  }

  @Test func typingReusesTheSavedUserSetUntilAPageWriteChangesIt() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    try await save([user("1", username: "reader")], owner: a, page: "a", cache: cache)
    #expect(
      try await cache.mentionSuggestions(prefix: "r", owner: a, now: instant).map(\.username)
        == ["reader"])
    // The snapshot is not decoded again for the next keystroke.
    let path = try await cache.location(
      QueryIdentity(account: a.id, timeline: .search, filter: "a"))
    try Data("corrupt".utf8).write(to: path)
    #expect(
      try await cache.mentionSuggestions(prefix: "re", owner: a, now: instant).map(\.username)
        == ["reader"])
    try await save([user("2", username: "readerTwo")], owner: a, page: "b", cache: cache)
    #expect(
      try await cache.mentionSuggestions(prefix: "rea", owner: a, now: instant).map(\.username)
        == ["readerTwo"])
  }

  @Test func corruptAndExpiredSnapshotsDoNotProduceSuggestions() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let policy = TimelineCachePolicy(
      readFreshness: 10, retention: 100, cleanupInterval: 50, byteCapacity: 100_000,
      maximumEntryBytes: 50_000, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy)
    try await save([user("1", username: "reader")], owner: a, page: "old", cache: cache)
    #expect(
      try await cache.mentionSuggestions(
        prefix: "rea", owner: a, now: instant.addingTimeInterval(101)
      ).isEmpty)
    let path = try await cache.location(
      QueryIdentity(account: a.id, timeline: .search, filter: "old"))
    try Data("corrupt".utf8).write(to: path)
    #expect(try await cache.mentionSuggestions(prefix: "rea", owner: a, now: instant).isEmpty)
    try await cache.clear(account: a.id)
    #expect(try await cache.mentionSuggestions(prefix: "", owner: a, now: instant).isEmpty)
  }
}

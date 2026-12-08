import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct SeenTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-a"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 1_000)
  private func event(
    _ post: String, sort: String = "one", account: AccountRef? = nil, date: Date? = nil
  ) -> SeenObservation {
    let account = account ?? owner
    let query = QueryIdentity(account: account.id, timeline: .home)
    let occurrence = OccurrenceIdentity(
      entry: EntryIdentity(query: query, entryID: "entry-" + post),
      post: PostIdentity(postID: post), sortIndex: sort)
    return SeenObservation(owner: account, occurrence: occurrence, observedAt: date ?? now)
  }
  private func store(policy: SeenPolicy = .standard) async throws -> SeenStore {
    try SeenStore(persistence: await PersistenceActor.open(inMemory: true), policy: policy)
  }

  @Test func test_TIMELINE_08_sameMillisecondMRUSurvivesRestartAndDuplicateDelivery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("seen.store")
    let original = try SeenStore(persistence: await PersistenceActor.open(url: url))
    let a = event("A")
    #expect(try await original.observe(a).observationOrder == 1)
    #expect(try await original.observe(event("B")).observationOrder == 2)
    #expect(try await original.observe(event("C")).observationOrder == 3)
    #expect(try await original.observe(a).duplicate)
    let restarted = try SeenStore(persistence: await PersistenceActor.open(url: url))
    let snapshot = try await restarted.snapshot(owner: owner)
    #expect(snapshot.occurrences.map(\.identity.post.postID) == ["C", "B", "A"])
    #expect(snapshot.occurrences.map(\.observationOrder) == [3, 2, 1])
    let again = try await restarted.observe(event("A"))
    #expect(again.observationOrder == 4)
    #expect(try await restarted.observe(a).duplicate)
    #expect(try await restarted.snapshot(owner: owner).occurrences.first?.exposures == 2)
  }

  @Test func test_TIMELINE_07_accountsAndPositionsRemainSeparate() async throws {
    let store = try await store()
    let second = AccountRef(id: AccountID(userID: "fixture-b"), sessionGeneration: 1)
    _ = try await store.observe(event("same", sort: "one"))
    _ = try await store.observe(event("same", sort: "two"))
    _ = try await store.observe(event("same", account: second))
    #expect(try await store.snapshot(owner: owner).occurrences.count == 2)
    #expect(try await store.snapshot(owner: second).occurrences.count == 1)
    let changed = AccountRef(id: owner.id, sessionGeneration: 2)
    await store.synchronizeAccount(changed)
    await #expect(throws: SeenError.self) { try await store.observe(event("late")) }
    #expect(try await store.snapshot(owner: second).occurrences.count == 1)
    #expect(try await store.snapshot(owner: changed).occurrences.count == 2)
  }

  @Test func test_STORAGE_08_seenCleanupFollowsItsOwnRetentionAndInterval() async throws {
    let policy = SeenPolicy(
      retention: 100, cleanupInterval: 50, maximumOccurrences: 10, maximumEvents: 20)
    let store = try await store(policy: policy)
    _ = try await store.observe(event("old"))
    _ = try await store.observe(event("recent", date: now.addingTimeInterval(60)))
    #expect(try await store.cleanup(owner: owner, now: now.addingTimeInterval(11)).occurrences == 0)
    let cleaned = try await store.cleanup(owner: owner, now: now.addingTimeInterval(101))
    #expect(cleaned.occurrences == 1)
    #expect(cleaned.events == 1)
    #expect(
      try await store.snapshot(owner: owner).occurrences.map(\.identity.post.postID) == ["recent"])
    #expect(try await store.cleanup(owner: owner, now: now.addingTimeInterval(102)).skipped)
    #expect(try await store.observe(event("after-cleanup")).observationOrder == 3)
  }

  @Test func capacityFailurePreservesPendingRecordsAndSequence() async throws {
    let policy = SeenPolicy(
      retention: 10, cleanupInterval: 1, maximumOccurrences: 1, maximumEvents: 2)
    let store = try await store(policy: policy)
    let initial = event("A")
    _ = try await store.observe(initial)
    await #expect(throws: SeenError.self) { try await store.observe(event("B")) }
    #expect(try await store.observe(event("A")).observationOrder == 2)
    await #expect(throws: SeenError.self) { try await store.observe(event("A")) }
    #expect(try await store.observe(initial).duplicate)
    #expect(try await store.snapshot(owner: owner).occurrences.count == 1)
    #expect(try await store.snapshot(owner: owner).occurrences.first?.exposures == 2)
  }

}

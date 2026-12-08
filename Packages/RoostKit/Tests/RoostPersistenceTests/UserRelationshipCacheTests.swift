import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostPersistence

struct UserRelationshipCacheTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private let user = UserIdentity(userID: "synthetic-user")
  private let instant = Date(timeIntervalSince1970: 1_000)

  private func archive(_ owner: AccountRef, timeline: TimelineKind) async throws -> TimelineArchive
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: timeline, owner: user.userID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    delta.users = [UserPatch(id: user, fetchedAt: instant)]
    delta.relationships = [
      RelationshipPatch(
        account: owner.id, user: user, fetchedAt: instant,
        fields: [.muted: .value(false), .following: .value(true)])
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "header"),
      sortIndex: "opaque", content: .item(.user(user)))
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.pin(entry)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner,
          audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation),
      now: instant)
    return try await store.archive(binding)
  }
  private func hit(_ value: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let archive, _) = value else { throw TimelineError.wrongQuery }
    return archive
  }

  @Test(arguments: [RelationshipField.muted, .blocked])
  func confirmedRelationshipUpdatesSavedPagesAndSurvivesAColdReplay(_ field: RelationshipField)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let other = AccountRef(id: AccountID(userID: "another-owner"), sessionGeneration: 1)
    let pages = try await [
      archive(owner, timeline: .user), archive(owner, timeline: .home),
      archive(other, timeline: .user),
    ]
    for page in pages {
      let account = page.query.account == owner.id ? owner : other
      try await cache.write(
        page, ticket: cache.prepareWrite(query: page.query, owner: account), now: instant)
    }
    let pending = try await cache.prepareWrite(query: pages[0].query, owner: owner)
    var confirmed = UserRelationship(account: owner.id, user: user)
    confirmed.fields = [field: true]
    confirmed.fetchedAt = instant.addingTimeInterval(5)
    try await cache.saveRelationship(confirmed, owner: owner)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.write(pages[0], ticket: pending)
    }
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    for page in pages.prefix(2) {
      let saved = try hit(
        await cold.read(query: page.query, owner: owner, now: instant.addingTimeInterval(6)))
      #expect(saved.fetchedAt == instant && saved.entries == page.entries)
      let store = TimelineStore()
      let binding = try await store.bind(slotID: UUID(), query: page.query, account: owner)
      try await store.replay(saved, ticket: store.beginReplay(binding))
      let relationship = try #require(try await store.snapshot(binding).relationships[user])
      #expect(relationship.fields[field] == true && relationship.fields[.following] == true)
      if field == .muted { #expect(relationship.fields[.blocked] == nil) }
    }
    let untouched = try hit(await cold.read(query: pages[2].query, owner: other))
    #expect(untouched == pages[2])
    await #expect(throws: TimelineCacheError.wrongOwner) {
      try await cold.saveRelationship(confirmed, owner: other)
    }
    await cold.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: TimelineCacheError.superseded) {
      try await cold.saveRelationship(confirmed, owner: owner)
    }
  }

  @Test func olderArchivesStayCompatibleWithoutInventingRelationshipFields() async throws {
    let page = try await archive(owner, timeline: .user)
    var json = try #require(
      try JSONSerialization.jsonObject(with: JSONEncoder().encode(page)) as? [String: Any])
    json.removeValue(forKey: "relationships")
    let old = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONSerialization.data(withJSONObject: json))
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: old.query, account: owner)
    try await store.replay(old, ticket: store.beginReplay(binding))
    #expect(try await store.snapshot(binding).relationships[user] == nil)
    var value = UserRelationship(account: owner.id, user: user)
    value.fields[.blocked] = true
    value.fetchedAt = instant.addingTimeInterval(1)
    let next = try old.replacingRelationship(value)
    #expect(next.relationships?.first?.fields == [.blocked: true])
    #expect(next.fetchedAt == old.fetchedAt)
  }
}

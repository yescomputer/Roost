import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

struct ListCacheTests {
  @Test func editInvalidatesOldTicketsAndMemberCacheWhileDeleteRestoresAcrossColdLaunch()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "list-owner"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let cache = try TimelineFileCache(root: root)
    let list = ListSummary(id: "list", name: "Old", isPrivate: true, ownerID: owner.id.userID)
    func archive(_ owner: AccountRef, timeline: TimelineKind) async throws -> TimelineArchive {
      let query = QueryIdentity(
        account: owner.id, timeline: timeline, owner: timeline == .lists ? nil : "list")
      let store = TimelineStore()
      let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
      let ticket = try await store.begin(.refresh, binding: binding)
      let row = TimelineEntry(
        id: EntryIdentity(query: query, entryID: "list-occurrence"), sortIndex: "1",
        content: .item(.list(list)))
      try await store.commit(
        NormalizedBatch(
          entities: EntityDelta(),
          patch: TimelinePatch(
            query: query, direction: .refresh,
            instructions: [.add([row])], cursors: [:]), issues: []), ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation))
      return try await store.archive(binding)
    }
    await cache.synchronizeAccount(owner)
    await cache.synchronizeAccount(other)
    let directory = try await archive(owner, timeline: .lists)
    let members = try await archive(owner, timeline: .listMembers)
    let otherDirectory = try await archive(other, timeline: .lists)
    for (body, account) in [(directory, owner), (members, owner), (otherDirectory, other)] {
      let ticket = try await cache.prepareWrite(query: body.query, owner: account)
      try await cache.write(body, ticket: ticket)
    }
    let old = try await cache.prepareWrite(query: directory.query, owner: owner)
    let updated = ListSummary(id: "list", name: "New", isPrivate: false, ownerID: owner.id.userID)
    try await cache.saveListSummary(updated, owner: owner)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.write(directory, ticket: old)
    }
    if case .hit(let body, _) = try await cache.read(query: directory.query, owner: owner) {
      #expect(body.entries.first?.content == .item(.list(updated)))
    } else {
      Issue.record("Updated directory missing")
    }
    if case .hit = try await cache.read(query: members.query, owner: owner) {
      Issue.record("Stale member cache retained")
    }
    try await cache.saveListDeletion("list", owner: owner)
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    await cold.synchronizeAccount(owner)
    await cold.synchronizeAccount(other)
    if case .hit(let body, _) = try await cold.read(query: directory.query, owner: owner) {
      #expect(body.entries.isEmpty && body.deletedLists == ["list"])
    } else {
      Issue.record("Deletion marker missing")
    }
    if case .hit(let body, _) = try await cold.read(query: otherDirectory.query, owner: other) {
      #expect(body.entries.count == 1 && body.deletedLists == nil)
    } else {
      Issue.record("Other account changed")
    }
  }
}

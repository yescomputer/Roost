import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import Testing

struct PostManagementCacheTests {
  @Test func replyTopologySurvivesSavedRecordEncodingAndOldSavedRecordsRemainReadable() throws {
    var record = PostRecord(id: PostIdentity(postID: "reply"))
    record.author = UserIdentity(userID: "other")
    record.replyTo = PostIdentity(postID: "root")
    record.replyAuthor = UserIdentity(userID: "owner")
    record.conversation = record.replyTo
    let encoded = try JSONEncoder().encode(record)
    #expect(try JSONDecoder().decode(PostRecord.self, from: encoded) == record)
    let decoded = try JSONSerialization.jsonObject(with: encoded)
    var old = try #require(decoded as? [String: Any])
    old.removeValue(forKey: "conversation")
    old.removeValue(forKey: "replyAuthor")
    let restored = try JSONDecoder().decode(
      PostRecord.self,
      from: JSONSerialization.data(withJSONObject: old))
    #expect(restored.replyTo == record.replyTo)
    #expect(restored.conversation == nil && restored.replyAuthor == nil)
  }
  @Test func confirmedChangesMakeOnlyAffectedSavedPagesStaleAcrossColdLaunchAndRejectOldTickets()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "owner"), sessionGeneration: 1)
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let cache = try TimelineFileCache(root: root)
    let now = Date()
    func archive(_ account: AccountRef, timeline: TimelineKind, subject: String) async throws
      -> TimelineArchive
    {
      let query = QueryIdentity(account: account.id, timeline: timeline, owner: subject)
      let store = TimelineStore()
      let binding = try await store.bind(slotID: UUID(), query: query, account: account)
      let ticket = try await store.begin(.refresh, binding: binding)
      let row = TimelineEntry(
        id: EntryIdentity(query: query, entryID: "saved-row"), sortIndex: "1",
        content: .item(.user(UserIdentity(userID: subject))))
      try await store.commit(
        NormalizedBatch(
          entities: EntityDelta(),
          patch: TimelinePatch(
            query: query, direction: .refresh, instructions: [.add([row])], cursors: [:]),
          issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(
            account: account,
            audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation),
        now: now)
      return try await store.archive(binding)
    }
    let ownProfile = try await archive(owner, timeline: .user, subject: "owner")
    let focal = try await archive(owner, timeline: .post, subject: "managed-post")
    let unrelated = try await archive(owner, timeline: .user, subject: "unrelated")
    let another = try await archive(other, timeline: .user, subject: "other")
    for (body, account) in [
      (ownProfile, owner), (focal, owner), (unrelated, owner), (another, other),
    ] {
      let ticket = try await cache.prepareWrite(query: body.query, owner: account)
      try await cache.write(body, ticket: ticket, now: now)
    }
    let oldTicket = try await cache.prepareWrite(query: ownProfile.query, owner: owner)
    try await cache.invalidatePostManagement(
      PostIdentity(postID: "managed-post"), owner: owner,
      profileChanged: true)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.write(ownProfile, ticket: oldTicket)
    }
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    for (body, account, stale) in [
      (ownProfile, owner, true), (focal, owner, true),
      (unrelated, owner, false), (another, other, false),
    ] {
      if case .hit(let saved, let freshness) = try await cold.read(
        query: body.query, owner: account, now: now)
      {
        #expect(freshness == (stale ? .stale : .fresh))
        #expect(saved.entries == body.entries && saved.viewport == body.viewport)
      } else {
        Issue.record("Saved page disappeared")
      }
    }
  }
}

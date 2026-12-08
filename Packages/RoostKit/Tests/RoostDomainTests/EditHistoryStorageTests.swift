import Foundation
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain

struct EditHistoryStorageTests {
  @Test func versionsKeepTheirOwnBodiesAndRestoreMetadataWithoutReplacingOlderArchives() throws {
    let account = AccountID(userID: "viewer")
    let old = PostIdentity(postID: "old")
    let latest = PostIdentity(postID: "latest")
    let history = try #require(PostEditHistory(versions: [old, latest], containing: latest))
    var delta = EntityDelta()
    delta.posts = [old, latest].map { id in
      var patch = PostPatch(id: id)
      patch.content = .value(
        .plain(TextDocument(rawText: id.postID, textRevision: "fixture", indexUnit: .unicodeScalar))
      )
      patch.editHistory = .value(history)
      return patch
    }
    var store = EntityStore()
    try store.apply(delta, account: account, order: 2)
    let records = store.posts(account: account)
    #expect(records[old]?.post.content != records[latest]?.post.content)
    let query = QueryIdentity(account: account, timeline: .editHistory, owner: latest.postID)
    let binding = TimelineBinding(
      slotID: UUID(), identity: UUID(), query: query,
      account: AccountRef(id: account, sessionGeneration: 1))
    var state = TimelineState(query: query)
    state.entries = [old, latest].map { id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id.postID), sortIndex: "1",
        content: .item(.post(.present(id), repost: nil)))
    }
    let snapshot = TimelineSnapshot(binding: binding, state: state, posts: records, users: [:])
    let archive = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONEncoder().encode(TimelineArchive(snapshot: snapshot)))
    var restored = EntityStore()
    try restored.apply(archive.entityDelta, account: account, order: 0)
    #expect(
      restored.posts(account: account)[latest]?.post.editHistory == history
    )
    var clearing = PostPatch(id: latest)
    clearing.editHistory = .null
    delta.posts = [clearing]
    try store.apply(delta, account: account, order: 3)
    var stale = PostPatch(id: latest)
    stale.editHistory = .value(history)
    delta.posts = [stale]
    try store.apply(delta, account: account, order: 1)
    #expect(store.posts(account: account)[latest]?.post.editHistory == nil)
    let record = try #require(records[latest]?.post)
    var encoded = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
    encoded.removeValue(forKey: "editHistory")
    #expect(
      try JSONDecoder().decode(
        PostRecord.self, from: JSONSerialization.data(withJSONObject: encoded)
      ).editHistory == nil)
    var oldPatch = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(stale)) as? [String: Any])
    oldPatch.removeValue(forKey: "editHistory")
    #expect(
      try JSONDecoder().decode(
        PostPatch.self, from: JSONSerialization.data(withJSONObject: oldPatch)
      ).editHistory == nil)
  }
}

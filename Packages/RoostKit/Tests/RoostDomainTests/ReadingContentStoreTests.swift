import Foundation
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain

struct ReadingContentStoreTests {
  private let a = AccountID(userID: "fixture-a")
  private let b = AccountID(userID: "fixture-b")
  private let id = PostIdentity(postID: "post")
  private func patch() throws -> PostPatch {
    var patch = PostPatch(id: id)
    let text = TextDocument(rawText: "Body", textRevision: "reading", indexUnit: .utf16)
    patch.articlePreview = .value(
      ArticlePreview(
        id: "article", title: "Title", preview: "Summary",
        body: ArticleBody(
          blocks: [
            ArticleBlock(
              id: "block", kind: .paragraph, text: text,
              media: [], sources: [])
          ], cover: nil), readingStatus: .full, fetchedAt: Date(timeIntervalSince1970: 100)))
    patch.communityNote = .value(
      .provided(
        CommunityNoteContext(
          id: "note", title: "Context",
          text: "Note body", explanation: nil, sources: [],
          url: try #require(URL(string: "https://x.com/i/birdwatch/n/note")),
          fetchedAt: Date(timeIntervalSince1970: 100))))
    return patch
  }
  @Test func orderingAccountPartitionsAndMissingFieldsProtectReadingContent() throws {
    var store = EntityStore()
    var delta = EntityDelta()
    delta.posts = [try patch()]
    try store.apply(delta, account: a, order: 1)
    let saved = try #require(store.post(account: a, id: id))
    #expect(store.post(account: b, id: id) == nil)
    delta.posts = [PostPatch(id: id)]
    try store.apply(delta, account: a, order: 2)
    #expect(store.post(account: a, id: id) == saved)
    var clear = PostPatch(id: id)
    clear.articlePreview = .null
    clear.communityNote = .null
    delta.posts = [clear]
    try store.apply(delta, account: a, order: 3)
    delta.posts = [try patch()]
    try store.apply(delta, account: a, order: 1)
    try store.apply(delta, account: a, order: 0)
    #expect(store.post(account: a, id: id)?.articlePreview == nil)
    #expect(store.post(account: a, id: id)?.communityNote == nil)
  }
  @Test func archiveRestoresReadingContentButCannotOverrideFreshAbsence() throws {
    var store = EntityStore()
    var delta = EntityDelta()
    delta.posts = [try patch()]
    try store.apply(delta, account: a, order: 1)
    let record = try #require(store.post(account: a, id: id))
    let query = QueryIdentity(account: a, timeline: .post, owner: id.postID)
    let owner = AccountRef(id: a, sessionGeneration: 1)
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    var state = TimelineState(query: query)
    state.entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "focal"),
        sortIndex: "1", content: .item(.post(.present(id), repost: nil)))
    ]
    let archive = TimelineArchive(
      snapshot: TimelineSnapshot(
        binding: binding, state: state,
        posts: [id: PostProjection(post: record, viewer: ViewerState(account: a))], users: [:]))
    let saved = try JSONDecoder().decode(TimelineArchive.self, from: JSONEncoder().encode(archive))
    var reopened = EntityStore()
    try reopened.apply(saved.entityDelta, account: a, order: 0)
    #expect(reopened.post(account: a, id: id)?.articlePreview == record.articlePreview)
    #expect(reopened.post(account: a, id: id)?.communityNote == record.communityNote)
    var clear = PostPatch(id: id)
    clear.articlePreview = .null
    clear.communityNote = .null
    delta.posts = [clear]
    try reopened.apply(delta, account: a, order: 2)
    try reopened.apply(saved.entityDelta, account: a, order: 0)
    #expect(reopened.post(account: a, id: id)?.articlePreview == nil)
    #expect(reopened.post(account: a, id: id)?.communityNote == nil)
    #expect(record.withoutRepostedContent().articlePreview == nil)
    #expect(
      PostProjection(post: record, viewer: ViewerState(account: a)).deleted().post.communityNote
        == nil)
  }
  @Test func oldPostAndSummaryCachesStillDecode() throws {
    var raw = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(PostRecord(id: id))) as? [String: Any]
    )
    raw.removeValue(forKey: "communityNote")
    raw["articlePreview"] = ["id": "old-article", "preview": "Old summary"]
    let old = try JSONDecoder().decode(
      PostRecord.self, from: JSONSerialization.data(withJSONObject: raw))
    #expect(old.communityNote == nil && old.articlePreview?.body == nil)
  }
}

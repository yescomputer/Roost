import Foundation
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostDomain

struct TimelineWorkloadTests {
  private let account = AccountID(userID: "workload-owner")
  private var owner: AccountRef { AccountRef(id: account, sessionGeneration: 1) }

  private func post(_ id: String, likes: Int = 1) -> PostPatch {
    var patch = PostPatch(id: PostIdentity(postID: id))
    patch.counts[.likes] = .value(likes)
    return patch
  }
  private func entry(_ id: String, query: QueryIdentity) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-" + id), sortIndex: id,
      content: .item(.post(.present(PostIdentity(postID: id)), repost: nil)))
  }
  private func commit(
    _ store: TimelineStore, binding: TimelineBinding, entries: [TimelineEntry], delta: EntityDelta
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: binding.query, direction: .refresh, instructions: [.add(entries)]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  @Test func aSingleConfirmationStagesOnlyItsRowsInALargePartition() throws {
    var store = EntityStore()
    var delta = EntityDelta()
    delta.posts = (0..<20_000).map { post("post-\($0)") }
    try store.apply(delta, account: account, order: 1)
    let id = PostIdentity(postID: "post-100")
    let before = try #require(store.projection(account: account, id: id))
    delta.posts = [post(id.postID, likes: 2)]
    delta.postViewers = [
      PostViewerPatch(account: account, post: id, fields: [.liked: .value(true)])
    ]
    let prepared = try store.prepare(delta, account: account, order: 2)
    #expect(prepared.stagedEntityCount == 2)
    #expect(prepared.changedPosts == [id])
    #expect(prepared.changedUsers.isEmpty)
    #expect(store.projection(account: account, id: id) == before)
    store.commit(prepared)
    #expect(store.retainedCounts(account: account).posts == 20_000)
    #expect(store.projection(account: account, id: id)?.post.counts[.likes] == 2)
    #expect(store.projection(account: account, id: id)?.viewer.fields[.liked] == true)
    #expect(store.post(account: account, id: PostIdentity(postID: "post-101"))?.counts[.likes] == 1)
  }

  @Test func preparationFailureDoesNotConsumeRevisionOrInstallEarlierRows() throws {
    var store = EntityStore(revision: UInt64.max - 1)
    var delta = EntityDelta()
    delta.posts = [post("first"), post("second")]
    #expect(throws: EntityStoreError.self) {
      try store.prepare(delta, account: account, order: 1)
    }
    #expect(store.retainedCounts(account: account).posts == 0)
    delta.posts = [post("first")]
    try store.apply(delta, account: account, order: 1)
    #expect(store.post(account: account, id: PostIdentity(postID: "first"))?.counts[.likes] == 1)
  }

  @Test func activeDependenciesArePinnedAndClosedEntitiesRespectRecencyBudget() throws {
    var store = EntityStore(
      retention: TimelineEntityRetention(unreferencedPosts: 2, unreferencedUsers: 1))
    let query = QueryIdentity(account: account, timeline: .home)
    let binding = UUID()
    for index in 0..<10 {
      var delta = EntityDelta()
      delta.posts = [post("post-\(index)")]
      try store.apply(delta, account: account, order: UInt64(index + 1))
      if index == 0 {
        let refs = TimelineEntityReferences(entries: [entry("post-0", query: query)]) {
          store.post(account: account, id: $0)
        }
        store.retain(refs, binding: binding, account: account)
      }
      store.prune(account: account)
      #expect(store.retainedCounts(account: account).posts <= 3)
    }
    #expect(store.post(account: account, id: PostIdentity(postID: "post-0")) != nil)
    #expect(store.post(account: account, id: PostIdentity(postID: "post-7")) == nil)
    #expect(store.post(account: account, id: PostIdentity(postID: "post-8")) != nil)
    #expect(store.post(account: account, id: PostIdentity(postID: "post-9")) != nil)
    store.retain(nil, binding: binding, account: account)
    store.prune(account: account)
    #expect(store.retainedCounts(account: account).posts == 2)
    #expect(store.post(account: account, id: PostIdentity(postID: "post-0")) != nil)
    store.remove(account: account)
    #expect(store.retainedCounts(account: account).posts == 0)
  }

  @Test func pageSnapshotAndArchiveKeepOnlyReachableEntitiesIncludingNotificationAndReplyUsers()
    async throws
  {
    let store = TimelineStore(
      retention: TimelineEntityRetention(unreferencedPosts: 8, unreferencedUsers: 4))
    let query = QueryIdentity(account: account, timeline: .notifications)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let actor = UserIdentity(userID: "actor")
    let replyAuthor = UserIdentity(userID: "reply-author")
    let author = UserIdentity(userID: "author")
    let notification = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "notice"), sortIndex: "notice",
      content: .item(
        .notification(
          TimelineNotification(
            id: "notice", icon: nil, message: nil,
            targets: [.present(PostIdentity(postID: "root"))],
            actors: [actor]))))
    var root = post("root")
    root.author = .value(author)
    root.replyAuthor = .value(replyAuthor)
    root.quote = .value(.present(PostIdentity(postID: "quoted")))
    var quoted = post("quoted")
    quoted.quote = .value(.present(PostIdentity(postID: "root")))  // A cycle must terminate.
    var delta = EntityDelta()
    delta.posts = (0..<4_000).map { post("unrelated-\($0)") } + [root, quoted]
    delta.users = [actor, replyAuthor, author].map { id in
      var patch = UserPatch(id: id, fetchedAt: Date())
      patch.name = .value(id.userID)
      return patch
    }
    try await commit(store, binding: binding, entries: [notification], delta: delta)
    let snapshot = try await store.snapshot(binding)
    #expect(Set(snapshot.posts.keys) == [root.id, quoted.id])
    #expect(Set(snapshot.users.keys) == [actor, replyAuthor, author])
    let archive = try await store.archive(binding)
    #expect(Set(archive.posts.map(\.post.id)) == [root.id, quoted.id])
    #expect(Set(archive.users.map(\.id)) == [actor, replyAuthor, author])
    #expect(await store.retainedEntityCounts(account: account).posts == 10)
    await store.unbind(binding)
    #expect(await store.retainedEntityCounts(account: account).posts == 8)
  }

  @Test func aConfirmationDoesNotEmitASnapshotForAnUnrelatedPage() async throws {
    let store = TimelineStore()
    let aQuery = QueryIdentity(account: account, timeline: .home)
    let bQuery = QueryIdentity(account: account, timeline: .bookmarks)
    let a = try await store.bind(slotID: UUID(), query: aQuery, account: owner)
    let b = try await store.bind(slotID: UUID(), query: bQuery, account: owner)
    var delta = EntityDelta()
    delta.posts = [post("a")]
    try await commit(store, binding: a, entries: [entry("a", query: aQuery)], delta: delta)
    delta.posts = [post("b")]
    try await commit(store, binding: b, entries: [entry("b", query: bQuery)], delta: delta)
    var aEvents = try await store.snapshots(a).makeAsyncIterator()
    var bEvents = try await store.snapshots(b).makeAsyncIterator()
    _ = await aEvents.next()
    _ = await bEvents.next()
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "a"), account: owner)
    let updated = await aEvents.next()
    #expect(updated?.posts[PostIdentity(postID: "a")]?.viewer.fields[.liked] == true)
    await store.unbind(b)
    // finish preserves any already-buffered event, so an unwanted fan-out is observable here.
    #expect(await bEvents.next() == nil)
    #expect(try await store.snapshot(a).posts.count == 1)
  }

  @Test func dependencyChangesPinTheNewClosureBeforeEviction() async throws {
    let store = TimelineStore(
      retention: TimelineEntityRetention(unreferencedPosts: 0, unreferencedUsers: 0))
    let query = QueryIdentity(account: account, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let oldAuthor = UserIdentity(userID: "old-author")
    let newAuthor = UserIdentity(userID: "new-author")
    func user(_ id: UserIdentity) -> UserPatch {
      var patch = UserPatch(id: id, fetchedAt: Date())
      patch.name = .value(id.userID)
      return patch
    }
    var root = post("root")
    root.author = .value(oldAuthor)
    root.quote = .value(.present(PostIdentity(postID: "old-quote")))
    var oldQuote = post("old-quote")
    oldQuote.author = .value(oldAuthor)
    var delta = EntityDelta()
    delta.posts = [root, oldQuote]
    delta.users = [user(oldAuthor)]
    try await commit(store, binding: binding, entries: [entry("root", query: query)], delta: delta)
    #expect(await store.retainedEntityCounts(account: account).posts == 2)
    root.author = .value(newAuthor)
    root.quote = .value(.present(PostIdentity(postID: "new-quote")))
    var newQuote = post("new-quote")
    newQuote.author = .value(newAuthor)
    delta.posts = [root, newQuote]
    delta.users = [user(newAuthor)]
    try await commit(store, binding: binding, entries: [entry("root", query: query)], delta: delta)
    let snapshot = try await store.snapshot(binding)
    #expect(Set(snapshot.posts.keys) == [root.id, newQuote.id])
    #expect(Set(snapshot.users.keys) == [newAuthor])
    #expect(await store.retainedEntityCounts(account: account).posts == 2)
    #expect(await store.retainedEntityCounts(account: account).users == 1)
    await store.unbind(binding)
    #expect(await store.retainedEntityCounts(account: account).posts == 0)
    #expect(await store.retainedEntityCounts(account: account).users == 0)
  }

  @Test func zeroDetachedBudgetDoesNotHideAnOwnProfileConfirmation() async throws {
    let store = TimelineStore(
      retention: TimelineEntityRetention(unreferencedPosts: 0, unreferencedUsers: 0))
    let query = QueryIdentity(account: account, timeline: .home)
    _ = try await store.bind(slotID: UUID(), query: query, account: owner)
    var profile = UserPatch(id: UserIdentity(userID: account.userID), fetchedAt: Date())
    profile.name = .value("Confirmed")
    #expect(try await store.applyOwnProfile(profile, account: owner).name == "Confirmed")
    #expect(await store.retainedEntityCounts(account: account).users == 0)
  }

}

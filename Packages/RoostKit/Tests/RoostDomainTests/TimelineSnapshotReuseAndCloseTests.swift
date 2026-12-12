import Foundation
import RoostIdentity
import RoostText
import Testing

@testable import RoostDomain

struct TimelineSnapshotReuseAndCloseTests {
  private let account = AccountID(userID: "reuse-owner")
  private var owner: AccountRef { AccountRef(id: account, sessionGeneration: 1) }

  private func post(
    _ id: String, author: UserIdentity? = nil, text: String? = nil, likes: Int = 1,
    quote: PostIdentity? = nil
  ) -> PostPatch {
    var patch = PostPatch(id: PostIdentity(postID: id))
    if let author { patch.author = .value(author) }
    if let text {
      patch.content = .value(
        .plain(TextDocument(rawText: text, textRevision: text, indexUnit: .unicodeScalar)))
    }
    patch.counts[.likes] = .value(likes)
    if let quote { patch.quote = .value(.present(quote)) }
    return patch
  }

  private func user(_ id: UserIdentity, name: String, followers: Int = 10) -> UserPatch {
    var patch = UserPatch(id: id, fetchedAt: Date(timeIntervalSince1970: 1_000))
    patch.name = .value(name)
    patch.username = .value(name.lowercased())
    patch.followers = .value(followers)
    return patch
  }

  private func entry(_ id: String, query: QueryIdentity) -> TimelineEntry {
    TimelineEntry(
      id: EntryIdentity(query: query, entryID: "entry-" + id), sortIndex: id,
      content: .item(.post(.present(PostIdentity(postID: id)), repost: nil)))
  }

  private func delta(posts: [PostPatch]) -> EntityDelta {
    var value = EntityDelta()
    value.posts = posts
    return value
  }

  private func startObserver(
    _ store: TimelineStore, binding: TimelineBinding, scope: TimelineSnapshotScope = .full
  ) async throws -> Task<Void, any Error> {
    let stream = try await store.snapshots(binding, scope: scope)
    return Task {
      for await _ in stream {
        try await Task.sleep(for: .seconds(60))
      }
    }
  }

  private func commitInstructions(
    _ store: TimelineStore, binding: TimelineBinding, instructions: [TimelineInstruction],
    delta: EntityDelta = EntityDelta(),
    cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: binding.query, direction: .refresh, instructions: instructions,
          cursors: cursors),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  private func commit(
    _ store: TimelineStore, binding: TimelineBinding, entries: [TimelineEntry],
    delta: EntityDelta, cursors: [CursorPosition: FieldInput<TimelineCursor>] = [:]
  ) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: binding.query, direction: .refresh, instructions: [.add(entries)],
          cursors: cursors),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  private func largePage(
    query: QueryIdentity, count: Int = 300
  ) -> (entries: [TimelineEntry], delta: EntityDelta) {
    var entries: [TimelineEntry] = []
    var delta = EntityDelta()
    entries.reserveCapacity(count)
    delta.posts.reserveCapacity(count)
    delta.users.reserveCapacity(count)
    delta.relationships.reserveCapacity(count)
    for index in 0..<count {
      let postID = "post-\(index)"
      let author = UserIdentity(userID: "user-\(index)")
      entries.append(entry(postID, query: query))
      delta.posts.append(post(postID, author: author, text: "body-\(index)", likes: index + 1))
      delta.users.append(user(author, name: "User\(index)", followers: 100 + index))
      delta.relationships.append(
        RelationshipPatch(
          account: query.account, user: author, fetchedAt: Date(timeIntervalSince1970: 1_000),
          fields: [.following: .value(index.isMultiple(of: 2))]))
    }
    return (entries, delta)
  }

  @Test func closeForViewportAvoidsProjectionBuildAndPreservesCloseSemantics() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: account, timeline: .home)
    let slotID = UUID()
    let binding = try await store.bind(slotID: slotID, query: query, account: owner)
    let page = largePage(query: query)
    try await commit(store, binding: binding, entries: page.entries, delta: page.delta)
    #expect(await store.snapshotProjectionBuildCount == 0)

    var events = try await store.snapshots(binding).makeAsyncIterator()
    _ = await events.next()
    let buildsBeforeClose = await store.snapshotProjectionBuildCount
    #expect(buildsBeforeClose == 1)
    #expect(await store.cachedProjectionCount == 1)

    let newerAnchor = ViewportAnchor(entryID: "entry-post-10", offset: 12)
    let staleAnchor = ViewportAnchor(entryID: "entry-post-1", offset: 1)
    try await store.setViewport(newerAnchor, binding: binding, observation: 5)
    let closed = try await store.closeForViewport(binding, viewport: staleAnchor, observation: 4)
    #expect(closed == TimelineStore.ClosedViewport(hasEntries: true, viewport: newerAnchor))
    #expect(await store.snapshotProjectionBuildCount == buildsBeforeClose)
    #expect(await store.bindingCount == 0)
    #expect(await store.cachedProjectionCount == 0)
    #expect(await events.next() == nil)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store.closeForViewport(binding)
    }

    // Non-empty page clearing its anchor to nil reports hasEntries == true and viewport == nil.
    let second = try await store.bind(slotID: slotID, query: query, account: owner)
    try await commit(
      store, binding: second, entries: [entry("post-0", query: query)],
      delta: delta(posts: [post("post-0")]))
    try await store.setViewport(
      ViewportAnchor(entryID: "entry-post-0", offset: 8), binding: second, observation: 1)
    let cleared = try await store.closeForViewport(second, viewport: nil, observation: 2)
    #expect(cleared == TimelineStore.ClosedViewport(hasEntries: true, viewport: nil))

    // Empty page reports hasEntries == false and still unbinds cleanly.
    let empty = try await store.bind(slotID: slotID, query: query, account: owner)
    let closedEmpty = try await store.closeForViewport(empty)
    #expect(closedEmpty == TimelineStore.ClosedViewport(hasEntries: false, viewport: nil))
    #expect(await store.bindingCount == 0)

    // Superseded binding cannot unbind a newer binding in the same slot.
    let superseded = try await store.bind(slotID: slotID, query: query, account: owner)
    let otherQuery = QueryIdentity(account: account, timeline: .bookmarks)
    let active = try await store.bind(slotID: slotID, query: otherQuery, account: owner)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store.closeForViewport(superseded)
    }
    #expect(await store.bindingCount == 1)

    // Existing public close(_:) still returns the full TimelineArchive and unbinds.
    try await commit(
      store, binding: active, entries: [entry("post-0", query: otherQuery)],
      delta: delta(posts: [post("post-0")]))
    let archive = try await store.close(active)
    #expect(archive.entries.count == 1)
    #expect(archive.posts.count == 1)
    #expect(await store.bindingCount == 0)
  }

  @Test func observedPageReusesProjectionAcrossLoadTransitionsWithLiveStateAndTombstones()
    async throws
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: account, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let page = largePage(query: query)
    try await commit(
      store, binding: binding, entries: page.entries, delta: page.delta,
      cursors: [.bottom: .value(TimelineCursor(token: "bottom-1"))])

    // Unobserved snapshot calls must not retain cached dictionaries.
    let unobservedFirst = try await store.snapshot(binding)
    let unobservedSecond = try await store.snapshot(binding)
    #expect(unobservedFirst.posts.count == 300)
    #expect(unobservedSecond.posts.count == 300)
    #expect(await store.cachedProjectionCount == 0)
    #expect(await store.snapshotProjectionBuildCount == 2)

    // Starting an observer populates the bounded projection cache once.
    var events = try await store.snapshots(binding).makeAsyncIterator()
    let initial = try #require(await events.next())
    #expect(initial.contentRevision != 0)
    #expect(await store.cachedProjectionCount == 1)
    let buildsAfterObserve = await store.snapshotProjectionBuildCount
    #expect(buildsAfterObserve == 3)

    for step in 0..<20 {
      let ticket = try await store.begin(.append, binding: binding)
      let loading = try #require(await events.next())
      #expect(loading.contentRevision == initial.contentRevision)
      #expect(loading.state.loads[.append] == .loading(ticket.requestID))
      #expect(loading.posts.count == 300)

      await store.fail(ticket, reason: .offline)
      let failed = try #require(await events.next())
      #expect(failed.contentRevision == initial.contentRevision)
      #expect(failed.state.loads[.append] == .failed(.offline))

      let anchor = ViewportAnchor(entryID: "entry-post-\(step)", offset: Double(step))
      try await store.setViewport(anchor, binding: binding, observation: UInt64(step + 1))
      let direct = try await store.snapshot(binding)
      #expect(direct.state.viewport == anchor)
      #expect(direct.posts.count == 300)
      #expect(direct.users.count == 300)
      #expect(direct.relationships.count == 300)
      #expect(await store.snapshotProjectionBuildCount == buildsAfterObserve)
    }

    // Account tombstones stay live even when entity projections are reused.
    try await store.applyListDeletion("unrelated-list", account: owner)
    let afterListDelete = try await store.snapshot(binding)
    #expect(afterListDelete.deletedLists.contains("unrelated-list"))
    #expect(await store.snapshotProjectionBuildCount == buildsAfterObserve)

    await store.unbind(binding)
    #expect(await store.cachedProjectionCount == 0)
  }

  @Test func mutationsDeletionsAndSessionSwitchesNeverReadStaleCachedProjections() async throws {
    let store = TimelineStore()
    let homeQuery = QueryIdentity(account: account, timeline: .home)
    let detailQuery = QueryIdentity(account: account, timeline: .post, owner: "quoted")
    let home = try await store.bind(slotID: UUID(), query: homeQuery, account: owner)
    let detail = try await store.bind(slotID: UUID(), query: detailQuery, account: owner)

    let author1 = UserIdentity(userID: "u1")
    let author2 = UserIdentity(userID: "u2")
    let rootID = PostIdentity(postID: "root")
    let quotedID = PostIdentity(postID: "quoted")
    var initialDelta = EntityDelta()
    initialDelta.posts = [
      post("root", author: author1, text: "root-v1", likes: 5, quote: quotedID),
      post("quoted", author: author2, text: "quoted-v1", likes: 2),
    ]
    initialDelta.postViewers = [
      PostViewerPatch(account: account, post: rootID, fields: [.liked: .value(false)])
    ]
    initialDelta.users = [
      user(author1, name: "Alice", followers: 10),
      user(author2, name: "Bob", followers: 20),
    ]
    try await commit(
      store, binding: home, entries: [entry("root", query: homeQuery)], delta: initialDelta)

    var events = try await store.snapshots(home).makeAsyncIterator()
    let first = try #require(await events.next())
    #expect(first.posts[rootID]?.viewer.fields[.liked] == false)
    #expect(first.posts[rootID]?.post.counts[.likes] == 5)
    #expect(await store.cachedProjectionCount == 1)

    // 1. Post interaction mutation invalidates cache and updates counts + viewer fields.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: rootID, account: owner)
    let afterLike = try #require(await events.next())
    #expect(afterLike.contentRevision != first.contentRevision)
    #expect(afterLike.posts[rootID]?.viewer.fields[.liked] == true)
    #expect(afterLike.posts[rootID]?.post.counts[.likes] == 6)

    // 2. Relationship mutation on referenced author invalidates cache.
    _ = try await store.applyRelationship(.muted, value: true, user: author1, account: owner)
    let afterMute = try #require(await events.next())
    #expect(afterMute.contentRevision != afterLike.contentRevision)
    #expect(afterMute.relationships[author1]?.fields[.muted] == true)

    // 3. Follow mutation updates both relationship and follower count on referenced quoted author.
    try await store.applyFollow(true, user: author2, followerChange: 1, account: owner)
    let afterFollow = try #require(await events.next())
    #expect(afterFollow.contentRevision != afterMute.contentRevision)
    #expect(afterFollow.relationships[author2]?.fields[.following] == true)
    #expect(afterFollow.users[author2]?.followers == 21)

    // 4. Cross-slot commit updating the quoted post invalidates home's cached projection.
    try await commit(
      store, binding: detail, entries: [entry("quoted", query: detailQuery)],
      delta: delta(posts: [post("quoted", author: author2, text: "quoted-v2", likes: 3)]))
    let afterCrossSlot = try #require(await events.next())
    #expect(afterCrossSlot.contentRevision != afterFollow.contentRevision)
    if case .plain(let doc) = afterCrossSlot.posts[quotedID]?.post.content {
      #expect(doc.rawText == "quoted-v2")
    } else {
      Issue.record("Expected updated quoted post text")
    }

    // 5. Repost retirement invalidates cache and exposes updated tombstone.
    let retiredWrapper = PostIdentity(postID: "wrapper-1")
    try await store.retireReposts([retiredWrapper], account: owner)
    let afterRetire = try await store.snapshot(home)
    #expect(afterRetire.contentRevision != afterCrossSlot.contentRevision)
    #expect(afterRetire.removedReposts.contains(retiredWrapper))

    // 6. Confirmed post deletion scrubs the cached post projection immediately.
    try await store.applyPostDeletion(rootID, account: owner)
    let afterDelete = try #require(await events.next())
    #expect(afterDelete.deletedPosts.contains(rootID))
    #expect(afterDelete.posts[rootID]?.viewer.visibility == .unavailable("deleted"))
    #expect(afterDelete.posts[rootID]?.post.content == nil)

    // 7. Advancing account session unbinds old bindings and clears cached projections.
    let nextSession = AccountRef(id: account, sessionGeneration: 2)
    await store.synchronizeAccount(nextSession)
    #expect(await store.cachedProjectionCount == 0)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store.snapshot(home)
    }

    // 8. Removing an account clears cached projections for its observed slots.
    let reopened = try await store.bind(slotID: UUID(), query: homeQuery, account: nextSession)
    var reopenedEvents = try await store.snapshots(reopened).makeAsyncIterator()
    _ = await reopenedEvents.next()
    #expect(await store.cachedProjectionCount == 1)
    await store.removeAccount(account)
    #expect(await store.cachedProjectionCount == 0)
    #expect(await reopenedEvents.next() == nil)
  }

  @Test func droppingLastObserverReleasesCachedProjection() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: account, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    try await commit(
      store, binding: binding, entries: [entry("post-0", query: query)],
      delta: delta(posts: [post("post-0")]))

    let firstTask = try await startObserver(store, binding: binding)
    let buildsAfterFirst = await store.snapshotProjectionBuildCount
    #expect(await store.cachedProjectionCount == 1)

    let secondTask = try await startObserver(store, binding: binding)
    #expect(await store.snapshotProjectionBuildCount == buildsAfterFirst)
    #expect(await store.cachedProjectionCount == 1)

    // Cancelling one of two observers keeps the cache warm for the remaining observer.
    firstTask.cancel()
    _ = try? await firstTask.value
    await Task.yield()
    let ticket = try await store.begin(.refresh, binding: binding)
    await store.fail(ticket, reason: .cancelled)
    #expect(await store.snapshotProjectionBuildCount == buildsAfterFirst)
    #expect(await store.cachedProjectionCount == 1)

    // Cancelling the final observer releases the cached projection dictionary.
    secondTask.cancel()
    _ = try? await secondTask.value
    for _ in 0..<200 {
      if await store.cachedProjectionCount == 0 { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await store.cachedProjectionCount == 0)
  }

  @Test func lightweightScopesSkipFullProjectionBuildAndCacheAcross300PostsUpdatesAndClear()
    async throws
  {
    let store = TimelineStore()
    let query = QueryIdentity(account: account, timeline: .user, owner: account.userID)
    let ownUser = UserIdentity(provider: account.provider, userID: account.userID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)

    let page = largePage(query: query, count: 300)
    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "owner-header"), sortIndex: "999999",
        content: .item(.user(ownUser)))
    ]
    entries.append(contentsOf: page.entries)
    var initialDelta = page.delta
    initialDelta.users.append(user(ownUser, name: "OwnerV1", followers: 42))
    initialDelta.relationships.append(
      RelationshipPatch(
        account: account, user: ownUser, fetchedAt: Date(timeIntervalSince1970: 1_000),
        fields: [.following: .value(false)]))

    try await commit(
      store, binding: binding, entries: entries, delta: initialDelta,
      cursors: [.bottom: .value(TimelineCursor(token: "bottom-1"))])
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    var stateOnlyEvents = try await store.snapshots(binding, scope: .stateOnly).makeAsyncIterator()
    var headerEvents = try await store.snapshots(binding, scope: .ownProfileHeader)
      .makeAsyncIterator()

    let stateInitial = try #require(await stateOnlyEvents.next())
    let headerInitial = try #require(await headerEvents.next())
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    #expect(stateInitial.state.entries.count == 301)
    #expect(stateInitial.posts.isEmpty)
    #expect(stateInitial.users.isEmpty)
    #expect(stateInitial.relationships.isEmpty)
    #expect(stateInitial.contentRevision != 0)
    #expect(stateInitial.postInteractionDelta == nil)

    #expect(headerInitial.state.entries.count == 301)
    #expect(headerInitial.posts.isEmpty)
    #expect(headerInitial.users.count == 1)
    #expect(headerInitial.users[ownUser]?.name == "OwnerV1")
    #expect(headerInitial.users[ownUser]?.followers == 42)
    #expect(headerInitial.relationships.count == 1)
    #expect(headerInitial.relationships[ownUser]?.fields[.following] == false)
    #expect(headerInitial.contentRevision == stateInitial.contentRevision)
    #expect(headerInitial.postInteractionDelta == nil)

    // Load transitions emit updated state without building or caching full projections.
    let loadTicket = try await store.begin(.append, binding: binding)
    let stateLoading = try #require(await stateOnlyEvents.next())
    let headerLoading = try #require(await headerEvents.next())
    #expect(stateLoading.state.loads[.append] == .loading(loadTicket.requestID))
    #expect(headerLoading.state.loads[.append] == .loading(loadTicket.requestID))
    #expect(stateLoading.contentRevision == stateInitial.contentRevision)
    #expect(headerLoading.contentRevision == headerInitial.contentRevision)
    await store.fail(loadTicket, reason: .offline)
    let stateFailed = try #require(await stateOnlyEvents.next())
    let headerFailed = try #require(await headerEvents.next())
    #expect(stateFailed.state.loads[.append] == .failed(.offline))
    #expect(headerFailed.state.loads[.append] == .failed(.offline))
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    // Narrow post interaction updates revision without building or COWing full post dictionaries.
    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "post-0"), account: owner)
    let stateAfterLike = try #require(await stateOnlyEvents.next())
    let headerAfterLike = try #require(await headerEvents.next())
    #expect(stateAfterLike.contentRevision != stateInitial.contentRevision)
    #expect(stateAfterLike.posts.isEmpty)
    #expect(stateAfterLike.postInteractionDelta == nil)
    #expect(headerAfterLike.contentRevision == stateAfterLike.contentRevision)
    #expect(headerAfterLike.posts.isEmpty)
    #expect(headerAfterLike.users.count == 1)
    #expect(headerAfterLike.postInteractionDelta == nil)
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    // Own user and relationship updates propagate to ownProfileHeader while stateOnly stays empty.
    var updatedOwn = UserPatch(id: ownUser, fetchedAt: Date(timeIntervalSince1970: 2_000))
    updatedOwn.name = .value("OwnerV2")
    updatedOwn.followers = .value(99)
    _ = try await store.applyOwnProfile(updatedOwn, account: owner)
    let stateAfterProfile = try #require(await stateOnlyEvents.next())
    let headerAfterProfile = try #require(await headerEvents.next())
    #expect(stateAfterProfile.users.isEmpty)
    #expect(headerAfterProfile.users.count == 1)
    #expect(headerAfterProfile.users[ownUser]?.name == "OwnerV2")
    #expect(headerAfterProfile.users[ownUser]?.followers == 99)

    _ = try await store.applyRelationship(.muted, value: true, user: ownUser, account: owner)
    let stateAfterRel = try #require(await stateOnlyEvents.next())
    let headerAfterRel = try #require(await headerEvents.next())
    #expect(stateAfterRel.relationships.isEmpty)
    #expect(headerAfterRel.relationships.count == 1)
    #expect(headerAfterRel.relationships[ownUser]?.fields[.muted] == true)
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    // Single-shot snapshot and archive still return full entities without retaining a full cache.
    let singleFull = try await store.snapshot(binding)
    #expect(singleFull.posts.count == 300)
    #expect(singleFull.users.count == 301)
    #expect(singleFull.relationships.count == 301)
    let archive = try await store.archive(binding)
    #expect(archive.posts.count == 300)
    #expect(archive.users.count == 301)
    let buildsAfterFullReads = await store.snapshotProjectionBuildCount
    #expect(buildsAfterFullReads == 2)
    #expect(await store.cachedProjectionCount == 0)

    // Clearing the page drops the page reference; ownProfileHeader must not leak ownUser from LRU.
    try await commitInstructions(store, binding: binding, instructions: [.clear])
    let stateCleared = try #require(await stateOnlyEvents.next())
    let headerCleared = try #require(await headerEvents.next())
    #expect(stateCleared.state.entries.isEmpty)
    #expect(headerCleared.state.entries.isEmpty)
    #expect(headerCleared.users.isEmpty)
    #expect(headerCleared.relationships.isEmpty)
    #expect(await store.snapshotProjectionBuildCount == buildsAfterFullReads)
    #expect(await store.cachedProjectionCount == 0)

    // Referencing only another user must also keep ownProfileHeader empty.
    let otherUser = UserIdentity(provider: account.provider, userID: "other-only")
    var otherDelta = EntityDelta()
    otherDelta.users = [user(otherUser, name: "OtherOnly")]
    try await commitInstructions(
      store, binding: binding,
      instructions: [
        .clear,
        .add([
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "other-header"), sortIndex: "100",
            content: .item(.user(otherUser)))
        ]),
      ],
      delta: otherDelta)
    _ = try #require(await stateOnlyEvents.next())
    let headerOtherOnly = try #require(await headerEvents.next())
    #expect(headerOtherOnly.users.isEmpty)
    #expect(headerOtherOnly.relationships.isEmpty)

    // Unavailable visibility on a referenced own user stays intact (never bypassed).
    var unavailableOwn = UserPatch(id: ownUser, fetchedAt: Date(timeIntervalSince1970: 3_000))
    unavailableOwn.visibility = .value(.unavailable("suspended"))
    var unavailableDelta = EntityDelta()
    unavailableDelta.users = [unavailableOwn]
    try await commitInstructions(
      store, binding: binding,
      instructions: [
        .clear,
        .add([
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "unavailable-header"), sortIndex: "100",
            content: .item(.user(ownUser)))
        ]),
      ],
      delta: unavailableDelta)
    _ = try #require(await stateOnlyEvents.next())
    let headerUnavailable = try #require(await headerEvents.next())
    #expect(headerUnavailable.users.count == 1)
    #expect(headerUnavailable.users[ownUser]?.visibility == .unavailable("suspended"))
    #expect(await store.snapshotProjectionBuildCount == buildsAfterFullReads)
    #expect(await store.cachedProjectionCount == 0)

    // Unbinding terminates lightweight streams and rejects subsequent subscriptions.
    await store.unbind(binding)
    #expect(await stateOnlyEvents.next() == nil)
    #expect(await headerEvents.next() == nil)
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store.snapshots(binding, scope: .stateOnly)
    }
    await #expect(throws: OwnershipError.superseded) {
      _ = try await store.snapshots(binding, scope: .ownProfileHeader)
    }
  }

  @Test func mixedObserversShareBindingAndDropFullCacheWhenLastFullObserverLeaves() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: account, timeline: .user, owner: account.userID)
    let ownUser = UserIdentity(provider: account.provider, userID: account.userID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)

    let page = largePage(query: query, count: 300)
    var entries: [TimelineEntry] = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "owner-header"), sortIndex: "999999",
        content: .item(.user(ownUser)))
    ]
    entries.append(contentsOf: page.entries)
    var initialDelta = page.delta
    initialDelta.users.append(user(ownUser, name: "MixedOwner", followers: 15))
    try await commit(
      store, binding: binding, entries: entries, delta: initialDelta,
      cursors: [.bottom: .value(TimelineCursor(token: "bottom-1"))])

    // Lightweight observers start without building or caching full projections.
    var headerEvents = try await store.snapshots(binding, scope: .ownProfileHeader)
      .makeAsyncIterator()
    let headerInitial = try #require(await headerEvents.next())
    #expect(headerInitial.posts.isEmpty)
    #expect(headerInitial.users.count == 1)
    let stateTask = try await startObserver(store, binding: binding, scope: .stateOnly)
    #expect(await store.snapshotProjectionBuildCount == 0)
    #expect(await store.cachedProjectionCount == 0)

    // Joining full observers populates and reuses the full cache alongside lightweight observers.
    let firstFullTask = try await startObserver(store, binding: binding, scope: .full)
    #expect(await store.snapshotProjectionBuildCount == 1)
    #expect(await store.cachedProjectionCount == 1)

    let secondFullTask = try await startObserver(store, binding: binding, scope: .full)
    #expect(await store.snapshotProjectionBuildCount == 1)
    #expect(await store.cachedProjectionCount == 1)

    let ticket1 = try await store.begin(.append, binding: binding)
    _ = try #require(await headerEvents.next())
    await store.fail(ticket1, reason: .offline)
    _ = try #require(await headerEvents.next())
    #expect(await store.snapshotProjectionBuildCount == 1)
    #expect(await store.cachedProjectionCount == 1)

    // Dropping a lightweight observer or one of two full observers keeps the full cache warm.
    stateTask.cancel()
    _ = try? await stateTask.value
    firstFullTask.cancel()
    _ = try? await firstFullTask.value
    await Task.yield()
    let ticket2 = try await store.begin(.append, binding: binding)
    _ = try #require(await headerEvents.next())
    await store.fail(ticket2, reason: .cancelled)
    _ = try #require(await headerEvents.next())
    #expect(await store.snapshotProjectionBuildCount == 1)
    #expect(await store.cachedProjectionCount == 1)

    // Dropping the last full observer clears the full cache even while ownProfileHeader stays live.
    secondFullTask.cancel()
    _ = try? await secondFullTask.value
    for _ in 0..<200 {
      if await store.cachedProjectionCount == 0 { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await store.cachedProjectionCount == 0)

    // Subsequent loads, interactions, and profile updates serve ownProfileHeader with zero full builds.
    let ticket3 = try await store.begin(.append, binding: binding)
    let headerLoading = try #require(await headerEvents.next())
    #expect(headerLoading.state.loads[.append] == .loading(ticket3.requestID))
    await store.fail(ticket3, reason: .offline)
    let headerFailed = try #require(await headerEvents.next())
    #expect(headerFailed.state.loads[.append] == .failed(.offline))

    _ = try await store.confirmPostInteraction(
      .like, value: true, outcome: .applied, post: PostIdentity(postID: "post-1"), account: owner)
    _ = try #require(await headerEvents.next())

    var renamed = UserPatch(id: ownUser, fetchedAt: Date(timeIntervalSince1970: 2_500))
    renamed.name = .value("MixedOwnerUpdated")
    _ = try await store.applyOwnProfile(renamed, account: owner)
    let headerUpdated = try #require(await headerEvents.next())
    #expect(headerUpdated.posts.isEmpty)
    #expect(headerUpdated.users[ownUser]?.name == "MixedOwnerUpdated")
    #expect(await store.snapshotProjectionBuildCount == 1)
    #expect(await store.cachedProjectionCount == 0)

    await store.unbind(binding)
    #expect(await headerEvents.next() == nil)
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Testing

@testable import RoostUI

private actor RemovalWrites: PostMutationPerforming {
  private var pending: CheckedContinuation<MutationOutcome, any Error>?
  private(set) var calls = 0
  nonisolated let entered = TestEvents<Void>()
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    calls += 1
    return try await withCheckedThrowingContinuation {
      pending = $0
      entered.send(())
    }
  }
  func answer(_ outcome: MutationOutcome?) {
    if let outcome {
      pending?.resume(returning: outcome)
    } else {
      pending?.resume(throwing: URLError(.badServerResponse))
    }
    pending = nil
  }
  var waiting: Bool { pending != nil }
}

private struct RefusedRemovalSave: RepostRemovalSaving {
  func saveRepostRemoval(_ removal: ConfirmedRepostRemoval, owner: AccountRef) async throws -> Set<
    PostIdentity
  > {
    throw CocoaError(.fileWriteOutOfSpace)
  }
}

struct RepostRemovalTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private let original = PostIdentity(postID: "synthetic-original")
  private let ownWrapper = PostIdentity(postID: "synthetic-own-wrapper")
  private let otherWrapper = PostIdentity(postID: "synthetic-other-wrapper")

  private func page(
    _ store: TimelineStore, account: AccountRef? = nil, timeline: TimelineKind = .home
  )
    async throws -> TimelineBinding
  {
    let account = account ?? owner
    let query = QueryIdentity(account: account.id, timeline: timeline)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    try await refresh(store, binding: binding)
    return binding
  }

  private func batch(_ binding: TimelineBinding, ownID: PostIdentity? = nil) -> NormalizedBatch {
    let query = binding.query
    let ownWrapper = ownID ?? self.ownWrapper
    let actor = UserIdentity(userID: owner.id.userID)
    let other = UserIdentity(userID: "synthetic-other")
    var post = PostPatch(id: original)
    post.content = .value(
      .plain(
        TextDocument(
          rawText: "Original stays readable", textRevision: "1", indexUnit: .unicodeScalar)))
    post.author = .value(other)
    post.counts[.reposts] = .value(4)
    var mine = PostPatch(id: ownWrapper)
    mine.author = .value(actor)
    mine.repost = .value(.present(original))
    var theirs = PostPatch(id: otherWrapper)
    theirs.author = .value(other)
    theirs.repost = .value(.present(original))
    var entities = EntityDelta()
    entities.posts = [post, mine, theirs]
    entities.postViewers = [
      PostViewerPatch(
        account: binding.account.id, post: original, fields: [.reposted: .value(true)],
        visibility: .value(.visible))
    ]
    let own = TimelineItemContent.post(
      .present(ownWrapper),
      repost: RepostContext(outerPost: ownWrapper, actor: actor, original: .present(original)))
    let foreign = TimelineItemContent.post(
      .present(otherWrapper),
      repost: RepostContext(outerPost: otherWrapper, actor: other, original: .present(original)))
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "own"), sortIndex: "9", content: .item(own)),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "original"), sortIndex: "8",
        content: .item(.post(.present(original), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "other"), sortIndex: "7", content: .item(foreign)),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "mixed"), sortIndex: "6",
        content: .module([
          TimelineModuleItem(id: "mine", content: own),
          TimelineModuleItem(id: "theirs", content: foreign),
        ])),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "only-own"), sortIndex: "5",
        content: .module([TimelineModuleItem(id: "mine", content: own)])),
    ]
    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: query, direction: .refresh, instructions: [.clear, .add(entries)]), issues: [])
  }

  private func refresh(_ store: TimelineStore, binding: TimelineBinding) async throws {
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(batch(binding), ticket: ticket, lease: lease(ticket))
  }

  private func lease(_ ticket: TimelineLoadTicket) -> RequestLease {
    RequestLease(
      credential: CredentialRef(
        account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
  }

  private func rows(_ store: TimelineStore, binding: TimelineBinding) async throws
    -> [TimelineEntryRow]
  {
    try await TimelineProjector().project(store.snapshot(binding))
  }

  @Test func cachedOuterDetailKeepsOriginalActionsAndConfirmedRemoval() async throws {
    let source = TimelineStore()
    let home = try await page(source)
    let saved = try await source.archive(home)
    let cold = TimelineStore()
    let detail = try await cold.bind(
      slotID: UUID(),
      query: QueryIdentity(account: owner.id, timeline: .post, owner: ownWrapper.postID),
      account: owner)
    #expect(try await cold.seedEntityPage(detail, archive: saved))
    let shown = try await rows(cold, binding: detail)
    guard case .post(let post) = shown.first?.children.first?.content else {
      Issue.record("Missing seeded repost detail")
      return
    }
    #expect(post.id == original && post.available && post.repostedBy != nil)
    #expect(post.text.map { String($0.characters) } == "Original stays readable")
    #expect(post.counts[.reposts] == 4)
    #expect(shown.first?.occurrences.first?.post == original)
    _ = try await cold.confirmPostInteraction(
      .repost, value: false, outcome: .applied, post: original, account: owner)
    #expect(try await rows(cold, binding: detail).isEmpty)
    #expect(try await cold.snapshot(detail).posts[original]?.post.content != nil)
  }

  @Test(arguments: [RelationshipField.muted, .blocked], [false, true])
  func repostsRespectBothOriginalAuthorAndActor(field: RelationshipField, actor: Bool)
    async throws
  {
    let store = TimelineStore()
    let home = try await page(store)
    let profile = try await page(store, timeline: .user)
    let user = UserIdentity(userID: actor ? owner.id.userID : "synthetic-other")
    try await commitRelationships(
      [
        RelationshipPatch(
          account: owner.id, user: user, fetchedAt: Date(), fields: [field: .value(true)])
      ], store: store, account: owner)
    let shown = try await rows(store, binding: home)
    #expect(shown.map(\.id.entryID) == (actor ? ["original", "other", "mixed"] : []))
    #expect(try await rows(store, binding: profile).count == 5)
  }

  @Test(arguments: [4, 999])
  func incompatibleFormatNeedsRefetchAndKeepsConfirmedRemovals(format: Int)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = TimelineStore()
    let home = try await page(source)
    let oldBody = try await source.archive(home)
    let cache = try TimelineFileCache(root: root)
    try await cache.write(oldBody, ticket: cache.prepareWrite(query: home.query, owner: owner))
    let files = try #require(
      FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    let file = try #require((files.allObjects as? [URL])?.first { $0.pathExtension == "snapshot" })
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    object["formatVersion"] = format
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    await cache.close()
    let cold = try TimelineFileCache(root: root)
    // Local state changes must never certify a page written in another format.
    try await cold.updateViewport(nil, query: home.query, owner: owner)
    _ = try await cold.saveRepostRemoval(
      ConfirmedRepostRemoval(original: original, outerPosts: [ownWrapper], repostCount: 3),
      owner: owner)
    try await cold.savePostDeletion(original, owner: owner)
    guard case .miss(.incompatible) = try await cold.read(query: home.query, owner: owner) else {
      Issue.record("An old or future format was replayed from memory")
      return
    }
    await cold.close()
    let reopened = try TimelineFileCache(root: root)
    guard case .miss(.incompatible) = try await reopened.read(query: home.query, owner: owner)
    else {
      Issue.record("An old or future format was replayed from disk")
      return
    }
    #expect(
      try await reopened.entityArchive(
        query: QueryIdentity(account: owner.id, timeline: .post, owner: ownWrapper.postID),
        owner: owner) == nil)
    // A cold write (without reading any old page) must retain deletion and retirement markers.
    await reopened.close()
    let refreshed = try TimelineFileCache(root: root)
    try await refreshed.write(
      oldBody, ticket: refreshed.prepareWrite(query: home.query, owner: owner))
    guard case .hit(let saved, _) = try await refreshed.read(query: home.query, owner: owner) else {
      Issue.record("A fresh write did not replace the obsolete cache")
      return
    }
    #expect(saved.deletedPosts == [original] && saved.removedReposts == [ownWrapper])
    #expect(saved.posts.first { $0.post.id == original }?.post.content == nil)
    let restored = TimelineStore()
    let binding = try await restored.bind(slotID: UUID(), query: home.query, account: owner)
    try await restored.replay(saved, ticket: restored.beginReplay(binding))
    let shown = try await rows(restored, binding: binding)
    #expect(shown.map(\.id.entryID) == ["original", "other", "mixed"])
    #expect(
      shown.flatMap(\.children).allSatisfy {
        if case .post(let post) = $0.content { return !post.available && post.text == nil }
        return false
      })
  }

  @Test func confirmedUnrepostRemovesOwnOccurrencesAndKeepsOriginalAndOtherActors() async throws {
    let store = TimelineStore()
    let home = try await page(store)
    let profile = try await page(store, timeline: .user)
    let other = AccountRef(id: AccountID(userID: "synthetic-second"), sessionGeneration: 1)
    let otherHome = try await page(store, account: other)
    #expect(try await rows(store, binding: home).count == 5)
    _ = try await store.confirmPostInteraction(
      .repost, value: false, outcome: .applied, post: original, account: owner)
    for binding in [home, profile] {
      let shown = try await rows(store, binding: binding)
      #expect(shown.map(\.id.entryID) == ["original", "other", "mixed"])
      #expect(shown.last?.children.map(\.id) == ["theirs"])
      #expect(shown.flatMap(\.occurrences).count == 3)
      let projection = try await store.snapshot(binding).posts[original]
      #expect(
        projection?.post.counts[.reposts] == 3 && projection?.viewer.fields[.reposted] == false)
      #expect(projection?.viewer.visibility == .visible && projection?.post.content != nil)
    }
    #expect(try await rows(store, binding: otherHome).count == 5)
  }

  @Test func retiredWrapperCannotReturnFromLateReadRefreshOrOlderReplayAndNewRepostCanAppear()
    async throws
  {
    let store = TimelineStore()
    let home = try await page(store)
    let oldArchive = try await store.archive(home)
    let pending = try await store.begin(.refresh, binding: home)
    _ = try await store.confirmPostInteraction(
      .repost, value: false, outcome: .applied, post: original, account: owner)
    try await store.commit(batch(home), ticket: pending, lease: lease(pending))
    #expect(try await rows(store, binding: home).count == 3)
    #expect(try await store.snapshot(home).posts[original]?.viewer.fields[.reposted] == false)
    try await refresh(store, binding: home)
    #expect(try await rows(store, binding: home).count == 3)
    let reopened = try await store.bind(slotID: UUID(), query: home.query, account: owner)
    try await store.replay(oldArchive, ticket: store.beginReplay(reopened))
    #expect(try await rows(store, binding: reopened).count == 3)
    let saved = try JSONDecoder().decode(
      TimelineArchive.self, from: JSONEncoder().encode(await store.archive(home)))
    let cold = TimelineStore()
    let restored = try await cold.bind(slotID: UUID(), query: home.query, account: owner)
    try await cold.replay(saved, ticket: cold.beginReplay(restored))
    #expect(try await rows(cold, binding: restored).count == 3)
    _ = try await store.confirmPostInteraction(
      .repost, value: true, outcome: .applied, post: original, account: owner)
    let fresh = try await store.begin(.refresh, binding: home)
    try await store.commit(
      batch(home, ownID: PostIdentity(postID: "synthetic-new-wrapper")), ticket: fresh,
      lease: lease(fresh))
    #expect(try await rows(store, binding: home).count == 5)
    #expect(try await store.snapshot(home).removedReposts == [ownWrapper])
  }

  @Test(.timeLimit(.minutes(1))) func refusedOrSupersededUnrepostDoesNotRetireAnyWrapper()
    async throws
  {
    let store = TimelineStore()
    let home = try await page(store)
    let writes = RemovalWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let target = PostInteractionTarget(owner: owner, post: original, action: .repost)
    let changes = await coordinator.changes()
    await coordinator.submit(false, target: target, confirmed: true)
    _ = try await writes.entered.next()
    #expect(try await rows(store, binding: home).count == 5)
    await writes.answer(nil)
    for await (key, state) in changes where key == target {
      if state == .failed(false) { break }
    }
    #expect(await coordinator.state(for: target) == .failed(false))
    #expect(try await store.snapshot(home).removedReposts.isEmpty)
    #expect(try await rows(store, binding: home).count == 5)
    await coordinator.submit(false, target: target, confirmed: true)
    _ = try await writes.entered.next()
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    let replaced = try await page(store, account: next)
    await writes.answer(.applied)
    for await (key, state) in changes where key == target {
      if case .pending = state { continue }
      break
    }
    #expect(await coordinator.state(for: target) != .pending(false))
    #expect(try await store.snapshot(replaced).removedReposts.isEmpty)
    #expect(try await rows(store, binding: replaced).count == 5)
    await store.removeAccount(owner.id)
    let added = try await page(
      store, account: AccountRef(id: owner.id, sessionGeneration: next.sessionGeneration + 1))
    #expect(try await store.snapshot(added).removedReposts.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func closedDiskPagesAndPendingCacheWritesKeepConfirmedRemovalWithTheirAccount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let home = try await page(store)
    let closedStore = TimelineStore()
    let closed = try await page(closedStore, timeline: .search)
    let alternate = PostIdentity(postID: "synthetic-closed-wrapper")
    let ticket = try await closedStore.begin(.refresh, binding: closed)
    try await closedStore.commit(
      batch(closed, ownID: alternate), ticket: ticket, lease: lease(ticket))
    let oldHome = try await store.archive(home)
    let oldClosed = try await closedStore.close(closed)
    let legacyData = try JSONEncoder().encode(oldHome)
    let legacyObject = try #require(
      JSONSerialization.jsonObject(with: legacyData) as? [String: Any])
    #expect(legacyObject["removedReposts"] == nil)
    #expect(try JSONDecoder().decode(TimelineArchive.self, from: legacyData) == oldHome)
    try await cache.write(oldHome, ticket: cache.prepareWrite(query: home.query, owner: owner))
    try await cache.write(oldClosed, ticket: cache.prepareWrite(query: closed.query, owner: owner))
    let other = AccountRef(id: AccountID(userID: "synthetic-second"), sessionGeneration: 1)
    let otherHome = try await page(store, account: other)
    let otherArchive = try await store.archive(otherHome)
    try await cache.write(
      otherArchive, ticket: cache.prepareWrite(query: otherHome.query, owner: other))
    let stale = try await cache.prepareWrite(query: home.query, owner: owner)
    let writes = RemovalWrites()
    let coordinator = PostInteractionCoordinator(
      store: store, performer: writes, persistence: cache)
    let events = await coordinator.events()
    await coordinator.submit(
      false, target: PostInteractionTarget(owner: owner, post: original, action: .repost),
      confirmed: true)
    _ = try await writes.entered.next()
    await writes.answer(.alreadySatisfied)
    var iterator = events.makeAsyncIterator()
    let event = try #require(await iterator.next())
    #expect(event.cacheSaved == true)
    #expect(try await store.snapshot(home).removedReposts == [ownWrapper, alternate])
    await #expect(throws: TimelineCacheError.self) { try await cache.write(oldHome, ticket: stale) }
    await cache.close()
    let reopenedCache = try TimelineFileCache(root: root)
    for query in [home.query, closed.query] {
      guard case .hit(let saved, _) = try await reopenedCache.read(query: query, owner: owner)
      else {
        Issue.record("Missing saved page")
        continue
      }
      #expect(saved.fetchedAt == oldHome.fetchedAt || saved.fetchedAt == oldClosed.fetchedAt)
      #expect(saved.removedReposts == [ownWrapper, alternate])
      #expect(saved.posts.first { $0.post.id == original }?.viewer.fields[.reposted] == false)
      // Already-satisfied confirmation never decrements the known count twice.
      #expect(saved.posts.first { $0.post.id == original }?.post.counts[.reposts] == 4)
      let cold = TimelineStore()
      let bound = try await cold.bind(slotID: UUID(), query: query, account: owner)
      try await cold.replay(saved, ticket: cold.beginReplay(bound))
      #expect(try await rows(cold, binding: bound).count == 3)
    }
    guard
      case .hit(let untouched, _) = try await reopenedCache.read(
        query: otherHome.query, owner: other)
    else {
      Issue.record("Missing other account")
      return
    }
    #expect(untouched == otherArchive)
    // A newly opened cache adopts retirement evidence before accepting a later body write.
    try await reopenedCache.write(
      oldHome, ticket: reopenedCache.prepareWrite(query: home.query, owner: owner))
    guard
      case .hit(let protected, _) = try await reopenedCache.read(query: home.query, owner: owner)
    else {
      Issue.record("Missing protected replacement")
      return
    }
    #expect(protected.removedReposts == [ownWrapper, alternate])
    let replaced = AccountRef(id: owner.id, sessionGeneration: 2)
    await reopenedCache.synchronizeAccount(replaced)
    await #expect(throws: TimelineCacheError.self) {
      try await reopenedCache.saveRepostRemoval(
        ConfirmedRepostRemoval(original: original, outerPosts: [otherWrapper], repostCount: 0),
        owner: owner)
    }
  }

  @MainActor @Test(.timeLimit(.minutes(1)))
  func cacheFailureWarnsWithoutRepeatingSuccessfulRemoteCancellation() async throws {
    let store = TimelineStore()
    let home = try await page(store)
    let writes = RemovalWrites()
    let coordinator = PostInteractionCoordinator(
      store: store, performer: writes, persistence: RefusedRemovalSave())
    let model = PostInteractionsModel(coordinator: coordinator)
    // Register both model streams before the controlled confirmation.
    await model.prepareObservation()
    let target = PostInteractionTarget(owner: owner, post: original, action: .repost)
    await coordinator.submit(false, target: target, confirmed: true)
    _ = try await writes.entered.next()
    await writes.answer(.applied)
    try await waitForObservation { model.cacheWriteFailed }
    #expect(model.cacheWriteFailed && model.failure == nil)
    #expect(await coordinator.state(for: target) == .idle)
    #expect(await writes.calls == 1)
    #expect(try await rows(store, binding: home).count == 3)
  }
}

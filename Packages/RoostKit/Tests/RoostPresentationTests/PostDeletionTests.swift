import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostProtocol
import RoostText
import Testing

@testable import RoostUI

private actor ControlledDeletion: PostDeleting {
  private var pending: CheckedContinuation<Void, any Error>?
  private(set) var calls = 0
  var waiting: Bool { pending != nil }
  func delete(_ post: PostIdentity, owner: AccountRef) async throws {
    calls += 1
    try await withCheckedThrowingContinuation { pending = $0 }
  }
  func answer(_ confirmed: Bool) {
    if confirmed {
      pending?.resume()
    } else {
      pending?.resume(throwing: URLError(.badServerResponse))
    }
    pending = nil
  }
}

private actor RefusedDeletionSave: PostDeletionSaving {
  private(set) var calls = 0
  func savePostDeletion(_ post: PostIdentity, owner: AccountRef) async throws {
    calls += 1
    throw CocoaError(.fileWriteOutOfSpace)
  }
}

struct PostDeletionTests {
  @Test func deletingAThreadRootKeepsItsReplyAndDescendantAcrossArchiveReplay() async throws {
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .user, owner: owner.id.userID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let child = PostIdentity(postID: "SYNTHETIC-child")
    let descendant = PostIdentity(postID: "SYNTHETIC-descendant")
    let initial = batch(binding)
    var delta = initial.entities
    for (id, parent) in [(child, original), (descendant, child)] {
      var patch = PostPatch(id: id)
      patch.author = .value(UserIdentity(userID: owner.id.userID))
      patch.replyTo = .value(parent)
      patch.conversation = .value(original)
      patch.content = .value(
        .plain(TextDocument(rawText: id.postID, textRevision: "1", indexUnit: .utf16)))
      delta.posts.append(patch)
    }
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "SYNTHETIC-thread"),
      sortIndex: "10",
      content: .module(
        [original, child, descendant].map {
          TimelineModuleItem(id: $0.postID, content: .post(.present($0), repost: nil))
        }))
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.clear, .add([entry])]),
        issues: []), ticket: ticket, lease: lease(ticket))
    try await store.applyPostDeletion(original, account: owner)
    let archive = try await store.archive(binding)
    let cold = TimelineStore()
    let restored = try await cold.bind(slotID: UUID(), query: query, account: owner)
    try await cold.replay(archive, ticket: cold.beginReplay(restored))
    for (system, page) in [(store, binding), (cold, restored)] {
      let shown = try await rows(system, binding: page)
      #expect(shown.first { $0.id == original }?.available == false)
      #expect(shown.first { $0.id == child }?.available == true)
      #expect(shown.first { $0.id == descendant }?.available == true)
      #expect(shown.first { $0.id == child }?.replyTo == original)
    }
  }
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private let original = PostIdentity(postID: "synthetic-own-post")
  private let quote = PostIdentity(postID: "synthetic-quote")
  private let unrelated = PostIdentity(postID: "synthetic-unrelated")
  private let wrapper = PostIdentity(postID: "synthetic-wrapper")

  private func batch(_ binding: TimelineBinding) -> NormalizedBatch {
    func text(_ id: PostIdentity, _ body: String, author: UserIdentity) -> PostPatch {
      var patch = PostPatch(id: id)
      patch.author = .value(author)
      patch.content = .value(
        .plain(TextDocument(rawText: body, textRevision: "1", indexUnit: .unicodeScalar)))
      return patch
    }
    let actor = UserIdentity(userID: owner.id.userID)
    let other = UserIdentity(userID: "synthetic-other")
    let own = text(original, "Own content that must leave saved pages", author: actor)
    var quoted = text(quote, "The quoting post stays readable", author: other)
    quoted.quote = .value(.present(original))
    var outer = text(wrapper, "RT @someone: Own content that must leave saved pages", author: other)
    outer.repost = .value(.present(original))
    var entities = EntityDelta()
    entities.posts = [
      own, quoted, outer, text(unrelated, "Unrelated stays readable", author: other),
    ]
    entities.postViewers = entities.posts.map {
      PostViewerPatch(
        account: binding.account.id, post: $0.id, fields: [:], visibility: .value(.visible))
    }
    func entry(_ id: String, _ item: TimelineItemContent, sort: String) -> TimelineEntry {
      TimelineEntry(
        id: EntryIdentity(query: binding.query, entryID: id), sortIndex: sort, content: .item(item))
    }
    let repost = TimelineItemContent.post(
      .present(original),
      repost: RepostContext(outerPost: wrapper, actor: other, original: .present(original)))
    let entries = [
      entry("original", .post(.present(original), repost: nil), sort: "9"),
      entry("quote", .post(.present(quote), repost: nil), sort: "8"),
      entry("repost", repost, sort: "7"),
      TimelineEntry(
        id: EntryIdentity(query: binding.query, entryID: "mixed"), sortIndex: "6",
        content: .module([
          TimelineModuleItem(id: "deleted", content: .post(.present(original), repost: nil)),
          TimelineModuleItem(id: "retained", content: .post(.present(unrelated), repost: nil)),
        ])),
    ]
    return NormalizedBatch(
      entities: entities,
      patch: TimelinePatch(
        query: binding.query, direction: .refresh, instructions: [.clear, .add(entries)]),
      issues: [])
  }

  private func page(
    _ store: TimelineStore, account: AccountRef? = nil, timeline: TimelineKind = .home
  )
    async throws -> TimelineBinding
  {
    let account = account ?? owner
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: account.id, timeline: timeline),
      account: account)
    try await refresh(store, binding: binding)
    return binding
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
  private func rows(_ store: TimelineStore, binding: TimelineBinding) async throws -> [PostRowModel]
  {
    try await TimelineProjector().project(store.snapshot(binding)).flatMap(\.children).compactMap {
      if case .post(let post) = $0.content { return post }
      return nil
    }
  }

  @Test
  func confirmedDeletionKeepsTombstonesAcrossReadsReplayAndQuotesWithoutChangingOtherAccounts()
    async throws
  {
    let store = TimelineStore()
    let home = try await page(store)
    let details = try await page(store, timeline: .post)
    let other = AccountRef(id: AccountID(userID: "synthetic-second"), sessionGeneration: 1)
    let otherHome = try await page(store, account: other)
    let oldArchive = try await store.archive(home)
    let late = try await store.begin(.refresh, binding: home)
    try await store.applyPostDeletion(original, account: owner)
    try await store.commit(batch(home), ticket: late, lease: lease(late))
    try await refresh(store, binding: home)
    for binding in [home, details] {
      let shown = try await rows(store, binding: binding)
      #expect(
        shown.filter { $0.id == original }.allSatisfy {
          !$0.available && $0.text == nil && $0.deletedByYou
        })
      #expect(shown.first { $0.id == quote }?.available == true)
      #expect(shown.first { $0.id == quote }?.quote?.available == false)
      #expect(shown.first { $0.id == unrelated }?.available == true)
      let archive = try await store.archive(binding)
      #expect(archive.posts.first { $0.post.id == original }?.post.content == nil)
      let event = try #require(archive.posts.first { $0.post.id == wrapper }?.post)
      #expect(event.content == nil && event.repost == .present(original))
      #expect(event.author == UserIdentity(userID: "synthetic-other"))
    }
    let reopened = try await store.bind(slotID: UUID(), query: home.query, account: owner)
    try await store.replay(oldArchive, ticket: store.beginReplay(reopened))
    #expect(
      try await rows(store, binding: reopened).filter { $0.id == original }.allSatisfy {
        !$0.available
      })
    #expect(
      try await rows(store, binding: otherHome).filter { $0.id == original }.allSatisfy(\.available)
    )
    #expect(try await store.snapshot(otherHome).posts[wrapper]?.post.content != nil)
    // A wrapper is an independent event and stays present as an unavailable original.
    #expect(
      try await store.snapshot(home).state.entries.map(\.id.entryID) == [
        "original", "quote", "repost", "mixed",
      ])
    let saved = try JSONDecoder().decode(
      TimelineArchive.self,
      from: JSONEncoder().encode(await store.archive(home)))
    #expect(saved.deletedPosts == [original] && saved.removedReposts == nil)
    let cold = TimelineStore()
    let restored = try await cold.bind(slotID: UUID(), query: home.query, account: owner)
    try await cold.replay(saved, ticket: cold.beginReplay(restored))
    #expect(
      try await rows(cold, binding: restored).first { $0.id == quote }?.quote?.available == false)
    #expect(
      try await rows(cold, binding: restored).filter { $0.id == original }.allSatisfy {
        !$0.available && $0.deletedByYou
      })
    await #expect(throws: OwnershipError.self) {
      try await store.applyPostDeletion(
        original, account: AccountRef(id: owner.id, sessionGeneration: 0))
    }
    await store.removeAccount(owner.id)
    let readded = try await page(
      store, account: AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1))
    #expect(try await store.snapshot(readded).deletedPosts.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func confirmedDeletionCleansClosedDiskPagesAndSupersedesOldWritesBeforeColdRestore() async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let home = try await page(store)
    let closed = try await page(store, timeline: .search)
    let oldHome = try await store.archive(home)
    let oldClosed = try await store.close(closed)
    let legacy = try JSONEncoder().encode(oldHome)
    #expect(
      (try JSONSerialization.jsonObject(with: legacy) as? [String: Any])?["deletedPosts"] == nil)
    #expect(try JSONDecoder().decode(TimelineArchive.self, from: legacy) == oldHome)
    try await cache.write(oldHome, ticket: cache.prepareWrite(query: home.query, owner: owner))
    try await cache.write(oldClosed, ticket: cache.prepareWrite(query: closed.query, owner: owner))
    let other = AccountRef(id: AccountID(userID: "synthetic-second"), sessionGeneration: 1)
    let otherHome = try await page(store, account: other)
    let otherArchive = try await store.archive(otherHome)
    try await cache.write(
      otherArchive, ticket: cache.prepareWrite(query: otherHome.query, owner: other))
    let stale = try await cache.prepareWrite(query: home.query, owner: owner)
    let writes = ControlledDeletion()
    let coordinator = PostDeletionCoordinator(store: store, performer: writes, persistence: cache)
    let operation = Task { try await coordinator.delete(original, owner: owner) }
    while !(await writes.waiting) { await Task.yield() }
    #expect(try await store.snapshot(home).deletedPosts.isEmpty)
    await #expect(throws: PostDeletionError.inProgress) {
      try await coordinator.delete(original, owner: owner)
    }
    await writes.answer(true)
    #expect(try await operation.value)
    await #expect(throws: TimelineCacheError.self) { try await cache.write(oldHome, ticket: stale) }
    // A cold cache must adopt the saved confirmation even before its first read.
    await cache.close()
    let coldCache = try TimelineFileCache(root: root)
    try await coldCache.write(
      oldHome, ticket: coldCache.prepareWrite(query: home.query, owner: owner))
    for old in [oldHome, oldClosed] {
      guard case .hit(let saved, _) = try await coldCache.read(query: old.query, owner: owner)
      else {
        Issue.record("Missing saved page")
        continue
      }
      #expect(saved.deletedPosts == [original])
      #expect(saved.posts.first { $0.post.id == original }?.post.content == nil)
      #expect(
        saved.entries == old.entries && saved.cursors == old.cursors
          && saved.viewport == old.viewport)
      #expect(saved.fetchedAt == old.fetchedAt)
      #expect(
        !String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains(
          "Own content that must leave saved pages"))
      let cold = TimelineStore()
      let bound = try await cold.bind(slotID: UUID(), query: old.query, account: owner)
      try await cold.replay(saved, ticket: cold.beginReplay(bound))
      #expect(
        try await rows(cold, binding: bound).first { $0.id == quote }?.quote?.available == false)
      #expect(
        try await rows(cold, binding: bound).filter { $0.id == original }.allSatisfy {
          !$0.available
        })
    }
    guard
      case .hit(let unchanged, _) = try await coldCache.read(query: otherHome.query, owner: other)
    else {
      Issue.record("Missing other account")
      return
    }
    #expect(unchanged == otherArchive)
    let detail = try await coldCache.entityArchive(
      query: QueryIdentity(account: owner.id, timeline: .post, owner: original.postID),
      owner: owner)
    #expect(
      detail?.posts.first { $0.post.id == original }?.viewer.visibility == .unavailable("deleted"))
    let replaced = AccountRef(id: owner.id, sessionGeneration: 2)
    await coldCache.synchronizeAccount(replaced)
    await #expect(throws: TimelineCacheError.self) {
      try await coldCache.savePostDeletion(unrelated, owner: owner)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func refusedForeignOrSupersededDeletionDoesNotChangeAnySavedState() async throws {
    let store = TimelineStore()
    let home = try await page(store)
    let writes = ControlledDeletion()
    let saves = RefusedDeletionSave()
    let coordinator = PostDeletionCoordinator(store: store, performer: writes, persistence: saves)
    await #expect(throws: PostDeletionError.notOwned) {
      try await coordinator.delete(quote, owner: owner)
    }
    #expect(await writes.calls == 0)
    #expect(await saves.calls == 0)
    let refused = Task { try await coordinator.delete(original, owner: owner) }
    while !(await writes.waiting) { await Task.yield() }
    await writes.answer(false)
    await #expect(throws: URLError(.badServerResponse)) { try await refused.value }
    #expect(try await store.snapshot(home).deletedPosts.isEmpty)
    #expect(await saves.calls == 0)
    let stale = Task { try await coordinator.delete(original, owner: owner) }
    while !(await writes.waiting) { await Task.yield() }
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    let replaced = try await page(store, account: next)
    await writes.answer(true)
    await #expect(throws: OwnershipError.self) { try await stale.value }
    #expect(try await store.snapshot(replaced).deletedPosts.isEmpty)
    #expect(await saves.calls == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func offlineCopyFailureDoesNotRepeatSuccessfulRemoteDeletion() async throws {
    let store = TimelineStore()
    let home = try await page(store)
    let writes = ControlledDeletion()
    let saves = RefusedDeletionSave()
    let coordinator = PostDeletionCoordinator(store: store, performer: writes, persistence: saves)
    let operation = Task { try await coordinator.delete(original, owner: owner) }
    while !(await writes.waiting) { await Task.yield() }
    await writes.answer(true)
    #expect(!(try await operation.value))
    #expect(!(try await coordinator.delete(original, owner: owner)))
    #expect(await writes.calls == 1)
    #expect(await saves.calls == 2)
    #expect(try await store.snapshot(home).deletedPosts == [original])
    #expect(
      try await rows(store, binding: home).filter { $0.id == original }.allSatisfy { !$0.available }
    )
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func deletionPresentationSharesPendingStateAndRejectsDuplicateOrLateResults() async throws {
    let store = TimelineStore()
    let home = try await page(store)
    let writes = ControlledDeletion()
    let updates = PostManagementUpdates()
    updates.retain([owner])
    let model = PostDeletionModel(
      coordinator: PostDeletionCoordinator(
        store: store, performer: writes, persistence: RefusedDeletionSave()),
      history: ReadingHistoryStore(persistence: try await PersistenceActor.open(inMemory: true)),
      updates: updates, owner: owner)
    let row = try #require(try await rows(store, binding: home).first { $0.id == original })
    let operation = Task { try await model.delete(row) }
    while !(await writes.waiting) { await Task.yield() }
    #expect(model.isPending(row))
    await #expect(throws: PostDeletionError.inProgress) { try await model.delete(row) }
    #expect(await writes.calls == 1)
    // Invalidating the scope invalidates its UI completion.
    model.invalidate()
    #expect(!model.isPending(row))
    await writes.answer(true)
    await #expect(throws: OwnershipError.self) { try await operation.value }
    #expect(
      updates.version(
        QueryIdentity(account: owner.id, timeline: .post, owner: original.postID), owner: owner)
        == 0)
    #expect(model.cacheWriteFailures.isEmpty)
  }
}

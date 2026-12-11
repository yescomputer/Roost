import Foundation
import Observation
import RoostIdentity
import RoostPersistence
import RoostProtocol
import RoostText
import Testing

@testable import RoostDomain
@testable import RoostUI

/// A change for one post, poll or position redraws only the views that read that key, and the
/// shell's scopes stay equal across its body passes.
@MainActor struct KeyedObservationTests {
  private let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)

  private typealias Changes = (
    stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
  )
  /// Starts tracking what `read` reads; `count` then says how often that would have redrawn.
  private func tracking(_ read: () -> Void) -> Changes {
    let changes = AsyncStream<Void>.makeStream()
    withObservationTracking(read) { changes.continuation.yield(()) }
    return changes
  }
  private func count(_ changes: Changes) async -> Int {
    changes.continuation.finish()
    var count = 0
    for await _ in changes.stream { count += 1 }
    return count
  }

  @Test func oneKeyChangesWithoutRedrawingAnother() async {
    let slots = KeyedObservation<String, Int>()
    var values: [String: Int] = ["a": 1]
    #expect(slots.value(for: "a", current: values["a"]) == 1)
    #expect(slots.value(for: "b", current: values["b"]) == nil)
    let quiet = tracking { _ = slots.value(for: "a", current: nil) }
    var old = values
    values["b"] = 2
    slots.publish(from: old, to: values)
    #expect(await count(quiet) == 0)
    #expect(slots.value(for: "b", current: nil) == 2)
    let loud = tracking { _ = slots.value(for: "a", current: nil) }
    old = values
    values["a"] = 3
    slots.publish(from: old, to: values)
    #expect(await count(loud) == 1)
    // The same value again tells no one.
    let same = tracking { _ = slots.value(for: "a", current: nil) }
    slots.publish("a", 3)
    #expect(await count(same) == 0)
    let set = KeyedObservation<String, Bool>()
    #expect(!set.contains("x", current: false))
    let flipped = tracking { _ = set.contains("x", current: false) }
    set.publish(from: Set<String>(), to: ["y"])
    #expect(await count(flipped) == 0)
  }

  @Test func interactionStateOfOnePostDoesNotRedrawAnother() async {
    let model = PostInteractionsModel(coordinator: nil)
    let first = PostInteractionTarget(owner: owner, post: PostIdentity(postID: "1"), action: .like)
    let second = PostInteractionTarget(
      owner: owner, post: PostIdentity(postID: "2"), action: .like)
    #expect(model.state(first) == nil && !model.isChecking(first))
    let changes = tracking {
      _ = model.state(first)
      _ = model.isChecking(first)
    }
    await model.synchronize([owner])
    #expect(await count(changes) == 0)
    #expect(model.state(second) == nil)
  }

  @Test func feedbackRestoresOnlyWhereTheServiceMayHoldState() async {
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "ranked")
    let binding = TimelineBinding(slotID: UUID(), identity: UUID(), query: query, account: owner)
    let touched = FeedbackPosition(binding: binding, generation: 1, entryID: "touched")
    let untouched = FeedbackPosition(binding: binding, generation: 1, entryID: "untouched")
    let model = TimelineFeedbackModel(source: Source(touched: touched), owner: owner)
    #expect(model.needsRestore(touched))
    #expect(!model.needsRestore(untouched))
    // A restore that finds nothing writes nothing, so the row is not drawn a second time.
    let changes = tracking { _ = model.states }
    await model.restore(untouched)
    #expect(await count(changes) == 0 && model.states.isEmpty)
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    #expect(
      !TimelineFeedbackModel(source: Source(touched: touched), owner: other).needsRestore(
        touched))
  }

  private actor Source: TimelineFeedbackServing {
    let touched: FeedbackPosition
    init(touched: FeedbackPosition) { self.touched = touched }
    func state(_ position: FeedbackPosition) async -> FeedbackState? { nil }
    func perform(_ position: FeedbackPosition, key: String?, undo: Bool, retryUnknown: Bool)
      async -> FeedbackState?
    { nil }
    nonisolated func mayHaveState(_ position: FeedbackPosition) -> Bool { position == touched }
  }

  private actor BlockingPostDeleter: PostDeleting {
    private var continuations: [PostIdentity: CheckedContinuation<Void, any Error>] = [:]
    func isWaiting(_ post: PostIdentity) -> Bool { continuations[post] != nil }
    func delete(_ post: PostIdentity, owner: AccountRef) async throws {
      try await withCheckedThrowingContinuation { continuations[post] = $0 }
    }
    func resume(_ post: PostIdentity) {
      continuations.removeValue(forKey: post)?.resume()
    }
  }

  private actor NoopDeletionSaver: PostDeletionSaving {
    func savePostDeletion(_ post: PostIdentity, owner: AccountRef) async throws {}
  }

  private func postRow(_ id: String) -> PostRowModel {
    PostRowModel(
      id: PostIdentity(postID: id), owner: owner, revision: 1, author: nil, text: nil,
      createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil, article: nil,
      available: true)
  }

  private func seedOwnPosts(_ ids: [PostIdentity], in store: TimelineStore) async throws {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let actor = UserIdentity(userID: owner.id.userID)
    var entities = EntityDelta()
    entities.posts = ids.map { id in
      var patch = PostPatch(id: id)
      patch.author = .value(actor)
      patch.content = .value(
        .plain(TextDocument(rawText: id.postID, textRevision: "1", indexUnit: .unicodeScalar)))
      return patch
    }
    entities.postViewers = ids.map {
      PostViewerPatch(account: owner.id, post: $0, fields: [:], visibility: .value(.visible))
    }
    let entries = ids.enumerated().map { index, id in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: id.postID), sortIndex: "\(10 - index)",
        content: .item(.post(.present(id), repost: nil)))
    }
    let lease = RequestLease(
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      queryGeneration: ticket.generation)
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.clear, .add(entries)]),
        issues: []),
      ticket: ticket, lease: lease)
  }

  @Test(.timeLimit(.minutes(1)))
  func deletingOnePostDoesNotInvalidateUnrelatedPostAndInvalidateNotifiesAllPendingKeys()
    async throws
  {
    let store = TimelineStore()
    let idA = PostIdentity(postID: "A")
    let idB = PostIdentity(postID: "B")
    let idC = PostIdentity(postID: "C")
    let idD = PostIdentity(postID: "D")
    try await seedOwnPosts([idA, idB, idC, idD], in: store)
    let deleter = BlockingPostDeleter()
    let model = PostDeletionModel(
      coordinator: PostDeletionCoordinator(
        store: store, performer: deleter, persistence: NoopDeletionSaver()),
      history: ReadingHistoryStore(persistence: try await PersistenceActor.open(inMemory: true)),
      updates: PostManagementUpdates(), owner: owner)
    let postA = postRow("A")
    let postB = postRow("B")
    let postC = postRow("C")
    let postD = postRow("D")

    let bDuringStart = tracking { _ = model.isPending(postB) }
    let aDuringStart = tracking { _ = model.isPending(postA) }
    let deleteA = Task { try await model.delete(postA) }
    while !(await deleter.isWaiting(idA)) {
      try Task.checkCancellation()
      await Task.yield()
    }
    #expect(model.isPending(postA) && !model.isPending(postB))
    #expect(await count(bDuringStart) == 0)
    #expect(await count(aDuringStart) == 1)

    let bDuringFinish = tracking { _ = model.isPending(postB) }
    let aDuringFinish = tracking { _ = model.isPending(postA) }
    await deleter.resume(idA)
    try await deleteA.value
    #expect(!model.isPending(postA) && !model.isPending(postB))
    #expect(await count(bDuringFinish) == 0)
    #expect(await count(aDuringFinish) == 1)

    // With C and D pending, invalidate() notifies both C and D readers without notifying B.
    let deleteC = Task { try? await model.delete(postC) }
    let deleteD = Task { try? await model.delete(postD) }
    while !(await deleter.isWaiting(idC)) {
      try Task.checkCancellation()
      await Task.yield()
    }
    while !(await deleter.isWaiting(idD)) {
      try Task.checkCancellation()
      await Task.yield()
    }
    #expect(model.isPending(postC) && model.isPending(postD) && !model.isPending(postB))

    let cOnInvalidate = tracking { _ = model.isPending(postC) }
    let dOnInvalidate = tracking { _ = model.isPending(postD) }
    let bOnInvalidate = tracking { _ = model.isPending(postB) }
    model.invalidate()
    #expect(!model.isPending(postC) && !model.isPending(postD) && !model.isPending(postB))
    #expect(await count(cOnInvalidate) == 1)
    #expect(await count(dOnInvalidate) == 1)
    #expect(await count(bOnInvalidate) == 0)

    await deleter.resume(idC)
    await deleter.resume(idD)
    await deleteC.value
    await deleteD.value
  }

  @Test func scopesCompareByTheirObjectsAndTheirActionsOwner() {
    let actions = NSObject()
    let interactions = PostInteractionsModel(coordinator: nil)
    let scope = ReadingPostActionsScope(
      interactions: interactions, deletePost: DeletePostAction { _ in true },
      actionsOwner: actions)
    var same = scope
    same.deletePost = DeletePostAction { _ in false }
    #expect(scope == same)
    var withoutDelete = scope
    withoutDelete.deletePost = nil
    #expect(scope != withoutDelete)
    var otherModel = scope
    otherModel.interactions = PostInteractionsModel(coordinator: nil)
    #expect(scope != otherModel)
    var unowned = scope
    unowned.actionsOwner = nil
    let copy = unowned
    #expect(unowned != copy)
    #expect(ReadingServicesScope() == ReadingServicesScope())
    #expect(ScopeIdentity.same(actions, actions) && !ScopeIdentity.same(actions, NSObject()))
    #expect(ScopeIdentity.same(1, 2) && !ScopeIdentity.same(1, nil))
  }
}

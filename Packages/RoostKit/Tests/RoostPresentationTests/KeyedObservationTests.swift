import Foundation
import Observation
import RoostIdentity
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

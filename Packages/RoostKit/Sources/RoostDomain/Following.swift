import Foundation
public import RoostIdentity

/// Follows and unfollows one account on X; returning means X confirmed the change or said it
/// already held.
public protocol FollowPerforming: Sendable {
  func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef) async throws
    -> MutationOutcome
}

public struct FollowTarget: Hashable, Sendable {
  public let owner: AccountRef
  public let user: UserIdentity
  public init(owner: AccountRef, user: UserIdentity) {
    self.owner = owner
    self.user = user
  }
}

/// Server-first follows, like likes: nothing is committed before X confirms, each confirmation
/// updates the account's relationship once, and the user's follower count moves by one only for
/// an applied change from a known state.
public actor FollowCoordinator {
  private let queue: IntentQueue<FollowTarget, Bool, MutationOutcome>
  private let ledger: FollowLedger

  public init(store: TimelineStore, performer: any FollowPerforming) {
    let ledger = FollowLedger(store: store)
    self.ledger = ledger
    queue = IntentQueue(
      send: { target, desired, _ in
        try await performer.setFollowing(desired, user: target.user, owner: target.owner)
      },
      confirm: { target, value, outcome, operation in
        await ledger.commit(target, value: value, outcome: outcome, operation: operation)
      })
  }

  /// Records the newest intent; `confirmed` is the state the caller's page last showed.
  public func submit(_ desired: Bool, target: FollowTarget, confirmed: Bool?) async {
    await ledger.observe(target, confirmed: confirmed)
    await queue.submit(desired, for: target, confirmed: confirmed ?? !desired)
  }

  public func changes() async -> AsyncStream<(FollowTarget, IntentState<Bool>)> {
    await queue.changes()
  }
}

private actor FollowLedger {
  private let store: TimelineStore
  private var committed: Set<UUID> = []
  private var confirmed: [FollowTarget: Bool] = [:]
  init(store: TimelineStore) { self.store = store }

  func observe(_ target: FollowTarget, confirmed value: Bool?) {
    if confirmed[target] == nil, let value { confirmed[target] = value }
  }

  func commit(_ target: FollowTarget, value: Bool, outcome: MutationOutcome, operation: UUID)
    async
  {
    guard committed.insert(operation).inserted else { return }
    let previous = confirmed[target]
    confirmed[target] = value
    let change = outcome == .applied && previous == !value ? (value ? 1 : -1) : 0
    try? await store.applyFollow(
      value, user: target.user, followerChange: change, account: target.owner)
  }
}

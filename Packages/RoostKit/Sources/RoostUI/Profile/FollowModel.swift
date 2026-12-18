import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// Follow buttons as profiles show them: while X has not answered, the button shows what was
/// asked for; a confirmed change reaches every page through the account's relationship; a
/// change X did not confirm is reported once and the button shows the confirmed state again.
@MainActor @Observable
public final class FollowModel {
  private let coordinator: FollowCoordinator?
  /// Observed as a whole; views read one target through `state(_:)`, so a press redraws only
  /// its user.
  @ObservationIgnored private var storedStates: [FollowTarget: IntentState<Bool>] = [:]
  private(set) var states: [FollowTarget: IntentState<Bool>] {
    get {
      access(keyPath: \.states)
      return storedStates
    }
    set {
      let old = storedStates
      withMutation(keyPath: \.states) { storedStates = newValue }
      stateSlots.publish(from: old, to: newValue)
    }
  }
  @ObservationIgnored private let stateSlots = KeyedObservation<FollowTarget, IntentState<Bool>>()
  /// `states[target]`, observed for that target only.
  func state(_ target: FollowTarget) -> IntentState<Bool>? {
    stateSlots.value(for: target, current: storedStates[target])
  }
  /// The newest follow change that failed, until the page has said so.
  public var failure: FollowTarget?
  @ObservationIgnored private var observing: Task<Void, Never>?
  @ObservationIgnored private var registration: Task<Void, Never>?

  public init(
    coordinator: FollowCoordinator?, changed: @escaping @MainActor (FollowTarget) -> Void = { _ in }
  ) {
    self.coordinator = coordinator
    guard let coordinator else { return }
    let (registrations, registered) = AsyncStream<Void>.makeStream()
    observing = Task { [weak self] in
      let changes = await coordinator.changes()
      registered.yield(())
      registered.finish()
      for await (target, state) in changes {
        guard let self else { return }
        if case .idle = state {
          self.states.removeValue(forKey: target)
          changed(target)
        } else {
          self.states[target] = state
        }
        if case .failed = state { self.failure = target }
      }
    }
    registration = Task {
      for await _ in registrations { break }
    }
  }

  deinit {
    observing?.cancel()
    registration?.cancel()
  }

  /// Ensures `changes()` is subscribed before an externally initiated write can finish.
  func prepareObservation() async { await registration?.value }

  /// A definite failure left X unchanged, so the same idempotent write is sent again at once.
  public func retryFailure(isCurrent: @MainActor () -> Bool) async -> Bool {
    guard let coordinator, let target = failure, case .failed(let desired) = states[target],
      isCurrent()
    else { return false }
    states[target] = .pending(desired)
    if failure == target { failure = nil }
    await registration?.value
    await coordinator.submit(desired, target: target, confirmed: !desired)
    return true
  }

  public var available: Bool { coordinator != nil }

  /// The shared profile/recommendation control requires a known relationship. In particular,
  /// a missing relationship never becomes an implicit "not following" value.
  public func canDisplayControl(for user: UserRowModel, owner: AccountRef) -> Bool {
    available && user.available && user.blocked != true && user.id.userID != owner.id.userID
      && isFollowing(user, owner: owner) != nil
  }

  /// What the button shows: the value asked for while it waits, else the confirmed value.
  func isFollowing(_ user: UserRowModel, owner: AccountRef) -> Bool? {
    let target = FollowTarget(owner: owner, user: user.id)
    if case .pending(let value) = state(target) { return value }
    return user.followed
  }

  func isPending(_ user: UserRowModel, owner: AccountRef) -> Bool {
    if case .pending = state(FollowTarget(owner: owner, user: user.id)) { return true }
    return false
  }

  func toggle(_ user: UserRowModel, owner: AccountRef) {
    guard let coordinator else { return }
    let target = FollowTarget(owner: owner, user: user.id)
    let desired = !(isFollowing(user, owner: owner) ?? false)
    let confirmed = user.followed
    states[target] = .pending(desired)
    Task { [registration] in
      await registration?.value
      await coordinator.submit(desired, target: target, confirmed: confirmed)
    }
  }
  func requestFollow(
    _ user: UserRowModel, owner: AccountRef, confirmation: ActionConfirmation?, required: Bool
  ) {
    guard canDisplayControl(for: user, owner: owner), isFollowing(user, owner: owner) == false,
      !isPending(user, owner: owner)
    else { return }
    let perform: @MainActor () -> Void = { [weak self] in
      guard let self, self.isFollowing(user, owner: owner) == false,
        !self.isPending(user, owner: owner)
      else { return }
      self.toggle(user, owner: owner)
    }
    guard required else {
      perform()
      return
    }
    confirmation?.request(
      owner: owner, title: String(localized: "Follow"),
      message: user.name + (user.username.map { "\n@" + $0 } ?? ""), required: true,
      haptic: .press, perform: perform)
  }
}

import Foundation
public import Observation
public import RoostDomain
package import RoostIdentity

/// Shared by every occurrence of a poll, including a detail opened during a pending vote.
@MainActor @Observable
public final class PollVotingModel {
  enum State: Equatable {
    case ready, submitting
    case confirmed(String)
    case uncertain, unavailable
  }
  private let coordinator: PollVoteCoordinator?
  /// Observed as a whole; views read one poll through `state(_:)`, so a vote redraws only
  /// its poll.
  @ObservationIgnored private var storedStates: [PollVoteTarget: State] = [:]
  private(set) var states: [PollVoteTarget: State] {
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
  /// Polls whose read-only check is running; views read `isChecking(_:)`.
  @ObservationIgnored private var storedChecking: Set<PollVoteTarget> = []
  private(set) var checking: Set<PollVoteTarget> {
    get {
      access(keyPath: \.checking)
      return storedChecking
    }
    set {
      let old = storedChecking
      withMutation(keyPath: \.checking) { storedChecking = newValue }
      checkingSlots.publish(from: old, to: newValue)
    }
  }
  /// Votes that were not sent (a refused preflight or a closed poll); the poll can be voted on
  /// again and says so. Views read `isUnsent(_:)`.
  @ObservationIgnored private var storedUnsent: Set<PollVoteTarget> = []
  private(set) var unsent: Set<PollVoteTarget> {
    get {
      access(keyPath: \.unsent)
      return storedUnsent
    }
    set {
      let old = storedUnsent
      withMutation(keyPath: \.unsent) { storedUnsent = newValue }
      unsentSlots.publish(from: old, to: newValue)
    }
  }
  @ObservationIgnored private let unsentSlots = KeyedObservation<PollVoteTarget, Bool>()
  @ObservationIgnored private let stateSlots = KeyedObservation<PollVoteTarget, State>()
  @ObservationIgnored private let checkingSlots = KeyedObservation<PollVoteTarget, Bool>()
  /// `states[target]`, observed for that poll only.
  func state(_ target: PollVoteTarget) -> State? {
    stateSlots.value(for: target, current: storedStates[target])
  }
  /// `checking.contains(target)`, observed for that poll only.
  func isChecking(_ target: PollVoteTarget) -> Bool {
    checkingSlots.contains(target, current: storedChecking.contains(target))
  }
  /// `unsent.contains(target)`, observed for that poll only.
  func isUnsent(_ target: PollVoteTarget) -> Bool {
    unsentSlots.contains(target, current: storedUnsent.contains(target))
  }
  @ObservationIgnored private var loading: Set<PollVoteTarget> = []
  @ObservationIgnored private var requested: Set<PollVoteTarget> = []
  @ObservationIgnored private var journalOwners: Set<AccountRef> = []
  @ObservationIgnored private var failedOwners: Set<AccountRef> = []
  @ObservationIgnored private var journalRevision: UInt64 = 0
  public init(coordinator: PollVoteCoordinator?) { self.coordinator = coordinator }
  var available: Bool { coordinator != nil }

  /// Rows can appear before account synchronization finishes, including from a cold deep link.
  /// Resume their local receipt reads only after the journal has admitted the current owners.
  package func synchronize(_ owners: Set<AccountRef>, journalAvailable: Bool) async {
    journalRevision &+= 1
    let revision = journalRevision
    journalOwners = journalAvailable ? owners : []
    failedOwners = journalAvailable ? [] : owners
    requested = requested.filter { owners.contains($0.owner) }
    states = states.filter { owners.contains($0.key.owner) }
    checking = checking.filter { owners.contains($0.owner) }
    unsent = unsent.filter { owners.contains($0.owner) }
    for target in requested {
      guard revision == journalRevision else { return }
      if journalAvailable, states[target] == .unavailable { states[target] = nil }
      if !journalAvailable, states[target] == .ready { states[target] = .unavailable }
      await load(target)
    }
  }

  func load(_ target: PollVoteTarget) async {
    guard let coordinator else { return }
    requested.insert(target)
    guard states[target] == nil else { return }
    if failedOwners.contains(target.owner) {
      states[target] = .unavailable
      return
    }
    guard journalOwners.contains(target.owner), loading.insert(target).inserted else { return }
    let revision = journalRevision
    let result: Result<PollVoteReceipt?, any Error>
    do {
      result = .success(try await coordinator.receipt(for: target))
    } catch { result = .failure(error) }
    loading.remove(target)
    guard journalOwners.contains(target.owner), states[target] == nil else { return }
    if revision != journalRevision {
      await load(target)
      return
    }
    switch result {
    case .success(let receipt):
      states[target] =
        receipt.map {
          $0.confirmed ? .confirmed($0.choice.rawValue) : .uncertain
        } ?? .ready
    case .failure: states[target] = .unavailable
    }
  }

  func selection(in poll: PostPoll, target: PollVoteTarget?) -> String? {
    if let selected = poll.selectedChoiceID { return selected }
    if let target, case .confirmed(let choice) = state(target),
      poll.choices.contains(where: { $0.id == choice })
    {
      return choice
    }
    return nil
  }

  func submit(
    _ choice: String, poll: PostPoll, target: PollVoteTarget,
    author: UserIdentity?
  ) {
    guard let coordinator, states[target] == .ready else { return }
    states[target] = .submitting
    unsent.remove(target)
    // Owned by the shared model, not by a disappearing row's .task lifecycle.
    Task {
      do {
        let result = try await coordinator.vote(
          PollChoiceID(choice), in: poll,
          post: target.post, author: author, owner: target.owner)
        guard states[target] == .submitting else { return }
        guard let selected = result.selectedChoiceID else { throw PollVoteError.unconfirmed }
        states[target] = .confirmed(selected)
      } catch {
        let receipt = try? await coordinator.receipt(for: target)
        guard states[target] == .submitting else { return }
        if let receipt {
          states[target] = receipt.confirmed ? .confirmed(receipt.choice.rawValue) : .uncertain
        } else {
          // No receipt means no vote was sent: the poll stays open to a new attempt.
          states[target] = .ready
          unsent.insert(target)
        }
      }
    }
  }

  /// Performs a strictly read-only check of the poll's server state for an unconfirmed vote
  /// attempt without ever resending the vote mutation.
  public func checkResult(
    _ target: PollVoteTarget, refresh: @escaping @Sendable () async -> PostPoll?
  ) {
    guard let coordinator, states[target] == .uncertain, !checking.contains(target) else { return }
    let revision = journalRevision
    checking.insert(target)
    Task {
      defer { checking.remove(target) }
      guard let refreshed = await refresh() else { return }
      guard revision == journalRevision, journalOwners.contains(target.owner),
        states[target] == .uncertain
      else { return }
      if let reconciled = try? await coordinator.reconcile(poll: refreshed, for: target),
        reconciled.confirmed
      {
        states[target] = .confirmed(reconciled.choice.rawValue)
      }
    }
  }
}

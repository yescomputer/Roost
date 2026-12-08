import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity
import RoostPlatform

/// List actions belong to one active account session. Only reads begun after a confirmation
/// can replace it; a read already in flight must not restore the previous relationship.
@MainActor @Observable
public final class ListFollowModel {
  private let changer: (any ListFollowChanging)?
  let owner: AccountRef?
  private var isInvalidated = false
  private struct Confirmation: Equatable {
    let value: Bool
    let at: ContinuousClock.Instant
  }
  // Unobserved: views read one list through `slots`, so a change redraws only that list's rows.
  @ObservationIgnored private var pending: [String: Bool] = [:] {
    didSet { pendingSlots.publish(from: oldValue, to: pending) }
  }
  @ObservationIgnored private var confirmed: [String: Confirmation] = [:] {
    didSet { confirmedSlots.publish(from: oldValue, to: confirmed) }
  }
  @ObservationIgnored private var needsRead: [String: ContinuousClock.Instant] = [:] {
    didSet { needsReadSlots.publish(from: oldValue, to: needsRead) }
  }
  @ObservationIgnored private let pendingSlots = KeyedObservation<String, Bool>()
  @ObservationIgnored private let confirmedSlots = KeyedObservation<String, Confirmation>()
  @ObservationIgnored private let needsReadSlots =
    KeyedObservation<String, ContinuousClock.Instant>()
  private func pending(_ list: String) -> Bool? {
    pendingSlots.value(for: list, current: pending[list])
  }
  private func confirmed(_ list: String) -> Confirmation? {
    confirmedSlots.value(for: list, current: confirmed[list])
  }
  private func needsRead(_ list: String) -> ContinuousClock.Instant? {
    needsReadSlots.value(for: list, current: needsRead[list])
  }
  private var generation = UUID()
  public func refreshForRetry() {
    failed = false
    revision += 1
    readRequests += 1
  }
  /// Advances when the shown lists need a new read: a lost answer or an explicit retry.
  public private(set) var readRequests = 0
  public var failed = false
  /// Advances after each current-session attempt, including an indeterminate failure.
  public private(set) var revision = 0
  /// The latest attempt's list and requested state; `confirmed` is false when X's answer was
  /// lost after the request may have reached it.
  public struct Change: Equatable, Sendable {
    let id = UUID()
    public let list: String
    public let following: Bool
    public let confirmed: Bool
  }
  public private(set) var lastChange: Change?

  public init(changer: (any ListFollowChanging)?, owner: AccountRef? = nil) {
    self.changer = changer
    self.owner = owner
  }
  public var available: Bool { changer != nil }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    pending = [:]
    confirmed = [:]
    needsRead = [:]
    failed = false
  }

  func isPending(_ list: String, owner: AccountRef) -> Bool {
    !isInvalidated && self.owner == owner && pending(list) != nil
  }

  func isFollowing(
    _ list: ListSummary, owner: AccountRef, readStartedAt: ContinuousClock.Instant?
  ) -> Bool? {
    guard !isInvalidated, self.owner == owner else { return nil }
    return pending(list.id) ?? knownFollowing(list, readStartedAt: readStartedAt)
  }

  private func knownFollowing(_ list: ListSummary, readStartedAt: ContinuousClock.Instant?) -> Bool?
  {
    if let change = confirmed(list.id), readStartedAt.map({ $0 < change.at }) ?? true {
      return change.value
    }
    return list.following
  }

  /// A cached state is usable; only an ambiguous earlier attempt waits for a newer read.
  private func canUseRead(_ list: String, readStartedAt: ContinuousClock.Instant?) -> Bool {
    guard let barrier = needsRead(list) else { return true }
    return readStartedAt.map { $0 >= barrier } ?? false
  }

  /// A write whose answer was lost after it may have been sent; a definite failure is not.
  static func ambiguous(_ error: any Error) -> Bool {
    switch ApplicationErrors.category(for: error) {
    case .timeout, .uncertain, .unconfirmed, .unknown, .invalidResponse, .decoding: true
    default: false
    }
  }

  func canChange(
    _ list: ListSummary, owner: AccountRef, readStartedAt: ContinuousClock.Instant?
  ) -> Bool {
    !isInvalidated && self.owner == owner && available && !isPending(list.id, owner: owner)
      && list.ownerID != nil && list.ownerID != owner.id.userID
      && canUseRead(list.id, readStartedAt: readStartedAt)
      && knownFollowing(list, readStartedAt: readStartedAt) != nil
  }

  func canPin(
    _ list: ListSummary, owner: AccountRef, readStartedAt: ContinuousClock.Instant?
  ) -> Bool {
    !isInvalidated && self.owner == owner && !isPending(list.id, owner: owner)
      && canUseRead(list.id, readStartedAt: readStartedAt)
      && (list.ownerID == owner.id.userID
        || knownFollowing(list, readStartedAt: readStartedAt) == true)
  }

  @discardableResult
  func setFollowing(
    _ desired: Bool, list: ListSummary, owner: AccountRef,
    readStartedAt: ContinuousClock.Instant?
  ) async -> Bool {
    guard let changer, canChange(list, owner: owner, readStartedAt: readStartedAt),
      knownFollowing(list, readStartedAt: readStartedAt) != desired
    else { return false }
    let token = generation
    pending[list.id] = desired
    do {
      try await changer.setFollowing(desired, list: list.id, owner: owner)
      guard !isInvalidated, self.owner == owner, generation == token else { return false }
      pending[list.id] = nil
      confirmed[list.id] = Confirmation(value: desired, at: .now)
      needsRead[list.id] = nil
      lastChange = Change(list: list.id, following: desired, confirmed: true)
      revision += 1
      return true
    } catch {
      guard !isInvalidated, self.owner == owner, generation == token else { return false }
      pending[list.id] = nil
      if Self.ambiguous(error) {
        needsRead[list.id] = .now
        lastChange = Change(list: list.id, following: desired, confirmed: false)
        readRequests += 1
      }
      if !(error is CancellationError), !(error is OwnershipError) { failed = true }
      revision += 1
      return false
    }
  }
}

import Foundation
public import Observation
public import RoostDomain
public import RoostIdentity

/// Server approval state is separate from a write in flight, which shows its requested state at
/// once. Only reads begun after a confirmation replace it; only an attempt whose answer was lost
/// needs a fresh read before retrying.
@MainActor @Observable
public final class CommunityMembershipModel {
  private let changer: (any CommunityMembershipChanging)?
  let owner: AccountRef?
  private var isInvalidated = false
  private var pending: Set<String> = []
  private var confirmed: [String: (value: CommunityMembershipStatus, at: ContinuousClock.Instant)] =
    [:]
  private var optimistic: [String: CommunityMembershipStatus] = [:]
  private var needsRead: [String: ContinuousClock.Instant] = [:]
  private var generation = UUID()
  public func refreshForRetry() {
    failed = false
    revision += 1
    readRequests += 1
  }
  public var failed = false
  public private(set) var revision = 0
  /// Advances when the shown communities need a new read: a lost answer or an explicit retry.
  public private(set) var readRequests = 0

  public init(changer: (any CommunityMembershipChanging)?, owner: AccountRef? = nil) {
    self.changer = changer
    self.owner = owner
  }
  public var available: Bool { changer != nil }
  public var requestsAvailable: Bool { changer?.requestsAvailable == true }

  package func invalidate() {
    guard !isInvalidated else { return }
    isInvalidated = true
    generation = UUID()
    pending = []
    confirmed = [:]
    optimistic = [:]
    needsRead = [:]
    failed = false
  }

  func status(
    _ community: CommunitySummary, owner: AccountRef, readStartedAt: ContinuousClock.Instant?
  ) -> CommunityMembershipStatus? {
    guard !isInvalidated, self.owner == owner else { return nil }
    if let requested = optimistic[community.id] { return requested }
    if let change = confirmed[community.id], readStartedAt.map({ $0 < change.at }) ?? true {
      return change.value
    }
    return community.membershipStatus
  }

  func isPending(_ community: String, owner: AccountRef) -> Bool {
    !isInvalidated && self.owner == owner && pending.contains(community)
  }

  /// A cached state is usable; only an ambiguous earlier attempt waits for a newer read.
  private func canUseRead(_ community: String, readStartedAt: ContinuousClock.Instant?) -> Bool {
    guard let barrier = needsRead[community] else { return true }
    return readStartedAt.map { $0 >= barrier } ?? false
  }

  func canChange(
    _ community: CommunitySummary, owner: AccountRef, readStartedAt: ContinuousClock.Instant?
  ) -> Bool {
    guard !isInvalidated, self.owner == owner, available, !isPending(community.id, owner: owner),
      canUseRead(community.id, readStartedAt: readStartedAt)
    else { return false }
    switch status(community, owner: owner, readStartedAt: readStartedAt) {
    case .member: return true
    case .nonMember: return community.joinPolicy == "Open"
    case .requestRequired: return requestsAvailable
    default: return false
    }
  }

  @discardableResult
  func setMember(
    _ desired: Bool, community: CommunitySummary, owner: AccountRef,
    readStartedAt: ContinuousClock.Instant?
  ) async -> Bool {
    guard let changer, canChange(community, owner: owner, readStartedAt: readStartedAt),
      status(community, owner: owner, readStartedAt: readStartedAt)
        == (desired ? .nonMember : .member),
      !desired || community.joinPolicy == "Open"
    else { return false }
    return await change(community.id, owner: owner, confirmed: desired ? .member : .nonMember) {
      try await changer.setMember(desired, community: community.id, owner: owner)
    }
  }

  @discardableResult
  func requestToJoin(
    answer: String, community: CommunitySummary, owner: AccountRef,
    readStartedAt: ContinuousClock.Instant?
  ) async -> Bool {
    guard let changer, canChange(community, owner: owner, readStartedAt: readStartedAt),
      status(community, owner: owner, readStartedAt: readStartedAt) == .requestRequired
    else { return false }
    return await change(community.id, owner: owner, confirmed: .requestPending) {
      try await changer.requestToJoin(answer: answer, community: community.id, owner: owner)
    }
  }

  private func change(
    _ community: String, owner: AccountRef, confirmed status: CommunityMembershipStatus,
    perform: () async throws -> Void
  ) async -> Bool {
    let token = generation
    pending.insert(community)
    optimistic[community] = status
    do {
      try await perform()
      guard !isInvalidated, self.owner == owner, generation == token else { return false }
      pending.remove(community)
      optimistic[community] = nil
      confirmed[community] = (status, .now)
      needsRead[community] = nil
      revision += 1
      return true
    } catch {
      guard !isInvalidated, self.owner == owner, generation == token else { return false }
      pending.remove(community)
      optimistic[community] = nil
      if ListFollowModel.ambiguous(error) {
        needsRead[community] = .now
        readRequests += 1
      }
      if !(error is CancellationError), !(error is OwnershipError) { failed = true }
      revision += 1
      return false
    }
  }
}

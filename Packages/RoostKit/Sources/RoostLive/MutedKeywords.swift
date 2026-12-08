import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

public actor LiveMutedKeywords: MutedKeywordManaging {
  let reader: LiveNotificationFilterReads
  let journal: any MutedKeywordJournaling
  private var running: Set<AccountRef> = []
  private var recoveryReads: [AccountRef: (UUID, NotificationFilterRead<[MutedKeyword]>)] = [:]
  public init(context: LiveRequestContext, journal: any MutedKeywordJournaling) {
    reader = LiveNotificationFilterReads(context: context)
    self.journal = journal
  }
  public func pending(owner: AccountRef) throws -> MutedKeywordReceipt? {
    try journal.pending(owner: owner)
  }
  public func retiredIDs(owner: AccountRef) throws -> Set<String> {
    try journal.retiredIDs(owner: owner)
  }
  public func needsReview(owner: AccountRef) throws -> Bool {
    try journal.needsReview(owner: owner)
  }
  public func discouraged(owner: AccountRef) async throws -> [String] {
    try await reader.discouraged(owner: owner).value
  }
  public func read(owner: AccountRef, fresh: Bool = true) async throws -> NotificationFilterRead<
    [MutedKeyword]
  > {
    var receipt = try journal.pending(owner: owner)
    var coldToInstall: MutedKeywordReceipt?
    if var cold = receipt, !running.contains(owner), !journal.active(owner: owner) {
      let marker = try reader.sender.observations.begin(owner)
      if cold.recoveryFence?.clock != marker.clock
        || cold.recoveryFence?.sessionGeneration != owner.sessionGeneration
      {
        cold.recoveryFence = DispatchFence(marker)
        do {
          try journal.update(cold, owner: owner)
          receipt = cold
        } catch NotificationFilterError.capacity {
          coldToInstall = cold
        }
      }
    }
    let result = try await keywords(owner: owner, fresh: fresh || receipt != nil)
    if let cold = coldToInstall, !running.contains(owner), !journal.active(owner: owner),
      try journal.pending(owner: owner) == receipt
    {
      do { try journal.update(cold, owner: owner) } catch NotificationFilterError.capacity {
        return result
      }
      receipt = cold
    }
    guard !running.contains(owner), !journal.active(owner: owner), let receipt,
      try journal.pending(owner: owner) == receipt, let observation = result.observation,
      receipt.recoveryFence?.precedes(observation) == true
    else { return result }
    recoveryReads[owner] = (receipt.id, result)
    if Self.confirmed(receipt, in: result.value, retiredIDs: try journal.retiredIDs(owner: owner)) {
      try finish(receipt, in: result.value, owner: owner)
      recoveryReads[owner] = nil
    }
    return result
  }
  public func resolve(candidateID: String?, owner: AccountRef) async throws {
    guard !running.contains(owner), !journal.active(owner: owner),
      let pending = try journal.pending(owner: owner),
      let (operation, read) = recoveryReads[owner], operation == pending.id,
      let observation = read.observation, pending.recoveryFence?.precedes(observation) == true
    else { throw NotificationFilterError.pending }
    let claim = try journal.acquire(owner: owner)
    defer { journal.release(claim, owner: owner) }
    let lease = try await reader.sender.service.beginRequest(owner: owner, scope: .page)
    do {
      let retired = try journal.retiredIDs(owner: owner)
      guard !pending.hasIdentityConflict(in: read.value, retiredIDs: retired) else {
        throw NotificationFilterError.conflict
      }
      let sameWord = read.value.filter { $0.keyword == pending.intent.keyword }
      if let candidateID {
        guard
          pending.adoptionCandidate(in: read.value, retiredIDs: retired)?.id == candidateID
            || pending.currentXCandidate(in: read.value, retiredIDs: retired)?.id == candidateID
        else { throw NotificationFilterError.conflict }
      } else {
        guard sameWord.isEmpty, pending.operation == .create else {
          throw NotificationFilterError.conflict
        }
      }
      try await reader.sender.service.validateRequest(lease)
      try Task.checkCancellation()
      let retiring: Set<String> =
        pending.operation == .update && candidateID != pending.oldID
        ? Set(pending.oldID.map { [$0] } ?? []) : []
      try finish(pending, in: read.value, owner: owner, retiring: retiring)
      recoveryReads[owner] = nil
      await reader.sender.service.finishRequest(lease)
    } catch {
      await reader.sender.service.finishRequest(lease)
      throw error
    }
  }
  public func change(
    _ operation: MutedKeywordOperation, intent: MutedKeywordIntent,
    target: MutedKeyword?, owner: AccountRef
  ) async -> PostActionResult<[MutedKeyword]> {
    let dispatch = PostActionDispatch()
    let attempted = Mutex<MutedKeywordReceipt?>(nil)
    let persistenceFailed = Mutex(false)
    var acknowledged = false
    var captured: SessionRequest?
    var operationClaim: UUID?
    guard running.insert(owner).inserted else {
      return .init(outcome: .notSent(.unavailable), dispatched: false)
    }
    defer {
      running.remove(owner)
      if let operationClaim { journal.release(operationClaim, owner: owner) }
    }
    do {
      try intent.validate()
      if let target, try journal.retiredIDs(owner: owner).contains(target.id) {
        throw NotificationFilterError.staleIdentity
      }
      if let existing = try journal.pending(owner: owner) {
        return .init(attempt: existing.id, outcome: .unknown, dispatched: existing.dispatched)
      }
      operationClaim = try journal.acquire(owner: owner)
      let sender = reader.sender
      guard await sender.service.browserProfile(for: owner) != nil else {
        throw NotificationFilterError.unavailable
      }
      let lease = try await sender.service.beginRequest(owner: owner, scope: .background)
      captured = lease
      // Only a journal at its history limit reads the list first, to reclaim retired IDs.
      if try journal.needsReview(owner: owner) {
        _ = try await keywords(owner: owner, fresh: true)
      }
      // The caller's loaded list supplies the target; X's response confirms the change.
      if operation == .create {
        guard intent.duration != nil, target == nil else {
          throw NotificationFilterError.conflict
        }
      } else {
        guard let target, target.writable, target.keyword == intent.keyword else {
          throw NotificationFilterError.staleIdentity
        }
      }
      try await sender.service.validateRequest(lease)
      if operation == .update, intent.duration == nil, let target,
        intent.matches(target, previous: target)
      {
        try Task.checkCancellation()
        await sender.service.finishRequest(lease)
        return .init(outcome: .confirmed(.ack), dispatched: false, value: [target])
      }
      let receipt = MutedKeywordReceipt(
        owner: owner.id, operation: operation,
        intent: intent, oldID: target?.id, previous: target)
      let profile: EndpointID
      var values: [String: JSONValue]
      switch operation {
      case .create:
        profile = .rweb088Web1
        values = ["keyword": .string(intent.keyword)]
      case .update:
        profile = .rweb089Web2
        values = ["id": .string(target?.id ?? "")]
      case .destroy:
        profile = .rweb090Web1
        values = ["ids": .string(target?.id ?? "")]
      }
      if operation != .destroy {
        values["mute_surfaces"] = .string(intent.wireSurfaces.joined(separator: ","))
        values["mute_options"] = .string(intent.wireOptions.joined(separator: ","))
        if let duration = intent.duration { values["duration"] = .string(duration.rawValue) }
      }
      let ack = try await sender.sendFormWrite(
        profile,
        values: values, owner: owner, lease: lease,
        beforeSend: {
          try self.journal.claim(receipt, owner: owner)
          attempted.withLock { $0 = receipt }
        },
        dispatched: {
          dispatch.mark()
          attempted.withLock { value in
            guard var next = value else {
              persistenceFailed.withLock { $0 = true }
              return
            }
            next.dispatched = true
            next.phase = .dispatched
            next.dispatchFence = (try? sender.observations.begin(owner)).map(DispatchFence.init)
            value = next
            do { try self.journal.update(next, owner: owner) } catch {
              persistenceFailed.withLock { $0 = true }
            }
          }
        }, decode: MutedKeyword.list)
      acknowledged = true
      guard !persistenceFailed.withLock({ $0 }) else { throw NotificationFilterError.persistence }
      var current = try requireReceipt(attempted.withLock { $0 })
      current.phase = .acknowledged
      if operation != .destroy {
        let candidates = ack.filter { $0.keyword == intent.keyword }
        guard candidates.count == 1, let object = candidates.first,
          intent.matches(object, previous: current.previous),
          !ack.contains(where: { $0.id == target?.id && $0.id != object.id })
        else { throw NotificationFilterError.incomplete }
        current.acknowledged = object
      }
      // The receipt records the acknowledged identity (and so retires a replaced one) before it
      // closes; the acknowledged word is the confirmed state and no list read follows the write.
      try journal.update(current, owner: owner)
      attempted.withLock { $0 = current }
      let confirmedWords = current.acknowledged.map { [$0] } ?? []
      try await sender.service.validateRequest(lease)
      try Task.checkCancellation()
      try finish(current, in: confirmedWords, owner: owner)
      await sender.service.finishRequest(lease)
      return .init(
        attempt: current.id, outcome: .confirmed(.ack), dispatched: true, value: confirmedWords)
    } catch {
      var valid = true
      if let captured {
        do { try await reader.sender.service.validateRequest(captured) } catch { valid = false }
        await reader.sender.service.finishRequest(captured)
      }
      let classified: PostActionResult<[MutedKeyword]> = dispatch.failure(
        valid ? error : OwnershipError.superseded, acknowledged: acknowledged)
      let result = PostActionResult<[MutedKeyword]>(
        attempt: attempted.withLock { $0?.id } ?? classified.attempt,
        outcome: classified.outcome, dispatched: classified.dispatched)
      if var current = attempted.withLock({ $0 }) {
        do {
          if !dispatch.dispatched
            || {
              if case .refused = result.outcome { return true }
              return false
            }()
          {
            try finish(current, in: target.map { [$0] } ?? [], owner: owner)
          } else {
            current.phase = .unknown
            current.dispatched = true
            current.recoveryFence = DispatchFence(try reader.sender.observations.begin(owner))
            try journal.update(current, owner: owner)
          }
        } catch {
          return .init(
            attempt: current.id, outcome: dispatch.dispatched ? .unknown : .notSent(.unavailable),
            dispatched: dispatch.dispatched)
        }
      }
      return result
    }
  }
  private func keywords(owner: AccountRef, fresh: Bool, compact: Bool = true) async throws
    -> NotificationFilterRead<[MutedKeyword]>
  {
    guard compact else { return try await reader.keywords(owner: owner, fresh: fresh) }
    let marker = try reader.sender.observations.begin(owner)
    let snapshot = try journal.historySnapshot(owner: owner, after: marker)
    let result = try await reader.keywords(owner: owner, fresh: fresh)
    if let observation = result.observation, snapshot.fence.precedes(observation) {
      try journal.reconcileHistory(
        result.value, observation: observation, snapshot: snapshot, owner: owner)
    }
    return result
  }
  private func finish(
    _ receipt: MutedKeywordReceipt, in keywords: [MutedKeyword], owner: AccountRef,
    retiring: Set<String> = []
  ) throws {
    guard
      !receipt.hasIdentityConflict(in: keywords, retiredIDs: try journal.retiredIDs(owner: owner))
    else { throw NotificationFilterError.conflict }
    try journal.finish(receipt, owner: owner, retiring: retiring)
  }
  static func confirmed(
    _ receipt: MutedKeywordReceipt, in keywords: [MutedKeyword], retiredIDs: Set<String> = []
  ) -> Bool {
    guard !receipt.hasIdentityConflict(in: keywords, retiredIDs: retiredIDs) else { return false }
    let same = keywords.filter { $0.keyword == receipt.intent.keyword }
    if receipt.operation == .destroy {
      return same.isEmpty && !keywords.contains(where: { $0.id == receipt.oldID })
    }
    guard same.count == 1, let ack = receipt.acknowledged, let actual = same.first,
      receipt.intent.matches(actual, previous: receipt.previous), actual.id == ack.id,
      actual.keyword == ack.keyword,
      actual.surfaces?.sorted() == ack.surfaces?.sorted(),
      actual.options?.sorted() == ack.options?.sorted(),
      actual.validUntil == ack.validUntil
    else { return false }
    return receipt.operation != .update || receipt.oldID == actual.id
      || !keywords.contains(where: { $0.id == receipt.oldID })
  }
}
private func requireReceipt(_ value: MutedKeywordReceipt?) throws -> MutedKeywordReceipt {
  guard let value else { throw NotificationFilterError.persistence }
  return value
}

public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostPersistence
import RoostPlatform
import Synchronization

public enum UnsentOutcome: Sendable, Equatable {
  case confirmed, localCleanupPending, unlocked
  case notSent(FailureCategory)
  case refused([Int])
  case unknown
  case noMatch
  case candidates([UnsentPost])
  case scheduledMayHavePublished
  case publishedDraftRemains(PostIdentity)
}
public struct UnsentTaskSnapshot: Sendable, Equatable, Identifiable {
  public var id: UUID { draft.id }
  public let draft: Draft
  public let receipt: UnsentPublication?
  public let outcome: UnsentOutcome
  public let dispatched: Bool
  public let cleanupOutcome: UnsentOutcome?
  public init(
    draft: Draft, receipt: UnsentPublication?, outcome: UnsentOutcome, dispatched: Bool,
    cleanupOutcome: UnsentOutcome? = nil
  ) {
    self.draft = draft
    self.receipt = receipt
    self.outcome = outcome
    self.dispatched = dispatched
    self.cleanupOutcome = cleanupOutcome
  }
}

/// Coordinates all saved-post mutations. Each durable claim is made by the sender immediately
/// before its one write; cancellation cannot prevent acknowledgement/release persistence.
public actor UnsentCoordinator {
  public let service: any UnsentPostServing
  let drafts: DraftStore
  let journal: any UnsentPublicationPersisting
  private let attachments: (any AttachmentStoring)?
  let publisher: PublishCoordinator?
  let verifier: (any ThreadPostVerifying)?
  private let now: @Sendable () -> Date
  private var running: Set<UUID> = []
  private var resultOwners: [UUID: AccountRef] = [:]
  private var results: [UUID: UnsentTaskSnapshot] = [:]
  public init(
    service: any UnsentPostServing, drafts: DraftStore, journal: any UnsentPublicationPersisting,
    attachments: (any AttachmentStoring)? = nil, publisher: PublishCoordinator? = nil,
    verifier: (any ThreadPostVerifying)? = nil, now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.service = service
    self.drafts = drafts
    self.journal = journal
    self.attachments = attachments
    self.publisher = publisher
    self.verifier = verifier
    self.now = now
  }
  public func snapshots(owner: AccountRef) -> [UnsentTaskSnapshot] {
    results.values.filter { resultOwners[$0.id] == owner }.sorted {
      $0.id.uuidString < $1.id.uuidString
    }
  }
  public func read(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] {
    try await service.list(kind, owner: owner)
  }
  public func restore(owner: AccountRef) async throws -> [UnsentTaskSnapshot] {
    try await restore(owner: owner, matching: drafts).tasks
  }

  /// Restores pending journals and returns the read drafts only when no reconciliation ran and
  /// `store` is provably the same `DraftStore` persistence actor for `owner`.
  package func restore(owner: AccountRef, matching store: any DraftStoring) async throws -> (
    tasks: [UnsentTaskSnapshot], unchangedDrafts: [Draft]?
  ) {
    let batch = try await drafts.drafts(owner: owner)
    var reconciled = false
    for draft in batch.drafts where draft.unsent?.locksSending == true {
      reconciled = true
      // Pending journals surviving a crash may have crossed transport before the process
      // could persist its callback. Recovery is read-only and conservatively keeps the lock.
      _ = try await reconcile(draft, owner: owner)
    }
    let unchanged = !reconciled && matchesDraftStore(store, batch: batch, owner: owner)
    return (snapshots(owner: owner), unchanged ? batch.drafts : nil)
  }

  private func matchesDraftStore(
    _ store: any DraftStoring, batch: DraftBatch, owner: AccountRef
  ) -> Bool {
    guard let concrete = store as? DraftStore,
      concrete.persistence === drafts.persistence,
      let snapshot = batch.publicationSnapshot
    else { return false }
    return snapshot.storeID == ObjectIdentifier(concrete.persistence) && snapshot.owner == owner
  }
  /// `baseline` is the caller's latest list of that kind. It only narrows candidates when a
  /// create's outcome stays unknown; an acknowledged write is confirmed without reading X.
  public func perform(
    _ draft: Draft, operation: UnsentOperation, content: UnsentContent,
    expected: [UnsentPost] = [], baseline: [UnsentPost]? = nil, auxiliary: Bool = false,
    owner: AccountRef, progress: (@Sendable () async throws -> Void)? = nil
  ) async throws -> UnsentTaskSnapshot {
    guard draft.owner == owner.id, draft.revision != nil, draft.threadID == nil,
      !running.contains(draft.id)
    else { throw UnsentError.locked }
    let current = try await currentDraft(draft.id, owner: owner)
    if current.unsent?.locksSending == true { return try await reconcile(current, owner: owner) }
    guard current.revision == draft.revision else { throw UnsentError.changed }
    running.insert(draft.id)
    defer { running.remove(draft.id) }
    let claim = Mutex<Draft?>(nil)
    let dispatched = Mutex(false)
    var acknowledged = false
    let journal = self.journal
    do {
      let id = try await service.write(
        operation, content: content, expected: expected, owner: owner,
        beforeSend: {
          let receipt = UnsentPublication(
            owner: owner, draftID: draft.id, operation: operation,
            content: content,
            baselineIDs: operation.isCreate ? baseline.map { Set($0.map(\.id)) } : nil,
            auxiliary: auxiliary, targets: expected)
          let saved = try await journal.begin(receipt, draft: draft, owner: owner)
          claim.withLock { $0 = saved }
          try await progress?()
          try Task.checkCancellation()
        }, onDispatched: { dispatched.withLock { $0 = true } })
      guard dispatched.withLock({ $0 }) else { throw UnsentError.unconfirmed }
      acknowledged = true
      guard var saved = claim.withLock({ $0 }), var receipt = saved.unsent else {
        throw UnsentError.storage
      }
      // The acknowledgement confirms the write: a create's `rest_id`, or `"Done"` for an edit
      // or a deletion of every target.
      receipt.phase = .confirmed
      receipt.dispatched = true
      receipt.remoteID = id
      if operation.isDelete { receipt.confirmedDeleted = Set(operation.targetIDs) }
      let confirmed = receipt
      saved = try await Task.detached { try await journal.update(confirmed, owner: owner) }.value
      claim.withLock { $0 = saved }
      return await cleanup(saved, receipt: confirmed, owner: owner)
    } catch {
      let sent = dispatched.withLock { $0 }
      let claimed = claim.withLock { $0 }
      let saved = claimed ?? draft
      if !sent {
        // A ready editor receipt is not a claim made by this write. A preflight read failure
        // must preserve it, without attempting revocation or inventing a storage failure.
        let released =
          claimed == nil ? saved : await release(saved, owner: owner, dispatched: sent)
        return remember(
          UnsentTaskSnapshot(
            draft: released ?? saved, receipt: (released ?? saved).unsent,
            outcome: .notSent(
              released == nil && saved.unsent != nil
                ? .storage : PublishFailure.classifyBeforeDispatch(error)), dispatched: false),
          owner: owner)
      }
      let codes = acknowledged ? [] : PublicationOutcome.serviceCodes(error)
      if !codes.isEmpty && !PublicationOutcome.answerMayHoldAPost(error) {
        if let released = await release(saved, owner: owner, dispatched: sent) {
          return remember(
            UnsentTaskSnapshot(
              draft: released, receipt: released.unsent, outcome: .refused(codes), dispatched: true),
            owner: owner)
        }
      }
      if var receipt = saved.unsent {
        receipt.phase = .unknown
        receipt.dispatched = true
        do {
          let updated = try await Task.detached { try await journal.update(receipt, owner: owner) }
            .value
          return remember(
            UnsentTaskSnapshot(
              draft: updated, receipt: updated.unsent, outcome: .unknown, dispatched: true),
            owner: owner)
        } catch {
          // A failed persistence commit is reported with the original durable barrier intact.
          return remember(
            UnsentTaskSnapshot(
              draft: saved, receipt: saved.unsent, outcome: .unknown, dispatched: true),
            owner: owner)
        }
      }
      return remember(
        UnsentTaskSnapshot(
          draft: saved, receipt: saved.unsent, outcome: .unknown, dispatched: true), owner: owner)
    }
  }
  public func reconcile(_ draft: Draft, owner: AccountRef, choosing candidateID: String? = nil)
    async throws -> UnsentTaskSnapshot
  {
    var current = try await currentDraft(draft.id, owner: owner)
    guard var receipt = current.unsent, receipt.owner.id == owner.id else {
      throw UnsentError.changed
    }
    if receipt.phase == .confirmed { return await cleanup(current, receipt: receipt, owner: owner) }
    if case .publishDraft = receipt.operation {
      return try await reconcilePublication(current, owner: owner)
    }
    if let publishedPost = receipt.publishedPost {
      return remember(
        UnsentTaskSnapshot(
          draft: current, receipt: receipt,
          outcome: .publishedDraftRemains(publishedPost), dispatched: true), owner: owner)
    }
    let list: [UnsentPost]
    do { list = try await service.list(receipt.operation.kind, owner: owner) } catch {
      return remember(
        UnsentTaskSnapshot(draft: current, receipt: receipt, outcome: .unknown, dispatched: true),
        owner: owner)
    }
    let outcome: UnsentOutcome
    if receipt.operation.isDelete {
      receipt.confirmedDeleted = Set(receipt.operation.targetIDs).subtracting(list.map(\.id))
      if receipt.operation.kind == .scheduled,
        receipt.targets.contains(where: { $0.executeAt.map { $0 <= now() } ?? true })
      {
        outcome = .scheduledMayHavePublished
      } else {
        outcome =
          receipt.confirmedDeleted.count == receipt.operation.targetIDs.count
          ? .confirmed : .unknown
      }
    } else if case .publishDraft = receipt.operation {
      outcome = .unknown
    } else {
      let candidates = list.filter { value in
        guard value.content.matches(receipt.content), value.kind == receipt.operation.kind else {
          return false
        }
        if value.kind == .scheduled {
          guard value.state == .scheduled,
            value.executeAtSeconds == receipt.operation.executeAtSeconds
          else { return false }
        }
        if let exact = receipt.remoteID ?? receipt.operation.targetIDs.first {
          return value.id == exact
        }
        guard let baseline = receipt.baselineIDs else { return false }
        return !baseline.contains(value.id)
      }.filter { !receipt.operation.isCreate || receipt.baselineIDs?.contains($0.id) != true }
      if let candidateID {
        guard let selected = candidates.first(where: { $0.id == candidateID }) else {
          throw UnsentError.changed
        }
        receipt.remoteID = selected.id
        outcome = .confirmed
      } else if candidates.count == 1 {
        receipt.remoteID = candidates[0].id
        outcome = .confirmed
      } else if candidates.count > 1 {
        outcome = .candidates(candidates)
      } else if receipt.operation.executeAtSeconds.map({ Double($0) <= now().timeIntervalSince1970 }
      ) == true {
        outcome = .scheduledMayHavePublished
      } else {
        outcome = .noMatch
      }
    }
    receipt.dispatched = true
    receipt.phase = outcome == .confirmed ? .confirmed : .unknown
    do { current = try await journal.update(receipt, owner: owner) } catch {
      return remember(
        UnsentTaskSnapshot(
          draft: current, receipt: current.unsent, outcome: .unknown, dispatched: true),
        owner: owner)
    }
    if outcome == .confirmed { return await cleanup(current, receipt: receipt, owner: owner) }
    return remember(
      UnsentTaskSnapshot(draft: current, receipt: receipt, outcome: outcome, dispatched: true),
      owner: owner)
  }
  /// Requires a fresh read and an explicit declaration. For elapsed schedules this ends
  /// only the local action after a profile check; it makes no claim that X never posted.
  public func acknowledgeNoCreation(_ draft: Draft, owner: AccountRef, checked: Bool) async throws
    -> Draft
  {
    guard checked, resultOwners[draft.id] == owner, let previous = results[draft.id],
      previous.outcome == .noMatch || previous.outcome == .scheduledMayHavePublished,
      let receipt = draft.unsent, receipt.id == previous.receipt?.id,
      receipt.publishedPost == nil,
      !receipt.operation.isDelete
        || (receipt.operation.kind == .scheduled && previous.outcome == .scheduledMayHavePublished)
    else { throw UnsentError.locked }
    try await drafts.validateOwner(owner)
    if case .publishDraft = receipt.operation,
      let publication = try await drafts.publication(for: draft.id, owner: owner),
      publication.post == nil
    {
      _ = try await drafts.acknowledgeUncertainPublication(
        draft.id, attempt: publication.attempt, owner: owner)
    }
    let released = try await journal.release(receipt, owner: owner)
    results[draft.id] = nil
    resultOwners[draft.id] = nil
    return released
  }
  func cleanup(_ draft: Draft, receipt: UnsentPublication, owner: AccountRef) async
    -> UnsentTaskSnapshot
  {
    do {
      let prepared = try await journal.prepareCleanup(receipt, owner: owner)
      guard var pending = prepared.unsent, let files = pending.cleanupFiles else {
        throw UnsentError.storage
      }
      // Removal is idempotent, so one journal write after the files are gone is enough: an
      // interrupted pass repeats the same removals from the durable list.
      if !files.isEmpty {
        guard let attachments else { throw UnsentError.storage }
        try await drafts.validateOwner(owner)
        for file in files { try attachments.removeIfPresent(file, owner: owner.id) }
        pending.cleanupFiles = []
        _ = try await journal.update(pending, owner: owner)
      }
      try await journal.complete(pending, owner: owner)
      return remember(
        UnsentTaskSnapshot(
          draft: prepared, receipt: pending, outcome: .confirmed, dispatched: true), owner: owner)
    } catch {
      return remember(
        UnsentTaskSnapshot(
          draft: draft, receipt: receipt, outcome: .localCleanupPending, dispatched: true),
        owner: owner)
    }
  }
  func release(
    _ draft: Draft, owner: AccountRef, dispatched: Bool, publicationAttempt: UUID? = nil
  ) async -> Draft? {
    guard var receipt = draft.unsent else { return draft }
    receipt.dispatched = dispatched
    let journal = self.journal
    do {
      return try await Task.detached {
        if !dispatched {
          return try await journal.releaseUndispatched(
            receipt, owner: owner, publicationAttempt: publicationAttempt)
        }
        return try await journal.release(receipt, owner: owner)
      }.value
    } catch { return nil }
  }
  func currentDraft(_ id: UUID, owner: AccountRef) async throws -> Draft {
    guard let current = try await drafts.draft(id, owner: owner) else { throw UnsentError.changed }
    return current
  }
  @discardableResult func remember(_ snapshot: UnsentTaskSnapshot, owner: AccountRef)
    -> UnsentTaskSnapshot
  {
    results[snapshot.id] = snapshot
    resultOwners[snapshot.id] = owner
    return snapshot
  }
}

public import Foundation
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostPersistence
import RoostPlatform
import RoostText

public nonisolated enum ThreadPublishPhase: Sendable, Equatable {
  case idle
  case preparing(PublishStage)
  case verifying, stopped
  case failed(PublishStage)
  case uncertain(UUID)
  case needsVerification(PostIdentity)
  case completed
  public var isRunning: Bool {
    switch self {
    case .preparing, .verifying: true
    default: false
    }
  }
}

public nonisolated struct ThreadPublishSnapshot: Sendable, Equatable, Identifiable {
  public var id: UUID { group.id }
  public let owner: AccountRef
  public let group: ThreadDraft
  public let phase: ThreadPublishPhase
  public let stopping: Bool
  public let failureCause: FailureCategory?
  public let upload: UploadProgress?

  init(
    owner: AccountRef, group: ThreadDraft, phase: ThreadPublishPhase, stopping: Bool,
    failureCause: FailureCategory? = nil, upload: UploadProgress? = nil
  ) {
    self.owner = owner
    self.group = group
    self.phase = phase
    self.stopping = stopping
    self.failureCause = failureCause
    self.upload = upload
  }
}

/// Process-owned serial work. Only a durable, independently verified prefix supplies the next
/// parent. Reopening is local; explicit Start resumes known acknowledgements with reads only.
public actor ThreadPublishCoordinator {
  private let threads: ThreadDraftStore
  private let drafts: DraftStore
  private let publishing: PublishCoordinator
  private let verifier: any ThreadPostVerifying
  public nonisolated let mediaPolicy: PostMediaPolicy
  private struct Job {
    var snapshot: ThreadPublishSnapshot
    var task: Task<Void, Never>?
    let runID: UUID
  }
  private var jobs: [UUID: Job] = [:]
  private var listeners: [UUID: (AccountRef, AsyncStream<[ThreadPublishSnapshot]>.Continuation)] =
    [:]

  public init(
    threads: ThreadDraftStore, drafts: DraftStore, publishing: PublishCoordinator,
    verifier: any ThreadPostVerifying, mediaPolicy: PostMediaPolicy = .ordinary
  ) {
    self.threads = threads
    self.drafts = drafts
    self.publishing = publishing
    self.verifier = verifier
    self.mediaPolicy = mediaPolicy
  }

  public func updates(owner: AccountRef) -> AsyncStream<[ThreadPublishSnapshot]> {
    let (stream, continuation) = AsyncStream<[ThreadPublishSnapshot]>.makeStream()
    let id = UUID()
    listeners[id] = (owner, continuation)
    continuation.yield(tasks(owner: owner))
    continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
    return stream
  }
  private func removeListener(_ id: UUID) { listeners[id] = nil }
  public func tasks(owner: AccountRef) -> [ThreadPublishSnapshot] {
    jobs.values.map(\.snapshot).filter { $0.owner == owner }
  }
  private func changed() {
    for (owner, listener) in listeners.values { listener.yield(tasks(owner: owner)) }
  }

  public func restore(_ group: ThreadDraft, owner: AccountRef) async throws -> ThreadPublishSnapshot
  {
    if let job = jobs[group.id], job.snapshot.phase.isRunning {
      guard job.snapshot.owner == owner else { throw ThreadDraftError.busy }
      return job.snapshot
    }
    let loaded = try await readThreadsWithPublications([group.id], owner: owner)
    guard let entry = loaded[group.id] else { throw DraftError.notFound }
    if let job = jobs[group.id], job.snapshot.phase.isRunning {
      guard job.snapshot.owner == owner else { throw ThreadDraftError.busy }
      return job.snapshot
    }
    let value = restoredSnapshot(for: entry.group, receipt: entry.nextPublication, owner: owner)
    if jobs[group.id]?.snapshot != value {
      jobs[group.id] = Job(snapshot: value, runID: UUID())
      changed()
    }
    return value
  }

  private func restoredSnapshot(
    for current: ThreadDraft, receipt: DraftPublicationReceipt?, owner: AccountRef
  ) -> ThreadPublishSnapshot {
    let phase: ThreadPublishPhase
    if current.isComplete {
      phase = .completed
    } else if let receipt {
      phase = receipt.post.map { .needsVerification($0) } ?? .uncertain(receipt.attempt)
    } else {
      // Only a journal-free failure/stop is reusable. The group value does not contain the
      // child's receipt, so even an identical group must first check for a newly claimed send.
      if let job = jobs[current.id], job.snapshot.owner == owner, job.snapshot.group == current {
        switch job.snapshot.phase {
        case .failed, .stopped: return job.snapshot
        default: break
        }
      }
      phase = .idle
    }
    return ThreadPublishSnapshot(owner: owner, group: current, phase: phase, stopping: false)
  }

  /// List restoration uses receipt hints only from the same account session and store.
  /// Re-read live jobs and receipts, then send one update for the whole batch.
  package func restore(
    _ groups: [ThreadDraft], owner: AccountRef, snapshot: DraftBatchPublicationSnapshot? = nil
  ) async throws {
    guard !groups.isEmpty else { return }
    let trusted = snapshot.flatMap {
      threads.persistence === drafts.persistence
        && $0.storeID == ObjectIdentifier(threads.persistence) && $0.owner == owner ? $0 : nil
    }
    var liveIDs: [UUID] = []
    for group in groups {
      guard group.owner == owner.id else { throw DraftError.wrongOwner }
      if let job = jobs[group.id] {
        if job.snapshot.phase.isRunning {
          guard job.snapshot.owner == owner else { throw ThreadDraftError.busy }
          continue
        }
        if trusted != nil, group.isComplete, job.snapshot.owner == owner,
          job.snapshot.phase == .completed, job.snapshot.group == group
        {
          continue
        }
      } else if let trusted, !group.isComplete,
        group.nextItem.map({ !trusted.receiptDraftIDs.contains($0.id) }) ?? true
      {
        // No existing job or durable receipt. Do not retain a copy of an idle group.
        continue
      }
      liveIDs.append(group.id)
    }
    let live = try await readThreadsWithPublications(liveIDs, owner: owner)
    var didChange = false
    defer { if didChange { changed() } }
    for id in liveIDs {
      try Task.checkCancellation()
      // A send may have started in another window during the read.
      if let job = jobs[id], job.snapshot.phase.isRunning {
        guard job.snapshot.owner == owner else { throw ThreadDraftError.busy }
        continue
      }
      guard let entry = live[id] else { throw DraftError.notFound }
      let value = restoredSnapshot(for: entry.group, receipt: entry.nextPublication, owner: owner)
      if value.phase == .idle, jobs[id]?.snapshot.owner != owner {
        if jobs.removeValue(forKey: id) != nil { didChange = true }
      } else if jobs[id]?.snapshot != value {
        jobs[id] = Job(snapshot: value, runID: UUID())
        didChange = true
      }
    }
  }

  private func readThreadsWithPublications(_ ids: [UUID], owner: AccountRef) async throws
    -> [UUID: RestoredThreadDraft]
  {
    let loaded = try await threads.readWithPublications(ids, owner: owner)
    guard threads.persistence !== drafts.persistence else {
      return loaded
    }
    let nextItemIDs = Set(loaded.values.compactMap { $0.group.nextItem?.id })
    let receipts =
      nextItemIDs.isEmpty ? [:] : try await drafts.publications(for: nextItemIDs, owner: owner)
    var merged: [UUID: RestoredThreadDraft] = [:]
    merged.reserveCapacity(loaded.count)
    for (id, entry) in loaded {
      let receipt = entry.group.nextItem.flatMap { receipts[$0.id] }
      merged[id] = RestoredThreadDraft(group: entry.group, nextPublication: receipt)
    }
    return merged
  }

  @discardableResult
  public func start(_ group: ThreadDraft, owner: AccountRef) async throws -> ThreadPublishSnapshot {
    if let job = jobs[group.id], job.snapshot.phase.isRunning {
      guard job.snapshot.owner == owner else { throw ThreadDraftError.busy }
      return job.snapshot
    }
    guard group.owner == owner.id, group.revision != nil
    else { throw ThreadDraftError.invalid }
    let knownACK: Bool
    if let item = group.nextItem {
      knownACK = try await drafts.publication(for: item.id, owner: owner)?.post != nil
    } else {
      knownACK = false
    }
    // A closed creation capability cannot prevent read-only confirmation of a durable ACK.
    guard knownACK || Self.unsupportedItem(in: group, mediaPolicy: mediaPolicy) == nil else {
      throw ThreadDraftError.invalid
    }
    let grant = try await threads.begin(group, owner: owner)
    let runID = UUID()
    let value = ThreadPublishSnapshot(
      owner: owner, group: group,
      phase: group.isComplete ? .completed : .preparing(.preparing), stopping: false)
    jobs[group.id] = Job(snapshot: value, runID: runID)
    if group.isComplete {
      await threads.end(grant)
    } else {
      jobs[group.id]?.task = Task { [self] in await run(grant, runID: runID) }
    }
    changed()
    return value
  }

  /// An upload can stop immediately; a create/confirmation completes before stopping the
  /// chain. This never retracts a remote post or clears an uncertain item journal.
  public func stop(_ id: UUID, owner: AccountRef) {
    guard let job = jobs[id], job.snapshot.owner == owner, job.snapshot.phase.isRunning else {
      return
    }
    jobs[id]?.snapshot = ThreadPublishSnapshot(
      owner: owner, group: job.snapshot.group,
      phase: job.snapshot.phase, stopping: true)
    switch job.snapshot.phase {
    case .preparing(.publishing), .verifying: break
    default: job.task?.cancel()
    }
    changed()
  }
  public func stopSuperseded(keeping owners: Set<AccountRef>) {
    for job in Array(jobs.values) where !owners.contains(job.snapshot.owner) {
      stop(job.snapshot.id, owner: job.snapshot.owner)
    }
  }

  private func record(_ progress: PublishProgress, grant: ThreadRunGrant, runID: UUID) async throws
  {
    guard let job = jobs[grant.groupID], job.runID == runID, job.snapshot.owner == grant.owner,
      !job.snapshot.stopping || job.snapshot.phase == .preparing(.publishing)
    else { throw CancellationError() }
    if let upload = progress.upload {
      guard job.snapshot.phase == .preparing(.uploading),
        let item = job.snapshot.group.nextItem, item.id == progress.draft.id,
        item.revision == progress.draft.revision,
        upload.follows(job.snapshot.upload)
      else { return }
      update(grant.groupID, runID: runID, upload: upload)
      return
    }
    let current = try await threads.read(grant.groupID, owner: grant.owner)
    guard jobs[grant.groupID]?.runID == runID else { throw DraftError.superseded }
    update(grant.groupID, group: current, phase: .preparing(progress.stage), runID: runID)
  }

  private func run(_ grant: ThreadRunGrant, runID: UUID) async {
    let id = grant.groupID
    let owner = grant.owner
    var terminal = ThreadPublishPhase.stopped
    var terminalCause: FailureCategory?
    do {
      while true {
        if jobs[id]?.snapshot.stopping == true { break }
        try Task.checkCancellation()
        guard let item = try await threads.prepareNext(grant, owner: owner) else {
          terminal = .completed
          break
        }
        let receipt = try await drafts.publication(for: item.id, owner: owner)
        if let receipt, receipt.post == nil {
          terminal = .uncertain(receipt.attempt)
          break
        }
        let post: PostIdentity
        if let existing = receipt?.post {
          post = existing
        } else {
          let current = try await threads.read(id, owner: owner)
          guard Self.unsupportedItem(in: current, mediaPolicy: mediaPolicy) == nil else {
            throw ThreadDraftError.invalid
          }
          post = try await publishing.publish(item, owner: owner, threadRun: grant) { progress in
            try await self.record(progress, grant: grant, runID: runID)
          }
        }
        // CreateTweet returned this post (now, or durably before a restart); its identity
        // chains the next part directly. Detail reads are reserved for an unknown outcome.
        update(id, phase: .verifying, runID: runID)
        do {
          let group = try await threads.read(id, owner: owner)
          guard let current = group.nextItem, current.id == item.id else {
            throw ThreadDetailError.unconfirmed
          }
          let confirmation = Self.acknowledged(post, item: current, group: group, owner: owner)
          let saved = try await threads.confirm(confirmation, grant: grant, owner: owner)
          update(id, group: saved, phase: .preparing(.preparing), runID: runID)
          if saved.isComplete {
            terminal = .completed
            break
          }
        } catch {
          terminal = .needsVerification(post)
          terminalCause = PublishFailure.classify(error)
          break
        }
      }
    } catch {
      terminalCause = PublishFailure.classify(error)
      // Cancellation must not cancel the reads that classify an already dispatched write.
      // A fresh task preserves account checks while reading the durable ACK or unknown claim.
      let (current, receipt) = await Task { await recoveryState(id, owner: owner) }.value
      if let current { update(id, group: current, runID: runID) }
      let phase: ThreadPublishPhase
      if let receipt {
        phase = receipt.post.map { .needsVerification($0) } ?? .uncertain(receipt.attempt)
      } else if Task.isCancelled {
        phase = .stopped
      } else if let failure = error as? PublishFailure {
        phase = .failed(failure.stage)
      } else {
        phase = .failed(.preparing)
      }
      terminal = phase
    }
    await threads.end(grant)
    finish(id, phase: terminal, runID: runID, failureCause: terminalCause)
  }

  private func recoveryState(_ id: UUID, owner: AccountRef) async
    -> (ThreadDraft?, DraftPublicationReceipt?)
  {
    let current: ThreadDraft
    do { current = try await threads.read(id, owner: owner) } catch {
      Diagnostics(category: .persistence).record(
        .threadRecoveryReadFailed, cause: PublishFailure.classify(error))
      return (nil, nil)
    }
    guard let item = current.nextItem else { return (current, nil) }
    do { return (current, try await drafts.publication(for: item.id, owner: owner)) } catch {
      Diagnostics(category: .persistence).record(
        .publicationReceiptReadFailed, cause: PublishFailure.classify(error))
      return (current, nil)
    }
  }

  private func update(
    _ id: UUID, group: ThreadDraft? = nil, phase: ThreadPublishPhase? = nil,
    runID: UUID, failureCause: FailureCategory? = nil, upload: UploadProgress? = nil
  ) {
    guard let job = jobs[id], job.runID == runID else { return }
    jobs[id]?.snapshot = ThreadPublishSnapshot(
      owner: job.snapshot.owner,
      group: group ?? job.snapshot.group, phase: phase ?? job.snapshot.phase,
      stopping: job.snapshot.stopping,
      failureCause: phase == nil ? job.snapshot.failureCause : failureCause,
      upload: upload ?? (phase == nil ? job.snapshot.upload : nil))
    changed()
  }
  private func finish(
    _ id: UUID, phase: ThreadPublishPhase, runID: UUID, failureCause: FailureCategory? = nil
  ) {
    guard jobs[id]?.runID == runID else { return }
    if let failureCause {
      let stage: DiagnosticStage? =
        if case .failed(let stage) = phase {
          stage.diagnosticStage
        } else { nil }
      Diagnostics(category: .persistence).record(
        .threadPublicationFailed, cause: failureCause, stage: stage)
    }
    update(id, phase: phase, runID: runID, failureCause: failureCause)
    if jobs[id]?.runID == runID { jobs[id]?.task = nil }
  }

  public func recover(
    _ group: ThreadDraft, candidate: PostIdentity, attempt: UUID,
    owner: AccountRef
  ) async throws -> ThreadPublishSnapshot {
    let grant = try await threads.begin(group, owner: owner)
    do {
      guard let item = group.nextItem,
        let receipt = try await drafts.publication(for: item.id, owner: owner),
        receipt.attempt == attempt, receipt.post == nil
      else { throw DraftError.changed }
      let detail = try await verifier.detail(candidate, owner: owner)
      guard detail.post == candidate, item.attachments.allSatisfy({ $0.upload != nil }),
        detail.matches(text: item.text, mediaIDs: item.attachments.compactMap(\.upload?.mediaID))
      else { throw ThreadDetailError.unconfirmed }
      let confirmation = try Self.confirmation(detail, item: item, group: group, owner: owner)
      _ = try await threads.recover(confirmation, attempt: attempt, grant: grant, owner: owner)
      await threads.end(grant)
      return try await restore(group, owner: owner)
    } catch {
      await threads.end(grant)
      throw error
    }
  }

  public func acknowledgeNotSent(_ group: ThreadDraft, attempt: UUID, owner: AccountRef)
    async throws -> ThreadPublishSnapshot
  {
    let grant = try await threads.begin(group, owner: owner)
    do {
      guard let item = group.nextItem else { throw DraftError.changed }
      _ = try await threads.acknowledgeNotSent(
        item.id, attempt: attempt, grant: grant, owner: owner)
      await threads.end(grant)
      return try await restore(group, owner: owner)
    } catch {
      await threads.end(grant)
      throw error
    }
  }

  /// The confirmation an acknowledged create implies: the account's post, replying to the last
  /// confirmed part, in the root's conversation.
  static func acknowledged(
    _ post: PostIdentity, item: Draft, group: ThreadDraft, owner: AccountRef
  ) -> ThreadPostConfirmation {
    ThreadPostConfirmation(
      itemID: item.id, post: post, author: UserIdentity(userID: owner.id.userID),
      parent: group.confirmed.last?.post,
      conversation: group.confirmed.first?.post ?? post)
  }

  static func confirmation(
    _ detail: ThreadPostDetail, item: Draft, group: ThreadDraft,
    owner: AccountRef
  ) throws -> ThreadPostConfirmation {
    guard detail.author == UserIdentity(userID: owner.id.userID),
      detail.parent == group.confirmed.last?.post,
      detail.replyAuthor == (detail.parent == nil ? nil : detail.author),
      detail.conversation == (group.confirmed.first?.post ?? detail.post),
      detail.quoteEvidence == .null,
      detail.communityID == nil,
      item.attachments.allSatisfy({ $0.upload != nil }),
      detail.matches(text: item.text, mediaIDs: item.attachments.compactMap(\.upload?.mediaID))
    else { throw ThreadDetailError.unconfirmed }
    if PostMediaComposition.classify(item.attachments) == .photoVideo {
      guard detail.managementAvailable, let media = ThreadMediaIntent.evidence(item),
        detail.mediaEvidence == media
      else {
        throw ThreadDetailError.unconfirmed
      }
    }
    return ThreadPostConfirmation(
      itemID: item.id, post: detail.post, author: detail.author,
      parent: detail.parent, conversation: detail.conversation)
  }

  /// An incomplete draft can be saved, but every unsent item is validated before the root is sent.
  public nonisolated static func unsupportedItem(
    in group: ThreadDraft, mediaPolicy: PostMediaPolicy = .ordinary
  ) -> UUID? {
    guard (2...ThreadDraft.maximumItems).contains(group.items.count) else {
      return group.items.first?.id
    }
    for (index, item) in group.items.enumerated().dropFirst(group.confirmed.count) {
      let submitted = item.videoSource?.compose(item.text) ?? item.text
      if !isItemSupported(
        item, index: index, submittedText: submitted,
        remaining: PostLength.remaining(submitted), mediaPolicy: mediaPolicy)
      {
        return item.id
      }
    }
    return nil
  }

  /// Validates one unsent thread item against its submitted text and precomputed remaining count.
  public nonisolated static func isItemSupported(
    _ item: Draft, index: Int, submittedText: String, remaining: Int,
    mediaPolicy: PostMediaPolicy = .ordinary
  ) -> Bool {
    // A later item cannot carry creation options: the first item's body was the only one
    // observed with them, and X refused a reply audience on a reply. Check the whole group
    // before the first remote create.
    if index > 0, !item.options.isDefault { return false }
    // Photo tags, a GIF from X's search and another post's video were only observed in an
    // ordinary new post, so a thread item carrying one is refused here, before any upload
    // or create in the group starts.
    if item.creationIntent != .plain || item.hasUnsupportedMediaIntents { return false }
    // The post length counts the source link the item would submit.
    return item.poll == nil && remaining >= 0
      && (!submittedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !item.attachments.isEmpty)
      && mediaPolicy.permits(item.attachments, target: item.target)
      && item.attachments.allSatisfy({
        [
          "image/png", "image/jpeg", "image/heic", "image/heif", "image/gif", "video/mp4",
          "video/quicktime",
        ]
        .contains($0.contentType ?? "") && PhotoAltText.remaining($0.altText) >= 0
          && (PhotoAltText.normalized($0.altText) == nil || PhotoAltText.supports($0.contentType))
      })
  }
}

public import Foundation
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import RoostPersistence
import RoostPlatform
import RoostText

/// Orchestrates multi-stage publishing (`draft -> prepare attachments -> upload/finalize/status ->
/// metadata -> create -> independent verification`). Each confirmed upload is persisted on the
/// draft before moving on, media still processing never enters creation, uncertain outcomes after
/// transport dispatch are preserved on the draft receipt (surviving dismissal, cancellation and
/// restart) rather than replaying non-idempotent creates, and only a confirmed post removes the
/// draft.
public actor PublishCoordinator {
  public typealias Category = @Sendable (DraftAttachment, UploadPurpose) -> String?
  let drafts: DraftStore
  let threadDrafts: ThreadDraftStore?
  let attachments: any AttachmentStoring
  let uploader: MediaUploader
  let animatedUploader: MediaUploader?
  let videoUploader: MediaUploader?
  let choiceImageUploader: MediaUploader?
  let mediaTasks: MediaTaskCenter?
  let publisher: any PostCreating
  let onConfirmed: (@Sendable (Draft, AccountRef, PostIdentity) async -> Void)?
  public nonisolated let mediaPolicy: PostMediaPolicy
  public nonisolated let threadMediaPolicy: PostMediaPolicy
  let pollCards: PollCardCapabilities?
  let metadata: (any PhotoMetadataWriting)?
  let sourceGifs: (any RemoteGifUploading)?
  let photoPreparationDirectory: URL
  /// The contract names `media_category` but not its values; a reviewed rule supplies them.
  let category: Category
  var publishing: Set<UUID> = []
  struct Job {
    var snapshot: PublishTaskSnapshot
    var task: Task<Void, Never>?
    /// Saved revisions this attempt produced itself, from the submitted draft on. Only a
    /// revision outside them is an edited intent.
    var revisions: Set<UUID> = []
  }
  var jobs: [UUID: Job] = [:]
  var dismissedActivity: Set<UUID> = []
  var listeners: [UUID: (AccountRef, AsyncStream<[PublishTaskSnapshot]>.Continuation)] = [:]
  var sourceAttempts: [UUID: UUID] = [:]
  var sourceDispatch: [UUID: @Sendable () -> Void] = [:]

  public init(
    drafts: DraftStore, attachments: any AttachmentStoring, uploader: MediaUploader,
    publisher: any PostCreating, category: @escaping Category,
    photoPreparationDirectory: URL? = nil, metadata: (any PhotoMetadataWriting)? = nil,
    mediaTasks: MediaTaskCenter? = nil, animatedUploader: MediaUploader? = nil,
    videoUploader: MediaUploader? = nil, choiceImageUploader: MediaUploader? = nil,
    pollCards: PollCardCapabilities? = nil, threadDrafts: ThreadDraftStore? = nil,
    sourceGifs: (any RemoteGifUploading)? = nil,
    mediaPolicy: PostMediaPolicy = .ordinary, threadMediaPolicy: PostMediaPolicy = .ordinary,
    onConfirmed: (@Sendable (Draft, AccountRef, PostIdentity) async -> Void)? = nil
  ) {
    self.drafts = drafts
    self.threadDrafts = threadDrafts
    self.attachments = attachments
    self.uploader = uploader
    self.animatedUploader = animatedUploader
    self.videoUploader = videoUploader
    self.choiceImageUploader = choiceImageUploader
    self.mediaTasks = mediaTasks
    self.publisher = publisher
    self.onConfirmed = onConfirmed
    self.mediaPolicy = mediaPolicy
    self.threadMediaPolicy = threadMediaPolicy
    self.pollCards = pollCards
    self.metadata = metadata
    self.sourceGifs = sourceGifs
    self.category = category
    self.photoPreparationDirectory =
      photoPreparationDirectory
      ?? FileManager.default.temporaryDirectory.appendingPathComponent(
        "Roost-photo-preparation", isDirectory: true)
  }

  public func tasks(owner: AccountRef) -> [PublishTaskSnapshot] {
    jobs.values.map(\.snapshot).filter {
      guard $0.owner == owner else { return false }
      if case .completed = $0.phase { return !dismissedActivity.contains($0.attempt) }
      return true
    }
    .sorted { $0.id.uuidString < $1.id.uuidString }
  }

  /// Clears finished activity from the queue, retaining each job's duplicate-send guard.
  /// No receipt, draft, unfinished or uncertain attempt is removed.
  public func dismissCompletedActivity(owner: AccountRef) async {
    guard let saved = try? await drafts.drafts(owner: owner), saved.unreadable.isEmpty else {
      return
    }
    let retained = Set(saved.drafts.map(\.id))
    for job in jobs.values where job.snapshot.owner == owner && job.snapshot.draft.threadID == nil {
      guard case .completed = job.snapshot.phase, !retained.contains(job.snapshot.id) else {
        continue
      }
      dismissedActivity.insert(job.snapshot.attempt)
    }
    changed()
  }

  public func task(_ id: UUID, owner: AccountRef) -> PublishTaskSnapshot? {
    guard jobs[id]?.snapshot.owner == owner else { return nil }
    return jobs[id]?.snapshot
  }

  /// Observation can end when a sheet closes. The process-owned job continues independently.
  public func updates(owner: AccountRef) -> AsyncStream<[PublishTaskSnapshot]> {
    let (stream, continuation) = AsyncStream<[PublishTaskSnapshot]>.makeStream()
    let id = UUID()
    listeners[id] = (owner, continuation)
    continuation.yield(tasks(owner: owner))
    continuation.onTermination = { [weak self] _ in
      Task { await self?.removeListener(id) }
    }
    return stream
  }

  private func removeListener(_ id: UUID) { listeners[id] = nil }

  /// Explicitly starts one attempt. Reopening or repeating Start returns its existing state;
  /// a create failure is locked until acknowledgeUncertainPost is explicitly called.
  @discardableResult
  public func start(_ draft: Draft, owner: AccountRef) async throws -> PublishTaskSnapshot {
    guard draft.owner == owner.id, draft.revision != nil else {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    _ = try await restore(draft, owner: owner)
    if let existing = jobs[draft.id] {
      guard existing.snapshot.owner == owner else {
        throw PublishFailure(stage: .preparing, draft: draft)
      }
      let refused =
        existing.snapshot.phase == .failed(.publishing)
        && !existing.snapshot.refusalCodes.isEmpty
      if existing.snapshot.phase.isRunning
        || (existing.snapshot.phase == .failed(.publishing) && !refused)
      {
        return existing.snapshot
      }
      if case .completed = existing.snapshot.phase { return existing.snapshot }
      if case .confirmedEarlier = existing.snapshot.phase { return existing.snapshot }
    }
    let attempt = UUID()
    let initialPhase: PublishTaskPhase
    if case .needsVerification = jobs[draft.id]?.snapshot.phase {
      initialPhase = .verifying
    } else {
      initialPhase = .preparing
    }
    let snapshot = PublishTaskSnapshot(
      attempt: attempt, publicationAttempt: jobs[draft.id]?.snapshot.publicationAttempt,
      owner: owner, draft: draft, phase: initialPhase,
      completedAttachments: draft.allAttachments.filter { $0.upload != nil }.count,
      totalAttachments: draft.allAttachments.count, upload: nil, stopping: false,
      requiresMediaConfirmation: draft.target.communityDestination == nil
        && PostMediaComposition.classify(draft.attachments) == .photoVideo,
      requiresCommunityConfirmation: draft.target.communityDestination != nil)
    jobs[draft.id] = Job(snapshot: snapshot, revisions: Set([draft.revision].compactMap { $0 }))
    jobs[draft.id]?.task = Task { [self] in
      await runAttempt(draft, owner: owner, attempt: attempt)
    }
    changed()
    return snapshot
  }

  /// Cancellation is an upload/preparation action, never a promise to undo a remote post.
  @discardableResult
  public func cancel(_ id: UUID, owner: AccountRef) -> Bool {
    guard let job = jobs[id], job.snapshot.owner == owner, job.snapshot.canCancel else {
      return false
    }
    replace(job.snapshot, phase: job.snapshot.phase, stopping: true)
    job.task?.cancel()
    return true
  }

  public func cancelSuperseded(keeping owners: Set<AccountRef>) {
    for job in Array(jobs.values) where !owners.contains(job.snapshot.owner) {
      _ = cancel(job.snapshot.id, owner: job.snapshot.owner)
    }
  }

  public func finishReviewedReply(_ id: UUID, owner: AccountRef, revision: UUID, attempt: UUID)
    async throws
  {
    guard jobs[id]?.snapshot.phase.isRunning != true else { throw DraftError.changed }
    let files = try await drafts.persistence.finishReviewedReply(
      id, attempt: attempt, revision: revision, owner: owner)
    if jobs[id]?.snapshot.publicationAttempt == attempt {
      jobs[id] = nil
      changed()
    }
    for file in files where !file.isRemote { try? attachments.remove(file, owner: owner.id) }
  }

  /// The UI requires the person to check their profile before enabling a new explicit attempt.
  public func acknowledgeUncertainPost(_ id: UUID, owner: AccountRef, attempt: UUID)
    async throws -> Draft?
  {
    guard jobs[id]?.snapshot.phase.isRunning != true,
      let receipt = try await drafts.publication(for: id, owner: owner), receipt.post == nil
    else { return nil }
    guard receipt.attempt == attempt else { throw DraftError.changed }
    let saved = try await drafts.acknowledgeUncertainPublication(
      id, attempt: receipt.attempt, owner: owner)
    jobs[id] = nil
    changed()
    return saved
  }

  /// Restores a publication journal before enabling editing/retry. It never issues a request.
  public func restore(_ draft: Draft, owner: AccountRef) async throws -> PublishTaskSnapshot? {
    guard draft.threadID == nil else { throw ThreadDraftError.linkedItem }
    guard draft.owner == owner.id else { throw PublishFailure(stage: .preparing, draft: draft) }
    if let job = jobs[draft.id], job.snapshot.phase.isRunning {
      guard job.snapshot.owner == owner else {
        throw PublishFailure(stage: .preparing, draft: draft)
      }
      return job.snapshot
    }
    guard draft.revision != nil else { return nil }
    if let receipt = try await drafts.publication(for: draft.id, owner: owner) {
      if receipt.post != nil, !receipt.verificationPending {
        await cleanupConfirmedPublication(receipt, owner: owner)
      }
      let snapshot = restoredSnapshot(for: draft, receipt: receipt, owner: owner)
      if let active = jobs[draft.id], active.snapshot.phase.isRunning {
        guard active.snapshot.owner == owner else {
          throw PublishFailure(stage: .preparing, draft: draft)
        }
        return active.snapshot
      }
      jobs[draft.id] = Job(snapshot: snapshot, revisions: [receipt.revision])
      changed()
      return snapshot
    }
    if reconcileRestoredWithoutReceipt(draft, owner: owner) {
      changed()
    }
    return jobs[draft.id]?.snapshot
  }

  /// Restore list activity without issuing creation requests or broadcasting per draft.
  package func restore(
    _ savedDrafts: [Draft], owner: AccountRef, snapshot: DraftBatchPublicationSnapshot? = nil
  ) async throws {
    guard !savedDrafts.isEmpty else { return }
    let trusted = snapshot.flatMap {
      $0.storeID == ObjectIdentifier(drafts.persistence) && $0.owner == owner ? $0 : nil
    }
    var liveIDs = Set<UUID>()
    for draft in savedDrafts {
      guard draft.threadID == nil else { throw ThreadDraftError.linkedItem }
      guard draft.owner == owner.id else { throw PublishFailure(stage: .preparing, draft: draft) }
      if let job = jobs[draft.id], job.snapshot.phase.isRunning {
        guard job.snapshot.owner == owner else {
          throw PublishFailure(stage: .preparing, draft: draft)
        }
        continue
      }
      guard draft.revision != nil else { continue }
      if trusted?.receiptDraftIDs.contains(draft.id) != false || jobs[draft.id] != nil {
        liveIDs.insert(draft.id)
      }
    }
    let receipts = try await drafts.publications(for: liveIDs, owner: owner)
    var didChange = false
    defer { if didChange { changed() } }
    for draft in savedDrafts where liveIDs.contains(draft.id) {
      try Task.checkCancellation()
      if let active = jobs[draft.id], active.snapshot.phase.isRunning {
        guard active.snapshot.owner == owner else {
          throw PublishFailure(stage: .preparing, draft: draft)
        }
        continue
      }
      if let receipt = receipts[draft.id] {
        if receipt.post != nil, !receipt.verificationPending {
          await cleanupConfirmedPublication(receipt, owner: owner)
        }
        if let active = jobs[draft.id], active.snapshot.phase.isRunning {
          guard active.snapshot.owner == owner else {
            throw PublishFailure(stage: .preparing, draft: draft)
          }
          continue
        }
        let value = restoredSnapshot(for: draft, receipt: receipt, owner: owner)
        if jobs[draft.id]?.snapshot != value {
          jobs[draft.id] = Job(snapshot: value, revisions: [receipt.revision])
          didChange = true
        }
      } else if reconcileRestoredWithoutReceipt(draft, owner: owner) {
        didChange = true
      }
    }
  }

  private func restoredSnapshot(
    for draft: Draft, receipt: DraftPublicationReceipt, owner: AccountRef
  ) -> PublishTaskSnapshot {
    let phase: PublishTaskPhase
    if let post = receipt.post {
      phase =
        receipt.verificationPending
        ? .needsVerification(post)
        : (receipt.revision == draft.revision || draft.unsent?.publishedPost == post
          ? .completed(post) : .confirmedEarlier(post))
    } else {
      phase = .failed(.publishing)
    }
    return PublishTaskSnapshot(
      attempt: receipt.attempt, publicationAttempt: receipt.attempt,
      owner: owner, draft: draft, phase: phase,
      completedAttachments: draft.allAttachments.filter { $0.upload != nil }.count,
      totalAttachments: draft.allAttachments.count, upload: nil, stopping: false,
      requiresMediaConfirmation: receipt.mediaVerification != nil,
      requiresCommunityConfirmation: receipt.communityVerification != nil,
      dispatched: receipt.post != nil || receipt.verificationPending
        || receipt.mediaVerification != nil || receipt.communityVerification != nil
        || phase == .failed(.publishing))
  }

  private func reconcileRestoredWithoutReceipt(_ draft: Draft, owner: AccountRef) -> Bool {
    var mutated = false
    if let existing = jobs[draft.id], existing.snapshot.owner != owner {
      jobs[draft.id] = nil
      mutated = true
    }
    if let job = jobs[draft.id], let revision = draft.revision,
      job.snapshot.draft.revision != revision, !job.revisions.contains(revision)
    {
      let previous = job.snapshot
      switch previous.phase {
      case .completed(let post), .confirmedEarlier(let post):
        updateJobSnapshot(previous, phase: .confirmedEarlier(post), draft: draft)
        mutated = true
      default: break
      }
    }
    return mutated
  }

  private func runAttempt(_ draft: Draft, owner: AccountRef, attempt: UUID) async {
    do {
      let post = try await publish(draft, owner: owner) { progress in
        try await self.record(progress, id: draft.id, attempt: attempt)
      }
      await onConfirmed?(draft, owner, post)
      finish(draft.id, attempt: attempt, phase: .completed(post))
    } catch let interruption as PublishInterruption {
      finish(
        draft.id, attempt: attempt, phase: .interrupted(interruption.reason),
        draft: interruption.draft, failedAttachmentID: interruption.attachmentID)
    } catch let failure as PublishFailure {
      let receipt: DraftPublicationReceipt?
      if failure.stage == .publishing || failure.stage == .verifying {
        do { receipt = try await drafts.publication(for: draft.id, owner: owner) } catch {
          Diagnostics(category: .persistence).record(
            .publicationReceiptReadFailed, cause: PublishFailure.classify(error))
          receipt = nil
        }
      } else {
        receipt = nil
      }
      let phase: PublishTaskPhase
      if receipt?.verificationPending == true, let post = receipt?.post {
        phase = .needsVerification(post)
      } else if failure.dispatched, receipt?.post != nil {
        phase = .needsVerification(PostIdentity(postID: receipt?.post?.postID ?? ""))
      } else if failure.dispatched {
        phase = .failed(failure.stage == .verifying ? .verifying : .publishing)
      } else {
        phase =
          (Task.isCancelled || failure.cause == .cancelled)
            && failure.stage != .publishing && failure.stage != .verifying
          ? .cancelled : .failed(failure.stage)
      }
      finish(
        draft.id, attempt: attempt,
        phase: phase,
        draft: failure.draft, publicationAttempt: receipt?.attempt, failureCause: failure.cause,
        refusalCodes: failure.refusalCodes, dispatched: failure.dispatched,
        failedAttachmentID: failure.attachmentID)
    } catch is CancellationError {
      finish(draft.id, attempt: attempt, phase: .cancelled, failureCause: .cancelled)
    } catch {
      finish(
        draft.id, attempt: attempt, phase: .failed(.preparing),
        failureCause: PublishFailure.classify(error))
    }
  }

  private func record(_ progress: PublishProgress, id: UUID, attempt: UUID) throws {
    try Task.checkCancellation()
    guard let job = jobs[id], job.snapshot.attempt == attempt,
      job.snapshot.phase.isRunning, !job.snapshot.stopping
    else { throw CancellationError() }
    let phase: PublishTaskPhase =
      switch progress.stage {
      case .preparing: .preparing
      case .uploading: .uploading
      case .metadata: .metadata
      case .publishing: .publishing
      case .verifying: .verifying
      }
    let completed = progress.draft.allAttachments.filter { $0.upload != nil }.count
    guard Self.order(phase) >= Self.order(job.snapshot.phase) else { return }
    if progress.upload != nil {
      guard progress.draft.revision == job.snapshot.draft.revision,
        completed == job.snapshot.completedAttachments,
        progress.attachmentID == nil || job.snapshot.activeAttachmentID == nil
          || progress.attachmentID == job.snapshot.activeAttachmentID
      else { return }
      if let next = progress.upload, !next.follows(job.snapshot.upload) { return }
    }
    if let revision = progress.draft.revision { jobs[id]?.revisions.insert(revision) }
    let activeAttachmentID: UUID? =
      switch phase {
      case .preparing, .uploading, .metadata: progress.attachmentID
      default: nil
      }
    jobs[id]?.snapshot = PublishTaskSnapshot(
      attempt: attempt,
      publicationAttempt: progress.publicationAttempt ?? job.snapshot.publicationAttempt,
      owner: job.snapshot.owner, draft: progress.draft, phase: phase,
      completedAttachments: completed, totalAttachments: progress.draft.allAttachments.count,
      upload: progress.upload, stopping: false,
      requiresMediaConfirmation: job.snapshot.requiresMediaConfirmation,
      requiresCommunityConfirmation: job.snapshot.requiresCommunityConfirmation,
      activeAttachmentID: activeAttachmentID, failedAttachmentID: nil)
    changed()
  }

  private static func order(_ phase: PublishTaskPhase) -> Int {
    switch phase {
    case .preparing: 0
    case .uploading: 1
    case .metadata: 2
    case .publishing: 3
    case .verifying: 4
    default: 5
    }
  }

  private func finish(
    _ id: UUID, attempt: UUID, phase: PublishTaskPhase, draft: Draft? = nil,
    publicationAttempt: UUID? = nil, failureCause: FailureCategory? = nil,
    refusalCodes: [Int] = [], dispatched: Bool = false, failedAttachmentID: UUID? = nil
  ) {
    guard let job = jobs[id], job.snapshot.attempt == attempt else { return }
    if let failureCause {
      let stage: DiagnosticStage? =
        if case .failed(let stage) = phase {
          stage.diagnosticStage
        } else { nil }
      Diagnostics(category: .persistence).record(
        .publicationFailed, cause: failureCause, stage: stage)
    }
    if let revision = draft?.revision { jobs[id]?.revisions.insert(revision) }
    replace(
      job.snapshot, phase: phase, draft: draft, publicationAttempt: publicationAttempt,
      failureCause: failureCause, refusalCodes: refusalCodes, dispatched: dispatched,
      failedAttachmentID: failedAttachmentID)
    jobs[id]?.task = nil
  }

  private func updateJobSnapshot(
    _ old: PublishTaskSnapshot, phase: PublishTaskPhase, draft: Draft? = nil,
    stopping: Bool = false,
    publicationAttempt: UUID? = nil, failureCause: FailureCategory? = nil,
    refusalCodes: [Int]? = nil, dispatched: Bool? = nil,
    failedAttachmentID: UUID? = nil
  ) {
    let saved = draft ?? old.draft
    let activeAttachmentID = phase.isRunning ? old.activeAttachmentID : nil
    let retainedUpload = phase.isRunning ? old.upload : nil
    jobs[old.id]?.snapshot = PublishTaskSnapshot(
      attempt: old.attempt, publicationAttempt: publicationAttempt ?? old.publicationAttempt,
      owner: old.owner, draft: saved, phase: phase,
      completedAttachments: saved.allAttachments.filter { $0.upload != nil }.count,
      totalAttachments: saved.allAttachments.count, upload: retainedUpload, stopping: stopping,
      requiresMediaConfirmation: old.requiresMediaConfirmation,
      requiresCommunityConfirmation: old.requiresCommunityConfirmation,
      failureCause: failureCause,
      refusalCodes: refusalCodes ?? old.refusalCodes, dispatched: dispatched ?? old.dispatched,
      activeAttachmentID: activeAttachmentID, failedAttachmentID: failedAttachmentID)
  }

  private func replace(
    _ old: PublishTaskSnapshot, phase: PublishTaskPhase, draft: Draft? = nil,
    stopping: Bool = false,
    publicationAttempt: UUID? = nil, failureCause: FailureCategory? = nil,
    refusalCodes: [Int]? = nil, dispatched: Bool? = nil,
    failedAttachmentID: UUID? = nil
  ) {
    updateJobSnapshot(
      old, phase: phase, draft: draft, stopping: stopping,
      publicationAttempt: publicationAttempt, failureCause: failureCause,
      refusalCodes: refusalCodes, dispatched: dispatched,
      failedAttachmentID: failedAttachmentID)
    changed()
  }

  private func changed() {
    for (owner, listener) in listeners.values { listener.yield(tasks(owner: owner)) }
  }

  /// `draft` must be the saved revision; the returned post replaces it.
  /// Reuses the normal create and CE-03 receipt. The outer saved-draft coordinator retains
  /// the local row until independent post verification and X-draft cleanup both finish.
  public func publishXDraft(
    _ draft: Draft, attempt: UUID, owner: AccountRef,
    onDispatched: @escaping @Sendable () -> Void,
    progress: (@Sendable (PublishProgress) async throws -> Void)? = nil
  ) async throws -> PostIdentity {
    guard sourceAttempts[draft.id] == nil, let receipt = draft.unsent, receipt.id == attempt,
      case .publishDraft = receipt.operation, !receipt.content.hasMedia,
      receipt.content.thread?.isEmpty == true
    else { throw PublishingError.unavailable }
    sourceAttempts[draft.id] = attempt
    sourceDispatch[draft.id] = onDispatched
    defer {
      sourceAttempts[draft.id] = nil
      sourceDispatch[draft.id] = nil
    }
    return try await publish(draft, owner: owner, progress: progress)
  }

  /// Saved-post transfer accepts text and plain PNG/JPEG photos. Polls, tags, descriptions,
  /// warnings, GIFs and source videos stay on this device and are never stripped.
  public func prepareForUnsent(_ draft: Draft, scheduled: Bool, owner: AccountRef) async throws
    -> Draft
  {
    guard UnsentEligibility.local(draft, scheduled: scheduled) == .supported,
      PostLength.remaining(draft.text) >= 0,
      !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !draft.attachments.isEmpty,
      draft.owner == owner.id, draft.revision != nil, !publishing.contains(draft.id),
      try await drafts.publication(for: draft.id, owner: owner) == nil
    else { throw PublishingError.unavailable }
    publishing.insert(draft.id)
    defer { publishing.remove(draft.id) }
    let directory = photoPreparationDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let current = try await invalidateChangedUploads(draft, owner: owner, threadRun: nil)
    for attachment in current.attachments where attachment.upload == nil {
      let file = try attachments.url(for: attachment, owner: owner.id)
      _ = try await prepareAttachment(
        attachment, file: file, directory: directory, current: current, original: draft)
    }
    let prepared = try await uploadAttachments(
      current, original: draft, directory: directory,
      owner: owner, threadRun: nil, progress: nil)
    await acknowledgeUploads(prepared, owner: owner)
    return prepared
  }

  public func publish(
    _ draft: Draft, owner: AccountRef,
    threadRun: ThreadRunGrant? = nil,
    progress: (@Sendable (PublishProgress) async throws -> Void)? = nil
  ) async throws -> PostIdentity {
    try await validateThreadDraft(draft, owner: owner, threadRun: threadRun)
    guard draft.owner == owner.id, draft.revision != nil, !publishing.contains(draft.id) else {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    if let source = draft.unsent, source.locksSending, sourceAttempts[draft.id] != source.id {
      throw PublishFailure(stage: .preparing, draft: draft, cause: .uncertain)
    }
    publishing.insert(draft.id)
    defer { publishing.remove(draft.id) }
    if let post = try await restorePublication(
      draft, owner: owner, threadRun: threadRun, progress: progress)
    {
      return post
    }
    if draft.target.communityDestination != nil, draft.attachments.isEmpty {
      return try await publishCommunity(draft, owner: owner, progress: progress)
    }
    if draft.poll?.isImagePoll == true {
      return try await publishChoiceImages(draft, owner: owner, progress: progress)
    }
    try await validateMediaDraft(draft, owner: owner, threadRun: threadRun)
    try Task.checkCancellation()
    try await progress?(PublishProgress(stage: .preparing, draft: draft))
    let pollCard = try await preparePoll(draft, owner: owner)
    var current = try await invalidateChangedUploads(draft, owner: owner, threadRun: threadRun)
    let preparation = photoPreparationDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: preparation) }
    current = try await uploadSourceGif(current, owner: owner, progress: progress)
    current = try await uploadAttachments(
      current, original: draft, directory: preparation, owner: owner, threadRun: threadRun,
      progress: progress)
    await acknowledgeUploads(current, owner: owner)
    current = try await writeAttachmentMetadata(
      current, owner: owner, threadRun: threadRun, progress: progress)
    return try await publishPreparedDraft(
      current, owner: owner, threadRun: threadRun, pollCard: pollCard, progress: progress)
  }
}

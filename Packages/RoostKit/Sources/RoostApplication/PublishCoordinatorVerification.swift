import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform

nonisolated enum PublicationVerification: Sendable, Equatable { case community, media }

actor VerifiedPublicationClaim {
  let drafts: DraftStore
  let draft: Draft
  let owner: AccountRef
  let progress: (@Sendable (PublishProgress) async throws -> Void)?
  let verification: PublicationVerification
  let threads: ThreadDraftStore?
  let threadRun: ThreadRunGrant?
  private(set) var receipt: DraftPublicationReceipt?
  /// The plain claim the shared failure classification reads: the receipt and the transport
  /// callback, nothing inferred.
  let publication = PublicationClaim()

  init(
    drafts: DraftStore, draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?,
    verification: PublicationVerification, threads: ThreadDraftStore? = nil,
    threadRun: ThreadRunGrant? = nil
  ) {
    self.drafts = drafts
    self.draft = draft
    self.owner = owner
    self.progress = progress
    self.verification = verification
    self.threads = threads
    self.threadRun = threadRun
  }

  func begin() async throws {
    guard receipt == nil else { throw DraftPublicationError.uncertain }
    try Task.checkCancellation()
    try await progress?(PublishProgress(stage: .publishing, draft: draft))
    let claimed: DraftPublicationReceipt
    if let threadRun {
      guard verification == .media, let threads,
        try await threads.prepareNext(threadRun, owner: owner) == draft
      else { throw DraftError.changed }
      claimed = try await threads.beginPublication(
        draft, grant: threadRun, owner: owner, requiresMediaVerification: true)
    } else {
      claimed = try await drafts.beginPublication(
        draft, owner: owner, requiresMediaVerification: verification == .media,
        requiresCommunityVerification: verification == .community)
    }
    receipt = claimed
    publication.set(claimed)
    guard claimed.post == nil,
      verification == .media
        ? claimed.mediaVerification == .pending : claimed.communityVerification == .pending
    else {
      throw DraftPublicationError.unconfirmed
    }
    try await progress?(
      PublishProgress(stage: .publishing, draft: draft, publicationAttempt: claimed.attempt))
  }

  nonisolated func markDispatched() { publication.dispatched() }
}

extension PublishCoordinator {
  /// Cleanup failure never turns a confirmed remote post into a retryable create.
  func cleanupConfirmedPublication(_ receipt: DraftPublicationReceipt, owner: AccountRef) async {
    do {
      if try await drafts.unsentPublication(for: receipt.draftID, owner: owner) != nil { return }
      let removed = try await drafts.completePublication(receipt, owner: owner)
      for file in removed where !file.isRemote {
        try? attachments.remove(file, owner: owner.id)
      }
    } catch {
      Diagnostics(category: .persistence).record(
        .publicationCleanupFailed, cause: PublishFailure.classify(error))
    }
  }

  func acknowledgedReceipt(_ draft: Draft, owner: AccountRef) async throws
    -> DraftPublicationReceipt
  {
    do {
      guard let receipt = try await drafts.publication(for: draft.id, owner: owner) else {
        throw DraftPublicationError.unconfirmed
      }
      return receipt
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: PublishFailure.classify(error), dispatched: true)
    }
  }

  func acknowledgeUploads(_ current: Draft, owner: AccountRef) async {
    let purpose = UploadPurpose.post
    for attachment in current.attachments {
      guard let uploaded = attachment.upload else { continue }
      do {
        try await uploader(for: attachment).acknowledge(
          UploadResult(
            task: attachment.id, owner: owner, purpose: purpose, mediaID: uploaded.mediaID,
            byteCount: uploaded.byteCount, sha256: uploaded.sha256, category: uploaded.category))
      } catch {
        Diagnostics(category: .persistence).record(
          .uploadReceiptCleanupFailed, cause: PublishFailure.classify(error))
      }
    }
  }

  /// CreateTweet returned the post. That acknowledgement confirms a mixed-media, community,
  /// tagged-photo, GIF, or source-video post; the pending marks close without reading it back.
  func confirmAcknowledgedPublication(
    _ receipt: DraftPublicationReceipt, draft: Draft, owner: AccountRef
  ) async throws -> PostIdentity {
    do {
      guard let post = receipt.post else { throw DraftPublicationError.unconfirmed }
      if receipt.mediaVerification == .pending {
        try await drafts.confirmMediaVerification(receipt, owner: owner)
      }
      if receipt.communityVerification == .pending {
        try await drafts.confirmCommunityVerification(receipt, owner: owner)
      }
      await cleanupConfirmedPublication(receipt, owner: owner)
      return post
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: PublishFailure.classify(error), dispatched: true)
    }
  }
}

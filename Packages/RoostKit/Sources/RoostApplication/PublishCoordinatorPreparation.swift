import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostText

extension PublishCoordinator {
  func validateThreadDraft(_ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?)
    async throws
  {
    if let threadID = draft.threadID {
      guard let threadRun, threadRun.groupID == threadID, let threadDrafts,
        publisher.capabilities.contains(.threadItem), draft.poll == nil,
        try await threadDrafts.prepareNext(threadRun, owner: owner) == draft
      else { throw PublishFailure(stage: .preparing, draft: draft) }
      // Only the first item's creation carried a reply audience or declaration in the
      // observation; a later item with choices is refused before any upload or claim.
      if !draft.options.isDefault {
        let group = try await threadDrafts.read(threadID, owner: owner)
        guard group.confirmed.isEmpty else {
          throw PublishFailure(stage: .preparing, draft: draft)
        }
      }
    } else if threadRun != nil {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    // A community post or a poll was not observed with these options.
    guard draft.target.communityDestination == nil || draft.options.isDefault,
      draft.poll == nil || draft.options.isDefault
    else { throw PublishFailure(stage: .preparing, draft: draft) }
  }

  func restorePublication(
    _ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity? {
    if let receipt = try await drafts.publication(for: draft.id, owner: owner) {
      guard let post = receipt.post else {
        throw PublishFailure(stage: .publishing, draft: draft)
      }
      if receipt.mediaVerification == .pending, threadRun != nil { return post }
      if receipt.communityVerification == .pending || receipt.mediaVerification == .pending {
        return try await confirmAcknowledgedPublication(receipt, draft: draft, owner: owner)
      }
      if threadRun == nil { await cleanupConfirmedPublication(receipt, owner: owner) }
      return post
    }
    return nil
  }

  func validateMediaDraft(_ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?)
    async throws
  {
    var current = draft
    let policy = threadRun == nil ? mediaPolicy : threadMediaPolicy
    let plan = PublicationPlan.evaluate(
      draft: current, isThreadItem: threadRun != nil,
      allowsThreadRootOptions: threadRun != nil,
      mediaPolicy: policy,
      hasAnimatedUploader: animatedUploader != nil,
      hasVideoUploader: videoUploader != nil)
    let mixed = plan.isMixedMedia
    if plan.issues.contains(.mixedMediaWithOptions)
      || plan.issues.contains(.disallowedMediaPolicy)
    {
      throw PublishFailure(stage: .preparing, draft: current)
    }
    if mixed {
      guard !plan.issues.contains(.mixedMediaWithPoll),
        !plan.issues.contains(.videoUploaderUnavailable)
      else { throw PublishFailure(stage: .preparing, draft: current) }
      if current.target.communityDestination != nil {
        guard !plan.issues.contains(.communityRequiresText),
          !plan.issues.contains(.textTooLong)
        else { throw PublishFailure(stage: .preparing, draft: current) }
      }
      do {
        if let threadRun {
          guard publisher.capabilities.contains(.mixedMediaThreadItem) else {
            throw PublishingError.unavailable
          }
          let parent = try await threadMediaParent(threadRun, owner: owner)
          try await publisher.validate(
            .mixedMediaThreadItem(
              target: current.target, parent: parent, mediaCount: current.attachments.count),
            owner: owner)
        } else if let target = current.target.communityDestination {
          guard publisher.communityMediaPublishingAvailable else {
            throw CommunityPostingError.unavailable
          }
          try await publisher.validate(
            .communityMedia(target: target, mediaCount: current.attachments.count),
            owner: owner)
        } else {
          guard publisher.capabilities.contains(.mixedMedia) else {
            throw PublishingError.unavailable
          }
          try await publisher.validate(
            .mixedMedia(target: current.target, mediaCount: current.attachments.count),
            owner: owner)
        }
      } catch {
        throw PublishFailure(
          stage: .preparing, draft: current, cause: PublishFailure.classify(error))
      }
    }
    // The new intents have one reviewed shape each: a new post, no poll, no mixture, and a
    // capability that was actually registered. Every check happens before the first write.
    if current.hasUnsupportedMediaIntents || current.creationIntent != .plain {
      guard !plan.issues.contains(.invalidNonPlainIntent) else {
        throw PublishFailure(stage: .preparing, draft: current, cause: .invalidInput)
      }
      if current.creationIntent == .remoteGif {
        guard !plan.issues.contains(.invalidRemoteGif),
          let gif = current.remoteGif?.remoteGif
        else { throw PublishFailure(stage: .preparing, draft: current, cause: .invalidInput) }
        guard sourceGifs != nil, metadata != nil, publisher.capabilities.contains(.intent) else {
          throw PublishFailure(stage: .preparing, draft: current, cause: .unavailable)
        }
        do {
          try await publisher.validate(
            .intent(
              .remoteGif, target: current.target,
              mediaCount: current.attachments.count, videoSource: nil),
            owner: owner)
          try await publisher.validate(
            .intentTargets(
              .remoteGif, target: current.target, attachments: current.attachments,
              videoSource: nil),
            owner: owner)
          try await sourceGifs?.validateSourceGif(owner: owner)
          if let upload = current.attachments.first?.upload,
            upload.gifOrigin?.assetID != gif.assetID
          {
            current.attachments[0].upload = nil
          }
        } catch {
          throw PublishFailure(
            stage: .preparing, draft: current, cause: PublishFailure.classify(error))
        }
      } else if publisher.capabilities.contains(.intent) {
        do {
          try await publisher.validate(
            .intent(
              current.creationIntent, target: current.target,
              mediaCount: current.attachments.count, videoSource: current.videoSource),
            owner: owner)
          try await publisher.validate(
            .intentTargets(
              current.creationIntent, target: current.target,
              attachments: current.attachments, videoSource: current.videoSource),
            owner: owner)
        } catch {
          throw PublishFailure(
            stage: .preparing, draft: current, cause: PublishFailure.classify(error))
        }
      } else {
        throw PublishFailure(stage: .preparing, draft: current, cause: .unavailable)
      }
    }
    if plan.issues.contains(.unsupportedLocalGifShape)
      || plan.issues.contains(.gifUploaderUnavailable)
    {
      throw PublishFailure(stage: .preparing, draft: current)
    }
    if plan.issues.contains(.unsupportedVideoShape)
      || plan.issues.contains(.videoUploaderUnavailable)
    {
      throw PublishFailure(stage: .preparing, draft: current)
    }
  }

  func invalidateChangedUploads(
    _ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?
  ) async throws -> Draft {
    let purpose = UploadPurpose.post
    var current = draft
    for index in current.attachments.indices {
      let attachment = current.attachments[index]
      let description = PhotoAltText.normalized(attachment.altText)
      if description != nil, !attachment.isRemote {
        guard PhotoAltText.supports(attachment.contentType),
          PhotoAltText.remaining(description) >= 0, metadata != nil
        else { throw PublishFailure(stage: .preparing, draft: current) }
      }
      if attachment.isRemote, description != nil {
        guard PhotoAltText.remaining(description) >= 0, metadata != nil else {
          throw PublishFailure(stage: .preparing, draft: current)
        }
      }
      let staleReceipt: Bool
      if attachment.isRemote {
        let originChanged = uploadedGifOrigin(attachment) != attachment.remoteGif?.assetID
        let upload = attachment.upload
        staleReceipt =
          originChanged
          || (upload?.category != nil && upload?.category != category(attachment, purpose))
      } else if let upload = attachment.upload {
        staleReceipt =
          upload.altText?.text != description
          || (upload.warning?.warnings ?? []) != attachment.sensitiveWarnings
          || (upload.category != nil && upload.category != category(attachment, purpose))
      } else {
        staleReceipt = false
      }
      if attachment.upload != nil, staleReceipt {
        do { try await uploader(for: attachment).discard(task: attachment.id, owner: owner) } catch
        {
          throw PublishFailure(
            stage: .preparing, draft: draft, cause: PublishFailure.classify(error))
        }
        current.attachments[index].upload = nil
      }
    }
    if current != draft {
      do { current = try await saveForPublish(current, owner: owner, threadRun: threadRun) } catch {
        throw PublishFailure(stage: .preparing, draft: draft, cause: PublishFailure.classify(error))
      }
    }
    return current
  }

  func preparePoll(_ draft: Draft, owner: AccountRef) async throws -> CreatedPollCard? {
    guard let poll = draft.poll else { return nil }
    let input = PollCardInput(
      labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes)
    guard draft.target == .newPost, draft.attachments.isEmpty, input.isSupported,
      Set(poll.choices.map(\.id)).count == poll.choices.count,
      !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(draft.text) >= 0,
      let pollCards, publisher.capabilities.contains(.poll)
    else { throw PublishFailure(stage: .preparing, draft: draft) }
    do {
      guard try await drafts.draft(draft.id, owner: owner) == draft else {
        throw DraftError.changed
      }
      try await publisher.validate(.poll, owner: owner)
      try Task.checkCancellation()
      let card = try await pollCards.creator.createCard(input, owner: owner)
      try Task.checkCancellation()
      guard card.owner == owner, card.input == input else { throw PublishingError.unavailable }
      return card
    } catch {
      throw PublishFailure(stage: .preparing, draft: draft, cause: PublishFailure.classify(error))
    }
  }

  func saveForPublish(_ draft: Draft, owner: AccountRef, threadRun: ThreadRunGrant?)
    async throws -> Draft
  {
    if let threadRun, let threadDrafts {
      return try await threadDrafts.saveItem(draft, grant: threadRun, owner: owner)
    }
    return try await drafts.save(draft, owner: owner)
  }
}

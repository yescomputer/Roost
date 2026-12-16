import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostPlatform
import RoostText

extension PublishCoordinator {
  func publishPreparedDraft(
    _ current: Draft, owner: AccountRef, threadRun: ThreadRunGrant?, pollCard: CreatedPollCard?,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    let mixed = PostMediaComposition.classify(current.attachments) == .photoVideo
    if current.creationIntent != .plain, threadRun == nil {
      return try await publishIntent(current, owner: owner, progress: progress)
    }
    let mediaIDs = current.attachments.compactMap(\.upload?.mediaID)
    if mixed, let threadRun {
      return try await publishThreadMixed(
        current, grant: threadRun, owner: owner, progress: progress)
    }
    if mixed, current.target.communityDestination != nil {
      return try await publishCommunity(current, owner: owner, progress: progress)
    }
    if mixed, current.target != .newPost {
      return try await publishTargetedMixed(current, owner: owner, progress: progress)
    }
    let post: PostIdentity
    let claim = PublicationClaim()
    try Task.checkCancellation()
    let receipt: DraftPublicationReceipt
    do {
      if let threadRun, let threadDrafts {
        receipt = try await threadDrafts.beginPublication(current, grant: threadRun, owner: owner)
      } else {
        receipt = try await drafts.beginPublication(
          current, owner: owner, requiresMediaVerification: mixed,
          unsentAttempt: sourceAttempts[current.id])
      }
    } catch DraftPublicationError.uncertain {
      throw PublishFailure(stage: .publishing, draft: current, cause: .uncertain, dispatched: true)
    } catch {
      throw PublishFailure(stage: .preparing, draft: current, cause: PublishFailure.classify(error))
    }
    claim.set(receipt)
    if let post = receipt.post {
      if receipt.mediaVerification == .pending {
        return try await confirmAcknowledgedPublication(receipt, draft: current, owner: owner)
      }
      if threadRun == nil { await cleanupConfirmedPublication(receipt, owner: owner) }
      return post
    }
    do {
      try await progress?(
        PublishProgress(stage: .publishing, draft: current, publicationAttempt: receipt.attempt))
      try Task.checkCancellation()
      let request: PostCreation
      let sourceNotification: (@Sendable () -> Void)?
      if mixed, let media = MixedMediaIntent.evidence(current) {
        request = .mixedMedia(text: current.text, target: current.target, media: media)
        sourceNotification = nil
      } else if mixed {
        throw PublishingError.unavailable
      } else if threadRun != nil {
        request = .threadItem(
          text: current.text, target: current.target, mediaIDs: mediaIDs, options: current.options)
        sourceNotification = nil
      } else if let pollCard {
        request = .poll(text: current.text, card: pollCard)
        sourceNotification = nil
      } else {
        guard current.poll == nil else { throw PublishingError.unavailable }
        sourceNotification = sourceDispatch[current.id]
        request = .standard(
          text: current.text, target: current.target, mediaIDs: mediaIDs, options: current.options)
      }
      post = try await publisher.create(
        request, owner: owner, beforeSend: {},
        onDispatched: {
          claim.dispatched()
          sourceNotification?()
        })
    } catch {
      throw await createFailure(
        error, draft: current, claim: claim, owner: owner, threadRun: threadRun)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: PublishFailure.classify(error), dispatched: true)
    }
    if Task.isCancelled {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: .cancelled, dispatched: true)
    }
    if mixed {
      let acknowledged = try await acknowledgedReceipt(current, owner: owner)
      return try await confirmAcknowledgedPublication(acknowledged, draft: current, owner: owner)
    }
    if threadRun == nil { await cleanupConfirmedPublication(receipt, owner: owner) }
    return post
  }

  /// A tagged photo, a GIF chosen in X's picker or another post's video: one create through
  /// its reviewed profile, confirmed by the post X returns.
  func publishIntent(
    _ current: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    let intent = current.creationIntent
    guard publisher.capabilities.contains(.intent), let evidence = IntentPostIntent.media(current),
      current.threadID == nil, current.poll == nil
    else { throw PublishFailure(stage: .preparing, draft: current) }
    do {
      try await publisher.validate(
        .intent(
          intent, target: current.target, mediaCount: current.attachments.count,
          videoSource: current.videoSource),
        owner: owner)
    } catch {
      throw PublishFailure(
        stage: .preparing, draft: current, cause: PublishFailure.classify(error),
        dispatched: false)
    }
    try Task.checkCancellation()
    let claim = PublicationClaim()
    let receipt = try await beginIntentPublication(current, owner: owner)
    claim.set(receipt)
    let post: PostIdentity
    do {
      try await progress?(
        PublishProgress(stage: .publishing, draft: current, publicationAttempt: receipt.attempt))
      post = try await publisher.create(
        .intent(
          intent, text: current.text, target: current.target, media: evidence,
          videoSource: current.videoSource),
        owner: owner, beforeSend: {}, onDispatched: { claim.dispatched() })
    } catch {
      throw await createFailure(error, draft: current, claim: claim, owner: owner)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: PublishFailure.classify(error), dispatched: true)
    }
    if Task.isCancelled {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: .cancelled, dispatched: true)
    }
    let acknowledged = try await acknowledgedReceipt(current, owner: owner)
    return try await confirmAcknowledgedPublication(acknowledged, draft: current, owner: owner)
  }

  static func persistAcknowledgement(
    _ receipt: DraftPublicationReceipt, post: PostIdentity, owner: AccountRef, drafts: DraftStore
  ) async throws {
    let result = await Task.detached {
      do {
        try await drafts.confirmPublication(receipt, post: post, owner: owner)
        return true
      } catch {
        return false
      }
    }.value
    guard result else { throw DraftPublicationError.unconfirmed }
  }

  func createFailure(
    _ error: any Error, draft: Draft, claim: PublicationClaim, owner: AccountRef,
    threadRun: ThreadRunGrant? = nil
  ) async -> PublishFailure {
    let dispatched = claim.wasDispatched
    guard dispatched else {
      let released = await releasedClaim(
        draft: draft, claim: claim, owner: owner, threadRun: threadRun)
      return PublishFailure(
        stage: .preparing, draft: released.draft,
        cause: released.failed ? .storage : PublishFailure.classifyBeforeDispatch(error),
        dispatched: false)
    }
    let limited = PublicationOutcome.isPostingLimit(error)
    let codes = PublicationOutcome.serviceCodes(error)
    let mayHoldAPost = PublicationOutcome.answerMayHoldAPost(error) || claim.receipt?.post != nil
    guard !codes.isEmpty, !mayHoldAPost else {
      return PublishFailure(
        stage: .publishing, draft: draft,
        cause: limited ? .rateLimited : PublishFailure.classify(error), dispatched: true)
    }
    let released = await releasedClaim(
      draft: draft, claim: claim, owner: owner, threadRun: threadRun)
    return PublishFailure(
      stage: .publishing, draft: released.draft, cause: limited ? .rateLimited : .serviceRejection,
      refusalCodes: codes, dispatched: true)
  }

  func releasedClaim(
    draft: Draft, claim: PublicationClaim, owner: AccountRef, threadRun: ThreadRunGrant?
  ) async -> (draft: Draft, failed: Bool) {
    guard let receipt = claim.receipt, receipt.post == nil else { return (draft, false) }
    let threads = threadDrafts
    let released: Draft? = await Task.detached { [drafts] in
      do {
        if let threadRun, let threads {
          let group = try await threads.abandonPublication(
            draft.id, attempt: receipt.attempt, grant: threadRun, owner: owner)
          return group.items.first { $0.id == draft.id } ?? draft
        }
        return try await drafts.abandonPublication(
          draft.id, attempt: receipt.attempt, owner: owner)
      } catch {
        return nil
      }
    }.value
    guard let released else {
      Diagnostics(category: .persistence).record(.publicationCleanupFailed, cause: .storage)
      return (draft, true)
    }
    return (released, false)
  }

  func beginIntentPublication(
    _ current: Draft, owner: AccountRef
  ) async throws -> DraftPublicationReceipt {
    do {
      return try await drafts.beginPublication(
        current, owner: owner, requiresMediaVerification: true)
    } catch DraftPublicationError.uncertain {
      throw PublishFailure(stage: .publishing, draft: current, cause: .uncertain, dispatched: true)
    } catch {
      throw PublishFailure(stage: .preparing, draft: current, cause: PublishFailure.classify(error))
    }
  }

  func threadMediaParent(_ grant: ThreadRunGrant, owner: AccountRef) async throws
    -> ThreadMediaParent?
  {
    guard let threadDrafts else { throw PublishingError.unavailable }
    let group = try await threadDrafts.read(grant.groupID, owner: owner)
    guard let previous = group.confirmed.last else { return nil }
    return try ThreadMediaParent(
      confirmation: previous, draft: group.items[group.confirmed.count - 1])
  }

  func publishThreadMixed(
    _ draft: Draft, grant: ThreadRunGrant, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    guard publisher.capabilities.contains(.mixedMediaThreadItem), let threadDrafts,
      let media = ThreadMediaIntent.evidence(draft),
      try await threadDrafts.prepareNext(grant, owner: owner) == draft
    else { throw PublishFailure(stage: .preparing, draft: draft) }
    let parent = try await threadMediaParent(grant, owner: owner)
    let claim = VerifiedPublicationClaim(
      drafts: drafts, draft: draft, owner: owner, progress: progress, verification: .media,
      threads: threadDrafts, threadRun: grant)
    let post: PostIdentity
    do {
      try await progress?(PublishProgress(stage: .publishing, draft: draft))
      try Task.checkCancellation()
      post = try await publisher.create(
        .mixedMediaThreadItem(text: draft.text, target: draft.target, parent: parent, media: media),
        owner: owner,
        beforeSend: { try await claim.begin() },
        onDispatched: { claim.markDispatched() })
    } catch {
      throw await createFailure(
        error, draft: draft, claim: claim.publication, owner: owner, threadRun: grant)
    }
    guard let receipt = await claim.receipt else {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: PublishFailure.classify(error), dispatched: true)
    }
    if Task.isCancelled {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: .cancelled, dispatched: true)
    }
    return post
  }

  func publishTargetedMixed(
    _ draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    guard publisher.capabilities.contains(.mixedMedia),
      let media = MixedMediaIntent.evidence(draft),
      try await drafts.draft(draft.id, owner: owner) == draft
    else { throw PublishFailure(stage: .preparing, draft: draft) }
    let claim = VerifiedPublicationClaim(
      drafts: drafts, draft: draft, owner: owner, progress: progress, verification: .media)
    let post: PostIdentity
    do {
      try await progress?(PublishProgress(stage: .publishing, draft: draft))
      try Task.checkCancellation()
      post = try await publisher.create(
        .mixedMedia(text: draft.text, target: draft.target, media: media),
        owner: owner,
        beforeSend: { try await claim.begin() },
        onDispatched: { claim.markDispatched() })
    } catch {
      throw await createFailure(error, draft: draft, claim: claim.publication, owner: owner)
    }
    guard let receipt = await claim.receipt else {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: PublishFailure.classify(error), dispatched: true)
    }
    let acknowledged = try await acknowledgedReceipt(draft, owner: owner)
    return try await confirmAcknowledgedPublication(acknowledged, draft: draft, owner: owner)
  }

  func publishCommunity(
    _ draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    guard let target = draft.target.communityDestination, target.isValid,
      draft.threadID == nil, draft.poll == nil,
      !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(draft.text) >= 0,
      draft.attachments.isEmpty
        ? publisher.communityPublishingAvailable
        : (publisher.communityMediaPublishingAvailable
          && CommunityMediaIntent.evidence(draft) != nil),
      try await drafts.draft(draft.id, owner: owner) == draft
    else { throw PublishFailure(stage: .preparing, draft: draft) }
    let claim = VerifiedPublicationClaim(
      drafts: drafts, draft: draft, owner: owner, progress: progress, verification: .community)
    let post: PostIdentity
    do {
      try await progress?(PublishProgress(stage: .publishing, draft: draft))
      try Task.checkCancellation()
      let request: PostCreation
      if let media = CommunityMediaIntent.evidence(draft),
        publisher.communityMediaPublishingAvailable
      {
        request = .communityMedia(text: draft.text, target: target, media: media)
      } else {
        guard draft.attachments.isEmpty else { throw CommunityPostingError.unavailable }
        request = .community(text: draft.text, target: target)
      }
      post = try await publisher.create(
        request, owner: owner,
        beforeSend: { try await claim.begin() },
        onDispatched: { claim.markDispatched() })
    } catch {
      throw await createFailure(error, draft: draft, claim: claim.publication, owner: owner)
    }
    guard let receipt = await claim.receipt else {
      throw PublishFailure(stage: .preparing, draft: draft)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: draft, cause: PublishFailure.classify(error), dispatched: true)
    }
    let acknowledged = try await acknowledgedReceipt(draft, owner: owner)
    return try await confirmAcknowledgedPublication(acknowledged, draft: draft, owner: owner)
  }

  func publishChoiceImages(
    _ draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    let current = draft
    guard let poll = draft.poll, poll.isImagePoll, draft.target == .newPost,
      draft.attachments.isEmpty, poll.choices.allSatisfy({ $0.image != nil }),
      Set(poll.choices.map(\.id)).count == poll.choices.count,
      Set(draft.allAttachments.map(\.id)).count == poll.choices.count,
      PollCardInput(labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes)
        .isSupported,
      !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      PostLength.remaining(draft.text) >= 0,
      let uploader = choiceImageUploader,
      let cards = pollCards?.choiceImages,
      publisher.capabilities.contains(.choiceImagePoll)
    else { throw PublishFailure(stage: .preparing, draft: current) }
    let directory = photoPreparationDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let prepared = try await prepareChoiceImages(
      draft, poll: poll, cards: cards, directory: directory,
      owner: owner, progress: progress)
    var uploaded = current
    for (index, image) in prepared.enumerated() {
      uploaded = try await uploadChoiceImage(
        image, index: index, current: uploaded, original: draft, uploader: uploader, owner: owner,
        progress: progress)
    }
    return try await publishPreparedChoiceImages(
      uploaded, poll: poll, cards: cards, owner: owner, progress: progress)
  }

  func publishPreparedChoiceImages(
    _ current: Draft, poll: DraftPoll, cards: any ChoiceImagePollCardCreating,
    owner: AccountRef, progress: (@Sendable (PublishProgress) async throws -> Void)?
  ) async throws -> PostIdentity {
    let input = PollCardInput(
      labels: poll.choices.map(\.label), durationMinutes: poll.durationMinutes,
      choiceImageMediaIDs: current.poll?.choices.compactMap { $0.image?.upload?.mediaID })
    guard input.isSupported else {
      throw PublishFailure(stage: .preparing, draft: current, cause: .invalidInput)
    }
    let receipt: DraftPublicationReceipt
    do {
      try Task.checkCancellation()
      try await progress?(PublishProgress(stage: .publishing, draft: current))
      receipt = try await drafts.beginPublication(current, owner: owner)
    } catch DraftPublicationError.uncertain {
      throw PublishFailure(stage: .publishing, draft: current, cause: .uncertain)
    } catch {
      throw PublishFailure(stage: .preparing, draft: current, cause: PublishFailure.classify(error))
    }
    if let post = receipt.post {
      await cleanupConfirmedPublication(receipt, owner: owner)
      return post
    }
    let cardClaim = PublicationClaim()
    let claim = PublicationClaim()
    claim.set(receipt)
    var cardConfirmed = false
    let post: PostIdentity
    do {
      try await progress?(
        PublishProgress(stage: .publishing, draft: current, publicationAttempt: receipt.attempt))
      try Task.checkCancellation()
      let card: CreatedPollCard
      let savedCard = try await drafts.preparedPollCard(for: current.id, owner: owner)
      if let savedCard, savedCard.matches(input, owner: owner) {
        card = CreatedPollCard(
          creation: PollCardCreation(cardURI: savedCard.cardURI), input: input, owner: owner)
        cardConfirmed = true
      } else {
        let created = try await cards.createCard(
          input, owner: owner, onDispatched: { cardClaim.dispatched() })
        cardConfirmed = true
        guard created.owner == owner, created.input == input else {
          throw PublishingError.unavailable
        }
        let preparedCard = PreparedPollCard(
          owner: owner, labels: input.labels, durationMinutes: input.durationMinutes,
          choiceImageMediaIDs: input.choiceImageMediaIDs, cardURI: created.cardURI)
        // Persist the confirmed card identity in an uncancelled transaction (mirroring
        // `persistAcknowledgement`) so cancellation right as `createCard` returns still retains
        // the reusable card URI. If the user removed or altered the poll while creating the card,
        // `savePreparedPollCard` rejects with `DraftError.changed` without attaching an orphan.
        let saveOutcome = await Task.detached { [drafts] () -> Result<Void, any Error> in
          do {
            try await drafts.savePreparedPollCard(preparedCard, for: current.id, owner: owner)
            return .success(())
          } catch {
            return .failure(error)
          }
        }.value
        switch saveOutcome {
        case .success:
          break
        case .failure(let saveError):
          if case DraftError.changed = saveError {
            throw saveError
          }
          // Storage failure while persisting a newly created remote card: preserve uncertain
          // barrier so the caller does not silently create a duplicate remote card.
          cardConfirmed = false
          throw saveError
        }
        card = created
      }
      try Task.checkCancellation()
      guard try await drafts.draft(current.id, owner: owner) == current else {
        throw DraftError.changed
      }
      post = try await publisher.create(
        .choiceImagePoll(text: current.text, card: card),
        owner: owner, beforeSend: {}, onDispatched: { claim.dispatched() })
    } catch {
      // An uncertain card creation (dispatched without a confirmed response) preserves the
      // durable publication barrier. Once card creation returned a confirmed unpublished card,
      // any pre-post failure (validation mismatch, cancellation, or draft edit) occurred before
      // CreateTweet dispatched, so the unsent publication claim is released.
      if !cardConfirmed && cardClaim.wasDispatched {
        claim.dispatched()
      }
      throw await createFailure(error, draft: current, claim: claim, owner: owner)
    }
    do {
      try await Self.persistAcknowledgement(receipt, post: post, owner: owner, drafts: drafts)
    } catch {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: PublishFailure.classify(error), dispatched: true)
    }
    if Task.isCancelled {
      throw PublishFailure(
        stage: .verifying, draft: current, cause: .cancelled, dispatched: true)
    }
    await cleanupConfirmedPublication(receipt, owner: owner)
    return post
  }
}

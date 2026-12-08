import Foundation
public import RoostDomain
public import RoostIdentity
import RoostPersistence
import RoostPlatform
import Synchronization

extension UnsentCoordinator {
  public static func localDraft(for source: UnsentPost, owner: AccountRef) throws -> Draft {
    guard source.kind == .draft, source.authorID == owner.id.userID,
      UnsentEligibility.content(source.content, scheduled: false) == .supported,
      !source.content.hasMedia, source.content.thread?.isEmpty == true
    else { throw UnsentError.unavailable }
    let target: DraftTarget
    if let reply = source.content.replyTo {
      target = .reply(PostIdentity(postID: reply))
    } else if let quote = source.content.quoteURL, let url = URL(string: quote),
      let id = url.path.split(separator: "/").last
    {
      target = .quote(PostIdentity(postID: String(id)))
    } else {
      target = .newPost
    }
    return Draft(
      owner: owner.id, target: target, text: source.content.text ?? "",
      options: DraftPostOptions(
        madeWithAI: source.content.madeWithAI, paidPartnership: source.content.paidPartnership))
  }
  public func publish(
    _ source: UnsentPost, draft: Draft, owner: AccountRef,
    progress: (@Sendable (PublishProgress) async throws -> Void)? = nil
  ) async throws
    -> UnsentTaskSnapshot
  {
    guard let publisher, verifier != nil else { throw UnsentError.unavailable }
    let intent = try Self.localDraft(for: source, owner: owner)
    guard intent.text == draft.text, intent.target == draft.target, intent.options == draft.options,
      draft.attachments.isEmpty, draft.poll == nil, draft.videoSource == nil
    else { throw UnsentError.unavailable }
    let current = try await currentDraft(draft.id, owner: owner)
    if current.unsent?.locksSending == true {
      return try await reconcilePublication(current, owner: owner)
    }
    let receipt = UnsentPublication(
      owner: owner, draftID: draft.id, operation: .publishDraft(source.id),
      content: source.content, baselineIDs: nil, auxiliary: true, targets: [source])
    let saved = try await journal.begin(receipt, draft: current, owner: owner)
    let dispatched = Mutex(false)
    let publicationAttempt = Mutex<UUID?>(nil)
    let post: PostIdentity
    do {
      post = try await publisher.publishXDraft(
        saved, attempt: receipt.id, owner: owner,
        onDispatched: { dispatched.withLock { $0 = true } },
        progress: { step in
          if step.stage == .publishing, let attempt = step.publicationAttempt {
            publicationAttempt.withLock { $0 = attempt }
          }
          try await progress?(step)
        })
    } catch {
      let sent = dispatched.withLock { $0 }
      let latest: Draft
      do { latest = try await currentDraft(draft.id, owner: owner) } catch { latest = saved }
      let codes = (error as? PublishFailure)?.refusalCodes ?? []
      if !sent || !codes.isEmpty {
        if let released = await release(
          latest, owner: owner, dispatched: sent,
          publicationAttempt: publicationAttempt.withLock { $0 })
        {
          return remember(
            UnsentTaskSnapshot(
              draft: released, receipt: released.unsent,
              outcome: sent
                ? .refused(codes) : .notSent(PublishFailure.classifyBeforeDispatch(error)),
              dispatched: sent), owner: owner)
        }
      }
      var pending = latest.unsent ?? receipt
      pending.phase = .unknown
      pending.dispatched = sent
      let updated: Draft
      do {
        updated = try await Task.detached { [journal] in
          try await journal.update(pending, owner: owner)
        }.value
      } catch { updated = latest }
      return remember(
        UnsentTaskSnapshot(
          draft: updated, receipt: updated.unsent, outcome: .unknown, dispatched: sent),
        owner: owner)
    }
    // CreateTweet returned the post; its identity confirms the publication. The source draft
    // is then deleted directly, confirmed by that deletion's own acknowledgement.
    var published = (try? await currentDraft(draft.id, owner: owner))?.unsent ?? receipt
    published.publishedPost = post
    published.dispatched = true
    published.phase = .published
    let recorded: Draft
    do { recorded = try await journal.update(published, owner: owner) } catch {
      return try await reconcilePublication(saved, owner: owner, cleanUp: true)
    }
    _ = try? await publisher.restore(recorded, owner: owner)
    return try await cleanPublishedDraft(recorded, owner: owner, allowWrite: true, known: true)
  }
  func reconcilePublication(_ draft: Draft, owner: AccountRef, cleanUp: Bool = false) async throws
    -> UnsentTaskSnapshot
  {
    var current = try await currentDraft(draft.id, owner: owner)
    guard var receipt = current.unsent, case .publishDraft = receipt.operation else {
      throw UnsentError.changed
    }
    if receipt.phase == .confirmed {
      _ = try? await publisher?.restore(current, owner: owner)
      return await cleanup(current, receipt: receipt, owner: owner)
    }
    if receipt.publishedPost == nil {
      guard let verifier else { throw UnsentError.unavailable }
      let publication = try await drafts.publication(for: draft.id, owner: owner)
      guard let post = publication?.post else {
        // An unknown CreateTweet has no list that proves absence. This only enables the
        // CE-03 explicit profile-checked acknowledgement; it does not release or resend.
        return remember(
          UnsentTaskSnapshot(draft: current, receipt: receipt, outcome: .noMatch, dispatched: true),
          owner: owner)
      }
      do {
        let detail = try await verifier.detail(post, owner: owner)
        let expectedQuote = receipt.content.quoteURL.flatMap(URL.init(string:))?.path.split(
          separator: "/"
        ).last.map { PostIdentity(postID: String($0)) }
        guard detail.post == post, detail.author.userID == owner.id.userID,
          detail.matches(text: receipt.content.text ?? "", mediaIDs: []),
          detail.parent == receipt.content.replyTo.map({ PostIdentity(postID: $0) }),
          expectedQuote.map({ detail.quoteEvidence == .value($0) })
            ?? (detail.quoteEvidence == .null),
          !receipt.content.madeWithAI && !receipt.content.paidPartnership
            || ContentDisclosure.resolved(detail.disclosure).map({
              $0.aiGeneratedMedia == receipt.content.madeWithAI
                && $0.paidPromotion == receipt.content.paidPartnership
            }) == true
        else { throw UnsentError.unconfirmed }
        receipt.publishedPost = post
        receipt.dispatched = true
        receipt.phase = .published
        current = try await journal.update(receipt, owner: owner)
      } catch {
        return remember(
          UnsentTaskSnapshot(
            draft: current, receipt: current.unsent, outcome: .unknown, dispatched: true),
          owner: owner)
      }
    }
    // Only the independently confirmed post enters publishing activity, before source cleanup
    // removes the local receipt. Unknown detail results cannot become a success record.
    _ = try? await publisher?.restore(current, owner: owner)
    return try await cleanPublishedDraft(current, owner: owner, allowWrite: cleanUp)
  }
  /// An explicit retry only touches the source X draft. The confirmed post is never recreated.
  public func retryPublishedDraftCleanup(_ draft: Draft, owner: AccountRef) async throws
    -> UnsentTaskSnapshot
  {
    try await cleanPublishedDraft(
      try await currentDraft(draft.id, owner: owner), owner: owner, allowWrite: true)
  }
  /// `known` is the source draft just published by this process: it is deleted without listing
  /// X's drafts first. A recovery after an unknown result reads the list once before deciding.
  private func cleanPublishedDraft(
    _ draft: Draft, owner: AccountRef, allowWrite: Bool, known: Bool = false
  ) async throws -> UnsentTaskSnapshot {
    guard var receipt = draft.unsent, let post = receipt.publishedPost,
      let sourceID = receipt.operation.targetIDs.first
    else { throw UnsentError.changed }
    let source: UnsentPost?
    if known {
      source = receipt.targets.first { $0.id == sourceID }
    } else {
      let before: [UnsentPost]
      do { before = try await service.list(.draft, owner: owner) } catch {
        return remember(
          UnsentTaskSnapshot(
            draft: draft, receipt: receipt, outcome: .publishedDraftRemains(post),
            dispatched: true,
            cleanupOutcome: .notSent(PublishFailure.classifyBeforeDispatch(error))), owner: owner)
      }
      if !before.contains(where: { $0.id == sourceID }) {
        receipt.phase = .confirmed
        let saved = try await journal.update(receipt, owner: owner)
        return await cleanup(saved, receipt: receipt, owner: owner)
      }
      source = before.first { $0.id == sourceID }
    }
    guard allowWrite, let source, source.content.matches(receipt.content) else {
      return remember(
        UnsentTaskSnapshot(
          draft: draft, receipt: receipt, outcome: .publishedDraftRemains(post), dispatched: true),
        owner: owner)
    }
    let dispatched = Mutex(false)
    let journal = self.journal
    var pending = receipt
    pending.cleanupAttempted = true
    let claimed = pending
    var acknowledged = false
    do {
      _ = try await service.write(
        .deletePublishedDraft(sourceID), content: receipt.content, expected: [source], owner: owner,
        beforeSend: { _ = try await journal.update(claimed, owner: owner) },
        onDispatched: { dispatched.withLock { $0 = true } })
      guard dispatched.withLock({ $0 }) else { throw UnsentError.unconfirmed }
      acknowledged = true
      pending.cleanupDispatched = true
      let acknowledgedCleanup = pending
      _ = try await Task.detached { try await journal.update(acknowledgedCleanup, owner: owner) }
        .value
      // `"Done"` confirms the source draft is gone.
      pending.phase = .confirmed
      let saved = try await journal.update(pending, owner: owner)
      return await cleanup(saved, receipt: pending, owner: owner)
    } catch {
      let sent = dispatched.withLock { $0 }
      let codes = sent && !acknowledged ? PublicationOutcome.serviceCodes(error) : []
      pending.cleanupDispatched = sent
      pending.cleanupRefusalCodes = codes
      let saved: Draft
      do {
        saved = try await Task.detached { try await journal.update(pending, owner: owner) }.value
      } catch { saved = draft }
      let failure: UnsentOutcome =
        !sent
        ? .notSent(PublishFailure.classifyBeforeDispatch(error))
        : (codes.isEmpty ? .unknown : .refused(codes))
      return remember(
        UnsentTaskSnapshot(
          draft: saved, receipt: saved.unsent,
          outcome: .publishedDraftRemains(post), dispatched: true, cleanupOutcome: failure),
        owner: owner)
    }
  }
}

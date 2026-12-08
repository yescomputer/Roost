import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct UnsentSourcePublishingTests {
  let source = UnsentPost(
    id: "SYNTHETIC-source", kind: .draft, content: .text("SYNTHETIC source text"),
    authorID: "100001")
  private func arrange(_ fault: UnsentFault = .none) async throws -> (
    UnsentTestSystem, UnsentCoordinator, Draft
  ) {
    let system = try await UnsentTestSystem.make(fault, rows: [.draft: [source]])
    let draft = try await system.drafts.save(
      UnsentCoordinator.localDraft(for: source, owner: system.owner), owner: system.owner)
    return (system, try system.sourceCoordinator(), draft)
  }
  @Test func sourcePublicationUsesNormalCreateThenSingularDeleteConfirmedByTheirAnswers()
    async throws
  {
    let (system, _, draft) = try await arrange()
    defer { system.close() }
    let publisher = try system.publisher()
    let tracked = UnsentCoordinator(
      service: system.live, drafts: system.drafts, journal: system.journal,
      publisher: publisher, verifier: LiveThreadPostVerifier(context: system.context),
      now: { UnsentTestSystem.now })
    let result = try await tracked.publish(source, draft: draft, owner: system.owner)
    #expect(
      result.outcome == .confirmed
        && result.receipt?.publishedPost == PostIdentity(postID: "SYNTHETIC-post"))
    let ops = await system.transport.requests.compactMap { $0.url?.lastPathComponent }
    // The create's post and the deletion's `"Done"` confirm each step; nothing is read back.
    let create = try #require(ops.firstIndex(of: "CreateTweet"))
    let delete = try #require(ops.firstIndex(of: "DeleteDraftTweet"))
    #expect(create < delete && !ops.contains("TweetDetail") && !ops.contains("FetchDraftTweets"))
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
    let activity = try #require(await publisher.tasks(owner: system.owner).first)
    #expect(activity.phase == .completed(PostIdentity(postID: "SYNTHETIC-post")))
    #expect(activity.owner == system.owner && activity.id == draft.id)
  }
  @Test(arguments: [UnsentFault.materialOffline, .headerOffline, .refusal, .timeout, .partialACK])
  func sourceCreateKeepsTheSameStageClassificationAndNeverDeletesBeforeConfirmation(
    _ fault: UnsentFault
  ) async throws {
    let (system, coordinator, draft) = try await arrange(fault)
    defer { system.close() }
    let result = try await coordinator.publish(source, draft: draft, owner: system.owner)
    let ops = await system.transport.requests.compactMap { $0.url?.lastPathComponent }
    #expect(!ops.contains("DeleteDraftTweet"))
    if fault == .materialOffline || fault == .headerOffline {
      #expect(!result.dispatched && result.draft.unsent?.locksSending != true)
    } else if fault == .refusal {
      #expect(
        result.dispatched && result.outcome == .refused([186])
          && result.draft.unsent?.locksSending != true)
    } else {
      #expect(
        result.dispatched && result.outcome == .unknown && result.draft.unsent?.locksSending == true
      )
      _ = try await coordinator.publish(source, draft: result.draft, owner: system.owner)
      #expect(await system.transport.counts().writes == 1)
    }
  }
  @Test(arguments: [UnsentFault.refusal, .timeout, .partialACK])
  func sourceCleanupFailureRetainsConfirmedPostAndRetryCannotRecreateIt(_ fault: UnsentFault)
    async throws
  {
    let (system, coordinator, draft) = try await arrange()
    defer { system.close() }
    await system.transport.setCleanupFault(fault)
    let result = try await coordinator.publish(source, draft: draft, owner: system.owner)
    #expect(
      result.outcome == .publishedDraftRemains(PostIdentity(postID: "SYNTHETIC-post"))
        && result.dispatched)
    #expect(result.receipt?.publishedPost != nil && result.receipt?.cleanupDispatched == true)
    if fault == .refusal {
      #expect(result.cleanupOutcome == .refused([186]))
    } else {
      #expect(result.cleanupOutcome == .unknown)
    }
    await system.transport.setCleanupFault(.none)
    let done = try await coordinator.retryPublishedDraftCleanup(result.draft, owner: system.owner)
    #expect(done.outcome == .confirmed)
    let creates = await system.transport.requests.filter {
      $0.url?.lastPathComponent == "CreateTweet"
    }.count
    #expect(creates == 1)
  }
}

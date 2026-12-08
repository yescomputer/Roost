import Foundation
import RoostApplication
import RoostDomain
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostUI
import Testing

@testable import RoostSynthetic

/// These are the explicitly local UI overrides. They exercise the same model, coordinator
/// and SQLite journal that the compiled UI cases use, rather than installing fake outcomes.
@MainActor @Suite(.serialized) struct UnsentSyntheticRecoveryTests {
  @Test(arguments: ["no-match", "candidates", "local-cleanup", "source-cleanup", "refusal"])
  func syntheticRecoveryControlsHaveReachablePositiveStates(_ mode: String) async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let backend = SyntheticUnsentPosts(
      service: s.accounts,
      behaviour: SyntheticUnsentPosts.Behaviour(rawValue: mode) ?? .success)
    let journal: any UnsentPublicationPersisting =
      mode == "local-cleanup"
      ? SyntheticUnsentCleanupJournal(s.journal) : s.journal
    let c = UnsentCoordinator(
      service: backend, drafts: s.drafts, journal: journal,
      publisher: try s.publisher(), verifier: LiveThreadPostVerifier(context: s.context))
    let m = UnsentPostsModel(
      owner: s.owner, coordinator: c, drafts: s.drafts,
      journal: s.journal, publisher: try s.publisher())
    await m.load()
    if mode == "source-cleanup" {
      let source = try #require(m.xDrafts.first)
      let posted = try #require(await m.publish(source))
      guard case .publishedDraftRemains = posted.outcome else {
        Issue.record("Source cleanup control unreachable")
        return
      }
      await m.retryCleanup(posted)
      #expect(m.last?.outcome == .confirmed)
      #expect(await s.transport.counts().writes == 1)
      return
    }
    let result = try #require(
      await m.save(content: .text("SYNTHETIC recovery"), source: nil, at: nil))
    switch mode {
    case "no-match":
      #expect(result.outcome == .unknown)
      await m.reconcile(result)
      #expect(m.last?.outcome == .noMatch)
      await m.acknowledge(try #require(m.last))
      #expect(m.last?.draft.unsent?.locksSending == false)
    case "candidates":
      await m.reconcile(result)
      guard case .candidates(let choices) = m.last?.outcome else {
        Issue.record("Candidate control unreachable")
        return
      }
      try #require(choices.count == 2)
      await m.reconcile(try #require(m.last), choosing: choices[0].id)
      #expect(m.last?.outcome == .confirmed)
    case "local-cleanup":
      #expect(result.outcome == .localCleanupPending)
      await m.reconcile(result)
      #expect(m.last?.outcome == .confirmed)
    default:
      #expect(result.outcome == .refused([186]) && !result.draft.unsent!.locksSending)
    }
  }
}

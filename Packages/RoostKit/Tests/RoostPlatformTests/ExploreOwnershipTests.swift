import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform
import RoostProtocol
import Testing

@testable import RoostPlatform

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ExploreOwnershipTests {
  @Test(
    arguments: ["current", "personalized", "places", "submit", "undo"],
    ["before-start", "after-dispatch", "before-install"])
  func everyWriteRejectsSessionReplacementAtItsThreeBoundaries(
    _ operation: String, _ timing: String
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let feedback = LiveTrendFeedback(context: s.context, store: s.store)
    var state: TrendFeedbackState?
    if operation == "submit" || operation == "undo" {
      state = await feedback.prepare(try await s.seedTrend())
      if operation == "undo", let initial = state {
        state = await feedback.submit(initial.id, key: "SYNTHETIC-key", owner: s.base.owner)
      }
    }
    let before = await s.transport.writes
    if timing == "before-start" {
      _ = try await s.base.loginAgain()
    } else {
      await s.transport.configure(
        "success", after: { write in if write { _ = try await s.base.loginAgain() } })
    }
    let outcome: PostActionOutcome?
    let dispatched: Bool?
    if let state {
      let next =
        operation == "undo"
        ? await feedback.undo(state.id, owner: s.base.owner)
        : await feedback.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner)
      outcome = next?.result?.outcome
      dispatched = next?.result?.dispatched
    } else {
      let result: PostActionResult<ExploreSettings>
      if operation == "places" {
        result = await s.settings.clearPlaces(owner: s.base.owner)
      } else {
        result = await s.settings.change(
          operation == "current" ? .currentLocation : .personalizedTrends, to: false,
          owner: s.base.owner)
      }
      outcome = result.outcome
      dispatched = result.dispatched
    }
    #expect(dispatched == (timing != "before-start"))
    #expect(await s.transport.writes == before + (timing == "before-start" ? 0 : 1))
    if timing != "before-start" {
      #expect(outcome == .unknown)
    } else if case .notSent = outcome {
    } else {
      Issue.record("Stale owner reached a write")
    }
  }
  @Test(
    arguments: ["explore", "segment", "story-top", "story-latest", "connect"],
    ["account", "session", "audience", "credential"])
  func actualTimelineServiceLeaseCannotCommitWithAnyChangedOwnershipField(
    _ surface: String, _ changed: String
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let snapshot = try await s.readSurface(surface, entries: [])
    let request = try await s.base.accounts.beginRequest(owner: s.base.owner)
    let c = request.lease.credential
    let owner =
      changed == "account"
      ? AccountRef(
        id: AccountID(userID: "SYNTHETIC-other"), sessionGeneration: c.account.sessionGeneration)
      : changed == "session"
        ? AccountRef(id: c.account.id, sessionGeneration: c.account.sessionGeneration + 1)
        : c.account
    let replacement = CredentialRef(
      account: owner, audience: changed == "audience" ? .xOAuth : c.audience, mode: c.mode,
      revision: changed == "credential" ? c.revision + 1 : c.revision)
    let lease = RequestLease(
      credential: replacement, queryGeneration: snapshot.state.generation,
      requestID: request.lease.requestID)
    await #expect(throws: (any Error).self) {
      try await LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog())
        .validate(lease)
    }
    await s.base.accounts.finishRequest(request)
    #expect(await s.transport.writes == 0)
  }
  @Test(
    arguments: ["settings", "overview", "story", "locations"],
    ["success", "failure", "401", "cancel"])
  func oldReadCompletionCannotInstallOrInvalidateNewSession(_ route: String, _ completion: String)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    if route == "overview" {
      await s.transport.fixture(ExploreTestSystem.overview(ExploreTestSystem.timeline([])))
    }
    if route == "story" { await s.transport.fixture(ExploreTestSystem.story) }
    await s.transport.setCompletion(completion)
    await s.transport.configure(
      "success",
      after: { _ in
        _ = try await s.base.loginAgain()
        if completion == "failure" { throw URLError(.networkConnectionLost) }
        if completion == "cancel" { throw CancellationError() }
      })
    let source = LiveExploreReads(context: s.context)
    await #expect(throws: (any Error).self) {
      switch route {
      case "overview": _ = try await source.overview(owner: s.base.owner)
      case "story": _ = try await source.story("SYNTHETIC-story", owner: s.base.owner)
      case "locations": _ = try await source.locations(prefix: "SYNTHETIC", owner: s.base.owner)
      default: _ = try await source.settings(owner: s.base.owner)
      }
    }
    #expect(s.base.accounts.current?.accounts.first?.reference != s.base.owner)
    #expect(s.base.accounts.current?.accounts.first?.status == .ready)
    #expect(await s.transport.writes == 0)
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import RoostUI
import Synchronization
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct PostActionStagesTests {
  enum Route: String, CaseIterable, Sendable { case feedback, mute, settings }
  private func execute(_ route: Route, _ system: PostActionsTestSystem) async throws -> (
    PostActionOutcome, Bool
  ) {
    switch route {
    case .feedback:
      let position = try await system.seedFeedback()
      system.material.ready.withLock { $0 = true }
      let source = LiveTimelineFeedback(context: system.context, store: system.store)
      let state = try #require(
        await source.perform(position, key: "root", undo: false, retryUnknown: false))
      let result = try #require(state.result)
      return (result.outcome, result.dispatched)
    case .mute:
      await system.transport.configureMuteField(true)
      system.material.ready.withLock { $0 = true }
      let result = await LivePostActions(context: system.context).change(
        true,
        post: PostIdentity(postID: "SYNTHETIC-post"),
        conversation: PostIdentity(postID: "SYNTHETIC-conversation"), owner: system.base.owner)
      return (result.outcome, result.dispatched)
    case .settings:
      let result = await LiveSensitiveMediaSettings(
        context: system.context,
        journal: SensitiveSettingsJournal(
          root: try ApplicationSupportRoot.temporaryForTesting(system.base.root))
      ).change(true, owner: system.base.owner)
      return (result.outcome, result.dispatched)
    }
  }
  @Test(
    arguments: Route.allCases,
    PostActionFault.allCases.filter { ![.notEligible, .readFailure, .wrongRead].contains($0) })
  func writeStageUsesThisPOSTDispatchAndFreshReadback(_ route: Route, _ fault: PostActionFault)
    async throws
  {
    let system = try await PostActionsTestSystem.make(fault)
    defer { system.base.close() }
    let (outcome, dispatched) = try await execute(route, system)
    let writes = await system.transport.writes
    if [.materialOffline, .materialEnvelope, .headerOffline, .headerInvalid].contains(fault) {
      #expect(writes == 0 && !dispatched)
      guard case .notSent = outcome else {
        Issue.record("Pre-dispatch failure left a sent result")
        return
      }
    } else {
      #expect(writes == 1 && dispatched)
      if [.refusal, .httpRefusal].contains(fault) {
        #expect(outcome == .refused([186]))
      } else if fault == .none {
        // Every write is confirmed by its own answer; no read follows it.
        #expect(outcome == .confirmed(.ack))
        let requests = await system.transport.requests
        let write = try #require(requests.firstIndex { $0.httpMethod == "POST" })
        #expect(requests.count == write + 1)
      } else {
        #expect(outcome == .unknown)
      }
    }
  }
  @Test func noMuteFieldIsExplicitACKAndBothWiresUseExactForms() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let source = LivePostActions(context: system.context)
    for muted in [true, false] {
      let result = await source.change(
        muted, post: .init(postID: "SYNTHETIC-post"),
        conversation: .init(postID: "SYNTHETIC-conversation"), owner: system.base.owner)
      #expect(result.outcome == .confirmed(.ack) && result.value == muted && result.dispatched)
    }
    let requests = await system.transport.requests.filter { $0.httpMethod == "POST" }
    #expect(requests.count == 2)
    #expect(
      requests.map { $0.url?.path } == [
        "/i/api/1.1/mutes/conversations/create.json", "/i/api/1.1/mutes/conversations/destroy.json",
      ])
    #expect(
      requests.allSatisfy {
        String(data: $0.httpBody ?? Data(), encoding: .utf8)
          == "tweet_id=SYNTHETIC-post&tweet_mode=extended"
      })
  }
  @Test func feedbackTreeChildrenEachUndoThenParentUndoPreserveExactQueryAndOtherOccurrence()
    async throws
  {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let position = try await system.seedFeedback()
    let before = try await system.store.snapshot(position.binding).state.entries
    let source = LiveTimelineFeedback(context: system.context, store: system.store)
    let root = try #require(
      await source.perform(position, key: "root", undo: false, retryUnknown: false))
    #expect(root.stack == ["root"] && root.current?.confirmation == "SYNTHETIC confirmation root")
    for child in ["fewer", "relevant"] {
      let applied = try #require(
        await source.perform(position, key: child, undo: false, retryUnknown: false))
      #expect(applied.stack == ["root", child])
      let undone = try #require(
        await source.perform(position, key: nil, undo: true, retryUnknown: false))
      #expect(undone.stack == ["root"] && undone.current?.id == "root")
    }
    let undoRoot = try #require(
      await source.perform(position, key: nil, undo: true, retryUnknown: false))
    #expect(undoRoot.stack.isEmpty && undoRoot.restored == true)
    #expect(try await system.store.snapshot(position.binding).state.entries == before)
    let writes = await system.transport.requests.filter { $0.httpMethod == "POST" }
    #expect(writes.count == 6)
    #expect(
      writes.allSatisfy {
        $0.url?.query(percentEncoded: true)?.contains("action_metadata=SYNTHETIC%2B%2F%3D") == true
      })
    #expect(
      writes.map { String(data: $0.httpBody ?? Data(), encoding: .utf8) ?? "" } == [
        "feedback_type=DontLike&undo=false", "feedback_type=fewer&undo=false",
        "feedback_type=fewer&undo=true",
        "feedback_type=relevant&undo=false", "feedback_type=relevant&undo=true",
        "feedback_type=DontLike&undo=true",
      ])
  }
  @Test func refusedCanBeExplicitlyRetriedButUnknownNeedsSeparateIntent() async throws {
    let system = try await PostActionsTestSystem.make(.refusal)
    defer { system.base.close() }
    let position = try await system.seedFeedback()
    let source = LiveTimelineFeedback(context: system.context, store: system.store)
    let refused = try #require(
      await source.perform(position, key: "root", undo: false, retryUnknown: false))
    #expect(refused.result?.outcome == .refused([186]))
    await system.transport.configureFault(.timeout)
    let unknown = try #require(
      await source.perform(position, key: "root", undo: false, retryUnknown: false))
    #expect(unknown.uncertain && unknown.result?.attempt != refused.result?.attempt)
    _ = await source.perform(position, key: "root", undo: false, retryUnknown: false)
    #expect(await system.transport.writes == 2)
    await system.transport.configureFault(.none)
    let recovered = try #require(
      await source.perform(position, key: nil, undo: false, retryUnknown: true))
    #expect(recovered.result?.outcome == .confirmed(.ack) && !recovered.uncertain)
    #expect(await system.transport.writes == 3)
  }
  @Test func expiredQueryUndoDoesNotReinsertOldEntry() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let position = try await system.seedFeedback()
    let source = LiveTimelineFeedback(context: system.context, store: system.store)
    _ = await source.perform(position, key: "root", undo: false, retryUnknown: false)
    _ = try await system.store.begin(.refresh, binding: position.binding)
    let undone = try #require(
      await source.perform(position, key: nil, undo: true, retryUnknown: false))
    #expect(undone.result?.outcome == .confirmed(.ack) && undone.restored == false)
    #expect(
      try await system.store.snapshot(position.binding).state.generation != position.generation)
  }
  @Test func eligibilityAndForeignAnalyticsAreRejectedInTheService() async throws {
    let system = try await PostActionsTestSystem.make(.notEligible)
    defer { system.base.close() }
    let settings = await LiveSensitiveMediaSettings(
      context: system.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(system.base.root))
    ).change(true, owner: system.base.owner)
    #expect(!settings.dispatched)
    await system.transport.configureAuthor("100002")
    await #expect(throws: (any Error).self) {
      try await LivePostActions(context: system.context).analytics(
        .init(postID: "SYNTHETIC-post"), createdAt: nil, owner: system.base.owner)
    }
    #expect(await system.transport.writes == 0)
    #expect(
      await system.transport.requests.allSatisfy {
        $0.url?.lastPathComponent != "TweetActivityQuery"
      })
  }
  @Test func analyticsFreezesUTCHourAndPreservesMissingNumbers() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let source = LivePostActions(context: system.context, now: { UnsentTestSystem.now })
    let result = try await source.analytics(
      .init(postID: "SYNTHETIC-post"), createdAt: nil, owner: system.base.owner)
    #expect(result.metrics[0].value == 9 && result.metrics[1].value == nil)
    let request = try #require(await system.transport.requests.last)
    let raw = try #require(request.url?.query(percentEncoded: false))
    #expect(raw.contains("2026-10-21T01:00:00.000Z") && raw.contains("2026-10-23T01:00:00.000Z"))
    #expect(!raw.contains("QuickPromote"))
  }
  @Test func knownCreationTimeReadsAnalyticsWithoutTheDetail() async throws {
    let system = try await PostActionsTestSystem.make()
    defer { system.base.close() }
    let before = await system.transport.requests.count
    let source = LivePostActions(context: system.context, now: { UnsentTestSystem.now })
    let created = Date(timeIntervalSince1970: 1_761_008_400)
    _ = try await source.analytics(
      .init(postID: "SYNTHETIC-post"), createdAt: created, owner: system.base.owner)
    let requests = await system.transport.requests.dropFirst(before)
    #expect(requests.count == 1)
    #expect(requests.first?.url?.lastPathComponent == "TweetActivityQuery")
  }
}

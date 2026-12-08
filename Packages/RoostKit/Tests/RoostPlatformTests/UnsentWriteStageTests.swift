import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct UnsentWriteStageTests {
  enum Route: String, Sendable, CaseIterable {
    case createDraft, editDraft, deleteDraft, batchDeleteDrafts, publishCleanup, createScheduled,
      editScheduled, deleteScheduled
    var kind: UnsentKind { rawValue.contains("Scheduled") ? .scheduled : .draft }
    var creates: Bool { self == .createDraft || self == .createScheduled }
    var deletes: Bool {
      [.deleteDraft, .batchDeleteDrafts, .publishCleanup, .deleteScheduled].contains(self)
    }
    var operation: UnsentOperation {
      switch self {
      case .createDraft: .createDraft
      case .editDraft: .editDraft("SYNTHETIC-old")
      case .deleteDraft: .deleteDrafts(["SYNTHETIC-old"])
      case .batchDeleteDrafts: .deleteDrafts(["SYNTHETIC-old", "SYNTHETIC-second"])
      case .publishCleanup: .deletePublishedDraft("SYNTHETIC-old")
      case .createScheduled: .createScheduled(UnsentTestSystem.seconds)
      case .editScheduled: .editScheduled("SYNTHETIC-old", UnsentTestSystem.seconds)
      case .deleteScheduled: .deleteScheduled("SYNTHETIC-old")
      }
    }
    var expected: [UnsentPost] {
      operation.targetIDs.map {
        UnsentPost(
          id: $0, kind: kind, content: .text("SYNTHETIC original"),
          executeAtSeconds: kind == .scheduled ? UnsentTestSystem.seconds - 3600 : nil,
          state: kind == .scheduled ? .scheduled : nil, authorID: kind == .draft ? "100001" : nil)
      }
    }
  }
  private func arrange(_ route: Route, _ fault: UnsentFault) async throws -> (
    UnsentTestSystem, UnsentTrackingService, UnsentCoordinator, Draft
  ) {
    let system = try await UnsentTestSystem.make(fault, rows: [route.kind: route.expected])
    let tracking = UnsentTrackingService(base: system.live)
    return (system, tracking, system.coordinator(service: tracking), try await system.draft())
  }
  @Test(arguments: Route.allCases.map(\.rawValue) + ["sourcePublish"])
  func replacedSessionBeforeDispatchReleasesOnlyOriginalAttemptAndColdRestoreDoesNotReplay(
    _ name: String
  ) async throws {
    let route = Route(rawValue: name)
    let expected =
      route?.expected ?? [
        UnsentPost(
          id: "SYNTHETIC-source", kind: .draft, content: .text("SYNTHETIC original"),
          authorID: "100001")
      ]
    let s = try await UnsentTestSystem.make(
      rows: [route?.kind ?? .draft: expected], disk: true)
    defer { s.close() }
    let tracking = UnsentTrackingService(base: s.live)
    let c = s.coordinator(service: tracking)
    let posts = UnsentObservedPosts(
      LivePostPublisher(context: s.context, catalog: ReviewedPublishingCatalog()))
    let result: UnsentTaskSnapshot
    if let route {
      let draft = try await s.draft()
      result = try await c.perform(
        draft, operation: route.operation, content: .text(draft.text), expected: expected,
        owner: s.owner, progress: { _ = try await s.loginAgain() })
    } else {
      let draft = try await s.drafts.save(
        UnsentCoordinator.localDraft(for: expected[0], owner: s.owner), owner: s.owner)
      result = try await s.sourceCoordinator(posts: posts).publish(
        expected[0], draft: draft, owner: s.owner,
        progress: { step in
          if step.stage == .publishing { _ = try await s.loginAgain() }
        })
    }
    #expect(!result.dispatched)
    if case .notSent = result.outcome {} else { Issue.record("Known zero write must be not sent") }
    #expect(await s.transport.counts().writes == 0)
    #expect(
      (route == nil ? posts.callbacks.withLock { $0 } : tracking.callbacks.withLock { $0 }) == 0)
    let current = try #require(s.accounts.current?.accounts.first?.reference)
    #expect(current.sessionGeneration > s.owner.sessionGeneration)
    let stored = try #require(
      try await s.drafts.drafts(owner: current).drafts.first { $0.id == result.id })
    #expect(stored.unsent?.id == result.receipt?.id)
    #expect(stored.unsent?.phase == .ready && stored.unsent?.dispatched == false)
    #expect(try await s.drafts.publication(for: stored.id, owner: current) == nil)
    #expect(await c.snapshots(owner: current).isEmpty)
    let cold = try await s.coldRestart()
    let recovery = try cold.sourceCoordinator()
    #expect(try await recovery.restore(owner: cold.owner).isEmpty)
    let reopened = try #require(
      try await cold.drafts.drafts(owner: cold.owner).drafts.first { $0.id == stored.id })
    #expect(reopened == stored)
    #expect(await s.transport.counts().writes == 0)
  }

  @Test(
    arguments: Route.allCases,
    [UnsentFault.materialOffline, .materialEnvelope, .headerOffline, .headerInvalid])
  func materialAndHeaderFailureAreNotWritesAndReleaseTheirOwnClaim(
    _ route: Route, _ fault: UnsentFault
  ) async throws {
    let (system, tracking, coordinator, draft) = try await arrange(route, fault)
    defer { system.close() }
    let result = try await coordinator.perform(
      draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
      owner: system.owner)
    let counts = await system.transport.counts()
    #expect(counts.writes == 0 && tracking.callbacks.withLock { $0 } == 0)
    #expect(!result.dispatched)
    if case .notSent = result.outcome {
    } else {
      Issue.record("A pre-dispatch failure must be not sent")
    }
    let stored = try #require(try await system.drafts.drafts(owner: system.owner).drafts.first)
    #expect(stored.unsent?.locksSending != true)
    #expect(stored.text == draft.text && stored.revision == result.draft.revision)
    if fault == .headerOffline || fault == .headerInvalid {
      #expect(stored.unsent?.phase == .ready)
      #expect(stored.unsent?.content == UnsentContent.text(draft.text))
    }
  }
  @Test(arguments: Route.allCases, [false, true])
  func progressThrowAndActualTaskCancellationReleaseAfterClaim(_ route: Route, _ actualCancel: Bool)
    async throws
  {
    let (system, tracking, coordinator, draft) = try await arrange(route, .none)
    defer { system.close() }
    let task = Task {
      try await coordinator.perform(
        draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
        owner: system.owner,
        progress: {
          if actualCancel { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } }
          throw CancellationError()
        })
    }
    let result = try await task.value
    let transportCounts65 = await system.transport.counts()
    #expect(!result.dispatched && transportCounts65.writes == 0)
    #expect(tracking.callbacks.withLock { $0 } == 0)
    let saved = try #require(try await system.drafts.drafts(owner: system.owner).drafts.first)
    #expect(saved.unsent?.locksSending != true && saved.revision == result.draft.revision)
  }
  @Test(arguments: Route.allCases, [UnsentFault.refusal, .httpRefusal])
  func completeRefusalKeepsCodesAndExplicitRetryStartsANewAttempt(
    _ route: Route, _ fault: UnsentFault
  ) async throws {
    let (system, tracking, coordinator, draft) = try await arrange(route, fault)
    defer { system.close() }
    let result = try await coordinator.perform(
      draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
      owner: system.owner)
    #expect(result.outcome == .refused([186]) && result.dispatched)
    #expect(result.draft.unsent?.locksSending != true)
    let first = try #require(result.draft.unsent?.id)
    await system.transport.setFault(.none)
    let second = try await coordinator.perform(
      result.draft, operation: route.operation, content: .text(draft.text),
      expected: route.expected, owner: system.owner)
    #expect(second.outcome == .confirmed && second.receipt?.id != first)
    let transportCounts80 = await system.transport.counts()
    #expect(transportCounts80.writes == 2 && tracking.callbacks.withLock { $0 } == 2)
  }
  @Test(
    arguments: Route.allCases,
    [
      UnsentFault.timeout, .connection, .thrownCancellation, .partialACK, .malformedError,
      .malformedACK,
    ])
  func dispatchedFailureKeepsTheBarrierAndColdRecoveryNeverReplays(
    _ route: Route, _ fault: UnsentFault
  ) async throws {
    let (system, tracking, coordinator, draft) = try await arrange(route, fault)
    defer { system.close() }
    let result = try await coordinator.perform(
      draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
      owner: system.owner)
    #expect(result.outcome == .unknown && result.dispatched)
    #expect(result.draft.unsent?.locksSending == true)
    let transportCounts88 = await system.transport.counts()
    #expect(transportCounts88.writes == 1 && tracking.callbacks.withLock { $0 } == 1)
    let stored = try #require(try await system.drafts.drafts(owner: system.owner).drafts.first)
    #expect(
      stored.unsent?.content == UnsentContent.text(draft.text) && stored.unsent?.dispatched == true)
    await system.transport.setFault(.readFailure)
    let cold = system.coordinator()
    let restored = try await cold.restore(owner: system.owner)
    #expect(restored.first?.dispatched == true && restored.first?.outcome == .unknown)
    _ = try await cold.perform(
      stored, operation: route.operation, content: .text("SYNTHETIC changed"),
      expected: route.expected, owner: system.owner)
    let transportCounts96 = await system.transport.counts()
    #expect(transportCounts96.writes == 1)
  }
  @Test(arguments: Route.allCases)
  func anAcknowledgedWriteConfirmsAndRemovesLocalDraftWithoutAListRead(_ route: Route)
    async throws
  {
    let (system, tracking, coordinator, draft) = try await arrange(route, .none)
    defer { system.close() }
    let result = try await coordinator.perform(
      draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
      owner: system.owner)
    #expect(result.outcome == .confirmed && result.dispatched)
    let transportCounts125 = await system.transport.counts()
    #expect(transportCounts125.writes == 1 && transportCounts125.reads == 0)
    #expect(tracking.callbacks.withLock { $0 } == 1)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
  }
  @Test(arguments: Route.allCases)
  func actualCancellationAfterACKStillConfirmsFromTheAcknowledgement(_ route: Route)
    async throws
  {
    let system = try await UnsentTestSystem.make(rows: [route.kind: route.expected])
    defer { system.close() }
    let tracking = UnsentTrackingService(
      base: system.live, afterACK: { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } })
    let coordinator = system.coordinator(service: tracking)
    let draft = try await system.draft()
    let result = try await Task {
      try await coordinator.perform(
        draft, operation: route.operation, content: .text(draft.text), expected: route.expected,
        owner: system.owner)
    }.value
    // The answer already arrived; cancelling afterwards cannot undo its confirmation.
    // Local cleanup may still be pending when the task was cancelled.
    #expect([.confirmed, .localCleanupPending].contains(result.outcome) && result.dispatched)
    #expect(result.receipt?.phase == .confirmed)
    if route.creates { #expect(result.receipt?.remoteID == "SYNTHETIC-created") }
    let transportCounts141 = await system.transport.counts()
    #expect(transportCounts141.writes == 1)
  }
}

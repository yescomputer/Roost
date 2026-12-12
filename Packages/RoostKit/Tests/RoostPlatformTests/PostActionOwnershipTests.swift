import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostUI

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct PostActionOwnershipTests {
  @Test(arguments: ["feedback", "mute", "settings"], [false, true])
  func sessionReplacementBeforeAndAfterPOSTNeverInstallsSuccess(
    _ route: String, _ afterDispatch: Bool
  ) async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    if afterDispatch {
      await s.transport.configureAfterWrite { _ = try await s.base.loginAgain() }
    } else {
      let once = Mutex(false)
      await s.transport.configureAfterRead { op, _ in
        if op == "TweetDetail" || op == "SensitiveMediaSettingsQuery" {
          guard
            !once.withLock({
              let old = $0
              $0 = true
              return old
            })
          else { return }
          _ = try await s.base.loginAgain()
        }
      }
    }
    let outcome: PostActionOutcome
    let dispatched: Bool
    if route == "settings" {
      let journal = SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
      let result = await LiveSensitiveMediaSettings(context: s.context, journal: journal).change(
        true, owner: s.base.owner)
      outcome = result.outcome
      dispatched = result.dispatched
      let cold = SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
      #expect((try await cold.pending(owner: s.base.owner.id) != nil) == afterDispatch)
    } else if route == "mute" {
      // The mute reads nothing first; a replaced session is what keeps it from dispatching.
      if !afterDispatch { _ = try await s.base.loginAgain() }
      let result = await LivePostActions(context: s.context).change(
        true, post: .init(postID: "SYNTHETIC-post"),
        conversation: .init(postID: "SYNTHETIC-conversation"), owner: s.base.owner)
      outcome = result.outcome
      dispatched = result.dispatched
    } else {
      let position = try await s.seedFeedback()
      if !afterDispatch { _ = try await s.base.loginAgain() }
      let source = LiveTimelineFeedback(context: s.context, store: s.store)
      let state = await source.perform(position, key: "root", undo: false, retryUnknown: false)
      outcome = state?.result?.outcome ?? .notSent(.superseded)
      dispatched = state?.result?.dispatched ?? false
    }
    #expect(dispatched == afterDispatch)
    #expect(await s.transport.writes == (afterDispatch ? 1 : 0))
    if afterDispatch {
      #expect(outcome == .unknown)
    } else {
      guard case .notSent = outcome else {
        Issue.record("Stale preparation was classified as sent")
        return
      }
    }
  }
  @Test func settingsColdRecoveryReadsAndRetiresItsReceiptWithoutReplayingPOST() async throws {
    let s = try await PostActionsTestSystem.make(.timeout)
    defer { s.base.close() }
    let source = LiveSensitiveMediaSettings(
      context: s.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)))
    let result = await source.change(true, owner: s.base.owner)
    #expect(result.outcome == .unknown && result.dispatched)
    #expect(
      try await SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)
      )
      .pending(owner: s.base.owner.id)?
      .dispatched == true)
    await s.transport.configureFault(.none)
    let cold = LiveSensitiveMediaSettings(
      context: s.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)))
    #expect(try await cold.read(owner: s.base.owner).displaySensitiveMedia == true)
    #expect(try await cold.pending(owner: s.base.owner) == nil)
    #expect(await s.transport.writes == 1)
  }
  /// A write that never took effect leaves X's old value. The next fresh read retires its
  /// receipt, so the toggle is not locked out and a new change sends again.
  @Test func aDroppedWriteDoesNotLockTheToggleAfterAFreshRead() async throws {
    let s = try await PostActionsTestSystem.make(.timeout)
    defer { s.base.close() }
    let source = LiveSensitiveMediaSettings(
      context: s.context,
      journal: SensitiveSettingsJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root)))
    let result = await source.change(true, owner: s.base.owner)
    #expect(result.outcome == .unknown && result.dispatched)
    await s.transport.replaceSensitiveReading(false)
    await s.transport.configureFault(.none)
    #expect(try await source.read(owner: s.base.owner).displaySensitiveMedia == false)
    #expect(try await source.pending(owner: s.base.owner) == nil)
    let retry = await source.change(true, owner: s.base.owner)
    #expect(retry.outcome == .confirmed(.ack) && retry.dispatched)
    #expect(await s.transport.writes == 2)
  }
  @Test(arguments: ["settings", "analytics", "feedback", "mute"], [false, true])
  func stopRejectsLateSuccessAndLateFailureAtEveryNewModelInstall(_ route: String, _ failing: Bool)
    async throws
  {
    let s = try await PostActionsTestSystem.make(failing ? .connection : .none)
    defer { s.base.close() }
    let gate = TestSuspension()
    let entered = TestEvents<Void>()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    await s.transport.configureAfterRead { op, _ in
      if (route == "settings" && op == "SensitiveMediaSettingsQuery")
        || (route == "analytics" && op == "TweetActivityQuery")
      {
        entered.send(())
        try await gate.wait()
        if failing { throw URLError(.networkConnectionLost) }
      }
    }
    if route == "settings" {
      let model = SensitiveMediaSettingsModel(
        source: LiveSensitiveMediaSettings(
          context: s.context,
          journal: SensitiveSettingsJournal(
            root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))),
        owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await entered.next()
      model.stop()
      gate.release()
      await job.value
      #expect(model.isInvalidated && model.value == nil && !model.failed && !model.loading)
    } else if route == "analytics" {
      let model = PostAnalyticsModel()
      let source = LivePostActions(context: s.context)
      let job = Task {
        await model.load(.init(postID: "SYNTHETIC-post"), owner: s.base.owner, source: source)
      }
      _ = try await entered.next()
      model.stop()
      gate.release()
      await job.value
      #expect(model.value == nil && !model.failed && !model.loading)
    } else if route == "feedback" {
      let position = try await s.seedFeedback()
      let model = TimelineFeedbackModel(
        source: LiveTimelineFeedback(context: s.context, store: s.store), owner: s.base.owner)
      let job = Task { await model.perform(position, key: "root") }
      _ = try await entered.next()
      model.stop()
      gate.release()
      await job.value
      #expect(model.states.isEmpty && model.busy.isEmpty)
    } else {
      let source = LivePostActions(context: s.context)
      let liveModel = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
      var row = PostRowModel(
        id: .init(postID: "SYNTHETIC-post"), owner: s.base.owner, revision: 1,
        author: nil, text: nil, createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
        article: nil, available: true)
      row.conversation = .init(postID: "SYNTHETIC-conversation")
      let input = row
      let job = Task { await liveModel.changeMute(true, post: input) }
      _ = try await entered.next()
      liveModel.stop()
      gate.release()
      await job.value
      #expect(liveModel.mutes.isEmpty && liveModel.busy.isEmpty)
    }
  }
  @Test func feedbackSharedWindowsSerializeAndSynchronizeWithoutTouchingDuplicatePostOccurrence()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let a = try await s.seedFeedback()
    let b = try await s.seedFeedback()
    let source = LiveTimelineFeedback(context: s.context, store: s.store)
    _ = await source.state(a)
    _ = await source.state(b)
    let gate = TestSuspension()
    let entered = TestEvents<Void>()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    let job = Task { await source.perform(a, key: "root", undo: false, retryUnknown: false) }
    _ = try await entered.next()
    _ = await source.perform(b, key: "root", undo: false, retryUnknown: false)
    #expect(await s.transport.writes == 1)
    gate.release()
    _ = await job.value
    #expect(await source.state(b)?.stack == ["root"])
    #expect(try await s.store.snapshot(b.binding).state.entries.count == 4)
    await s.transport.configureAfterWrite({})
    _ = await source.perform(b, key: nil, undo: true, retryUnknown: false)
    #expect(await source.state(a)?.stack.isEmpty == true)
  }
}

private struct SettingsClaimBoundary: SensitiveSettingsJournaling {
  let base: SensitiveSettingsJournal
  let afterClaim: @Sendable () async throws -> Void
  func canReconcile(_ attempt: SensitiveSettingsAttempt) async -> Bool {
    await base.canReconcile(attempt)
  }
  func pending(owner: AccountID) async throws -> SensitiveSettingsAttempt? {
    try await base.pending(owner: owner)
  }
  func begin(_ attempt: SensitiveSettingsAttempt) async throws {
    try await base.begin(attempt)
    try await afterClaim()
  }
  func update(_ attempt: SensitiveSettingsAttempt) async throws { try await base.update(attempt) }
  func finish(_ attempt: SensitiveSettingsAttempt) async throws { try await base.finish(attempt) }
  func releaseUndispatched(_ attempt: SensitiveSettingsAttempt) async throws {
    try await base.releaseUndispatched(attempt)
  }
}
extension PostActionOwnershipTests {
  @Test func sessionReplacementImmediatelyAfterSettingClaimReleasesOriginalZeroWriteReceipt()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    let boundary = SettingsClaimBoundary(
      base: journal, afterClaim: { _ = try await s.base.loginAgain() })
    let result = await LiveSensitiveMediaSettings(context: s.context, journal: boundary).change(
      true, owner: s.base.owner)
    #expect(!result.dispatched)
    #expect(await s.transport.writes == 0)
    #expect(try await journal.pending(owner: s.base.owner.id) == nil)
  }
}

extension PostActionOwnershipTests {
  @Test(arguments: ["settings", "mute", "feedback"])
  func cancellingTheCurrentDispatchedTaskShowsUnknownAndKeepsTheWriteBarrier(_ route: String)
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    if route == "settings" {
      let model = SensitiveMediaSettingsModel(
        source: LiveSensitiveMediaSettings(
          context: s.context,
          journal: SensitiveSettingsJournal(
            root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))),
        owner: s.base.owner)
      await model.load()
      let job = Task { await model.change(true) }
      _ = try await entered.next()
      job.cancel()
      await job.value
      #expect(model.result?.outcome == .unknown && model.result?.dispatched == true)
      #expect(model.value == nil && !model.busy)
    } else if route == "feedback" {
      let position = try await s.seedFeedback()
      let source = LiveTimelineFeedback(context: s.context, store: s.store)
      let model = TimelineFeedbackModel(source: source, owner: s.base.owner)
      let job = Task { await model.perform(position, key: "root") }
      _ = try await entered.next()
      job.cancel()
      await job.value
      #expect(model.states[position]?.uncertain == true && !model.busy.contains(position))
      _ = await source.perform(position, key: "root", undo: false, retryUnknown: false)
    } else {
      let source = LivePostActions(context: s.context)
      let live = PostActionsModel(muting: source, analytics: source, owner: s.base.owner)
      var row = PostRowModel(
        id: .init(postID: "SYNTHETIC-post"), owner: s.base.owner, revision: 1,
        author: nil, text: nil, createdAt: nil, counts: [:], media: [], quote: nil, repostedBy: nil,
        article: nil, available: true)
      row.conversation = .init(postID: "SYNTHETIC-conversation")
      let input = row
      let conversation = PostIdentity(postID: "SYNTHETIC-conversation")
      let job = Task { await live.changeMute(true, post: input) }
      _ = try await entered.next()
      job.cancel()
      await job.value
      #expect(live.mutes[conversation]?.result?.outcome == .unknown && live.busy.isEmpty)
    }
    #expect(await s.transport.writes == 1)
  }

  @Test
  func cancellingAnUndispatchedSettingsChangeReleasesJournalAndKeepsToggleWritable() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    defer { gate.release() }
    let shouldHold = Mutex(true)
    let boundary = SettingsClaimBoundary(
      base: journal,
      afterClaim: {
        guard shouldHold.withLock({ $0 }) else { return }
        entered.send(())
        // The real journal has already committed the claim and returns success.
        // Cancellation at this point reaches the sender's pre-dispatch check.
        do { try await gate.wait() } catch is CancellationError {}
      })
    let model = SensitiveMediaSettingsModel(
      source: LiveSensitiveMediaSettings(context: s.context, journal: boundary),
      owner: s.base.owner)
    await model.load()
    #expect(model.value?.displaySensitiveMedia == false && model.writable)

    let job = Task { await model.change(true) }
    _ = try await entered.next()
    #expect(model.value?.displaySensitiveMedia == true && model.busy)
    #expect(await s.transport.writes == 0)
    #expect(try await journal.pending(owner: s.base.owner.id) != nil)

    job.cancel()
    await job.value
    #expect(await s.transport.writes == 0)
    #expect(try await journal.pending(owner: s.base.owner.id) == nil)
    #expect(model.result == nil)
    #expect(model.value?.displaySensitiveMedia == false && !model.busy && model.writable)

    shouldHold.withLock { $0 = false }
    await model.change(true)
    #expect(await s.transport.writes == 1)
    #expect(model.value?.displaySensitiveMedia == true && !model.busy)
    #expect(model.result?.outcome == .confirmed(.ack))
  }

  @Test
  func cancellingDispatchedSettingsChangeAbortsQueuedWriteAndRecoversOnLoadWithoutReplayingPOST()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let journal = SensitiveSettingsJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    let model = SensitiveMediaSettingsModel(
      source: LiveSensitiveMediaSettings(context: s.context, journal: journal),
      owner: s.base.owner)
    await model.load()
    #expect(model.value?.displaySensitiveMedia == false && model.writable)

    let entered = TestEvents<Void>()
    let gate = TestSuspension()
    defer { gate.release() }
    await s.transport.configureAfterWrite {
      entered.send(())
      try await gate.wait()
    }
    let first = Task { await model.change(true) }
    _ = try await entered.next()
    let queued = Task { await model.change(false) }
    try await waitForObservation { model.value?.displaySensitiveMedia == false }
    first.cancel()
    await first.value
    await queued.value
    #expect(model.result?.outcome == .unknown && model.result?.dispatched == true)
    #expect(model.value == nil && !model.busy && !model.writable)
    #expect(await s.transport.writes == 1)
    #expect(try await journal.pending(owner: s.base.owner.id)?.dispatched == true)

    await model.change(false)
    #expect(await s.transport.writes == 1)

    await s.transport.configureAfterWrite({})
    await model.load()
    #expect(model.value?.displaySensitiveMedia == true && model.writable && !model.busy)
    #expect(model.result?.outcome == .confirmed(.readBack))
    #expect(try await journal.pending(owner: s.base.owner.id) == nil)
    #expect(await s.transport.writes == 1)

    await model.change(false)
    #expect(model.value?.displaySensitiveMedia == false && !model.busy)
    #expect(model.result?.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == 2)
  }
}

extension PostActionOwnershipTests {
  @Test func aRefreshedGenerationDoesNotInheritAnEarlierHiddenStateEvenWhenServerTokensMatch()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let old = try await s.seedFeedback()
    let source = LiveTimelineFeedback(context: s.context, store: s.store)
    let entries = try await s.store.snapshot(old.binding).state.entries
    _ = await source.perform(old, key: "root", undo: false, retryUnknown: false)
    let ticket = try await s.store.begin(.refresh, binding: old.binding)
    try await s.store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: old.binding.query,
          direction: .refresh, instructions: [.add(entries)]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: s.base.owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let fresh = FeedbackPosition(
      binding: old.binding, generation: ticket.generation, entryID: old.entryID)
    #expect(await source.state(fresh)?.stack.isEmpty == true)
    let undone = await source.perform(old, key: nil, undo: true, retryUnknown: false)
    #expect(undone?.restored == false)
    #expect(await source.state(fresh)?.stack.isEmpty == true)
    #expect(try await s.store.snapshot(old.binding).state.entries == entries)
  }
}

extension PostActionOwnershipTests {
  @Test func paginationRemovingThePlaceholderRestoresItsAnchorsWithoutDeletingTheSharedEntity()
    async throws
  {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let position = try await s.seedFeedback()
    let model = TimelineFeedbackModel(
      source: LiveTimelineFeedback(context: s.context, store: s.store), owner: s.base.owner)
    await model.perform(position, key: "root")
    let ticket = try await s.store.begin(.prepend, binding: position.binding)
    let newer = TimelineEntry(
      id: EntryIdentity(query: position.binding.query, entryID: "newer"), sortIndex: "11",
      content: .item(.label("SYNTHETIC newer")))
    try await s.store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: position.binding.query,
          direction: .prepend, instructions: [.remove([position.entryID]), .add([newer])]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: s.base.owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    await model.perform(position, undo: true)
    let snapshot = try await s.store.snapshot(position.binding)
    #expect(
      snapshot.state.entries.map { $0.id.entryID } == [
        "newer", "before", "target", "duplicate", "after",
      ])
    #expect(snapshot.posts[PostIdentity(postID: "SYNTHETIC-post")]?.post.content != nil)
    #expect(model.states[position]?.restored == true)
  }
  @Test func anUnknownUndoKeepsThePlaceholderAndOnlyAnExplicitRetryCanRestoreIt() async throws {
    let s = try await PostActionsTestSystem.make()
    defer { s.base.close() }
    let position = try await s.seedFeedback()
    let source = LiveTimelineFeedback(context: s.context, store: s.store)
    let model = TimelineFeedbackModel(source: source, owner: s.base.owner)
    await model.perform(position, key: "root")
    await s.transport.configureFault(.timeout)
    await model.perform(position, undo: true)
    #expect(model.states[position]?.stack == ["root"] && model.states[position]?.uncertain == true)
    await model.perform(position, undo: true)
    #expect(await s.transport.writes == 2)
    await s.transport.configureFault(.none)
    await model.perform(position, retryUnknown: true)
    #expect(
      model.states[position]?.stack.isEmpty == true && model.states[position]?.restored == true)
    #expect(await s.transport.writes == 3)
  }
}

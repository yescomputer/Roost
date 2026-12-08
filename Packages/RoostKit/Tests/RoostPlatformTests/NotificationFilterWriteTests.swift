import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct NotificationFilterWriteTests {
  enum Route: String, Sendable, CaseIterable { case create, update, destroy, quality, advanced }
  @Test(
    arguments: Route.allCases,
    [
      PostActionFault.none, .materialOffline, .materialEnvelope,
      .headerOffline, .headerInvalid, .refusal, .httpRefusal, .missingACK, .timeout, .connection,
      .cancelled, .readFailure, .wrongRead,
    ])
  func productionWritesClassifyOnlyTheirOwnDispatchAndConfirmByNewRead(
    _ route: Route, _ fault: PostActionFault
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    var target: MutedKeyword?
    if route == .update || route == .destroy {
      let created = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
      #expect(created.outcome == .confirmed(.ack))
      target = try #require(created.value?.first)
    }
    // Material and signing are actual boundary providers on a separate context, not fake outcomes.
    let material = PostActionTestMaterial(fault)
    material.ready.withLock { $0 = true }
    let context = LiveRequestContext(
      service: s.base.accounts,
      pipeline: RequestPipeline(
        transport: s.transport,
        scheduler: try RequestScheduler(maximumRequests: 200, maximumPerOrigin: 30)),
      webClient: material,
      transactions: BrowserMaterialCache(generator: PostActionTestTransactions(fault: fault)))
    let keywords = LiveMutedKeywords(context: context, journal: s.journal)
    let settings = LiveNotificationSettings(context: context)
    let beforeWrites = await s.transport.writes
    let beforeCount = await s.transport.requests.count
    await s.transport.configure(fault)
    let result: PostActionOutcome
    let dispatched: Bool
    switch route {
    case .create, .update, .destroy:
      let op = try #require(MutedKeywordOperation(rawValue: route.rawValue))
      let changed = await keywords.change(
        op, intent: NotificationFilterTestSystem.intent(.day), target: target, owner: s.base.owner)
      result = changed.outcome
      dispatched = changed.dispatched
    case .quality:
      let changed = await settings.changeQuality(false, owner: s.base.owner)
      result = changed.outcome
      dispatched = changed.dispatched
    case .advanced:
      let changed = await settings.changeAdvanced(.newUsers, value: true, owner: s.base.owner)
      result = changed.outcome
      dispatched = changed.dispatched
    }
    let writes = await s.transport.writes - beforeWrites
    let pre = [.materialOffline, .materialEnvelope, .headerOffline, .headerInvalid].contains(fault)
    #expect(dispatched == !pre)
    #expect(writes == (pre ? 0 : 1))
    if pre {
      guard case .notSent = result else {
        Issue.record("Unsent preparation became unknown/refused")
        return
      }
    } else if [.refusal, .httpRefusal].contains(fault) {
      #expect(result == .refused([186]))
    } else if [.none, .readFailure, .wrongRead].contains(fault) {
      // Every write is confirmed by its own answer; no read follows it.
      #expect(result == .confirmed(.ack))
    } else {
      #expect(result == .unknown)
    }
    if fault == .none {
      let wire = Array(await s.transport.requests.dropFirst(beforeCount))
      #expect(wire.count == 1 && wire[0].httpMethod == "POST")
    }
    if pre || [.refusal, .httpRefusal].contains(fault) {
      #expect(try s.journal.pending(owner: s.base.owner) == nil)
    }
  }
  @Test(arguments: AdvancedNotificationFilter.allCases, [false, true])
  func eachAdvancedKeyUsesOneFormKeyAndPreservesAllOtherOriginalValues(
    _ field: AdvancedNotificationFilter, _ value: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let original = Dictionary(
      uniqueKeysWithValues: AdvancedNotificationFilter.allCases.enumerated().map {
        ($0.element.rawValue, $0.offset.isMultiple(of: 2))
      })
    await s.transport.setAdvanced(original.merging([field.rawValue: !value]) { _, new in new })
    let result = await s.settings.changeAdvanced(field, value: value, owner: s.base.owner)
    #expect(result.outcome == .confirmed(.ack))
    let request = try #require(await s.transport.requests.first { $0.httpMethod == "POST" })
    let form = await s.transport.fields(request)
    #expect(form == [field.rawValue: value ? "true" : "false"])
    #expect(result.value?.values == original.merging([field.rawValue: value]) { _, new in new })
  }
  @Test func unknownCreateIsDurableAndNeverResentBeforeOrAfterColdReload() async throws {
    let s = try await NotificationFilterTestSystem.make(.timeout)
    defer { s.base.close() }
    let intent = NotificationFilterTestSystem.intent()
    let first = await s.keywords.change(.create, intent: intent, target: nil, owner: s.base.owner)
    #expect(first.outcome == .unknown && first.dispatched)
    let receipt = try #require(try s.journal.pending(owner: s.base.owner))
    #expect(
      receipt.phase == .unknown && receipt.dispatched && receipt.dispatchFence != nil
        && receipt.recoveryFence != nil)
    let disk = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try disk.synchronize([s.base.owner])
    let cold = LiveMutedKeywords(context: s.context, journal: disk)
    let blocked = await cold.change(.create, intent: intent, target: nil, owner: s.base.owner)
    #expect(blocked.attempt == first.attempt)
    #expect(await s.transport.writes == 1)
    await s.transport.configure(.none)
    let read = try await cold.read(owner: s.base.owner, fresh: true)
    #expect(read.value.count == 1)
    #expect(try disk.pending(owner: s.base.owner) != nil)
    _ = await cold.change(.create, intent: intent, target: nil, owner: s.base.owner)
    #expect(await s.transport.writes == 1)
    try await cold.resolve(candidateID: try #require(read.value.first?.id), owner: s.base.owner)
    #expect(try disk.pending(owner: s.base.owner) == nil)
    #expect(await s.transport.writes == 1)
  }
  @Test func updateReplacesIdentityAndRejectsStaleEditorAndDeleteTargets() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(created.value?.first)
    let update = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    #expect(update.outcome == .confirmed(.ack))
    let current = try #require(update.value?.first)
    #expect(current.id != old.id && update.value?.contains(where: { $0.id == old.id }) == false)
    let count = await s.transport.writes
    for op in [MutedKeywordOperation.update, .destroy] {
      let result = await s.keywords.change(
        op, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
      #expect(result.dispatched == false)
    }
    #expect(await s.transport.writes == count)
    let deleted = await s.keywords.change(
      .destroy, intent: NotificationFilterTestSystem.intent(.day), target: current,
      owner: s.base.owner)
    #expect(deleted.outcome == .confirmed(.ack) && deleted.value?.isEmpty == true)
  }
  @Test(arguments: [false, true]) func preUnknownQualityReadNeverLiftsLaterBarrier(_ value: Bool)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make(.timeout)
    defer { s.base.close() }
    await s.transport.setQuality(!value)
    await s.transport.arm("quality")
    let old = Task { try await s.settings.quality(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    let first = await s.settings.changeQuality(value, owner: s.base.owner)
    #expect(first.outcome == .unknown)
    s.transport.release.release()
    _ = try await old.value
    await s.transport.configure(.none)
    let blocked = await s.settings.changeQuality(!value, owner: s.base.owner)
    #expect(blocked.attempt == first.attempt)
    #expect(await s.transport.writes == 1)
    _ = try await s.settings.quality(owner: s.base.owner, fresh: true)
    #expect(
      await s.settings.changeQuality(!value, owner: s.base.owner).outcome == .confirmed(.ack))
  }
  @Test func oldKeywordReadCannotClearLaterUnknownReceipt() async throws {
    let s = try await NotificationFilterTestSystem.make(.timeout)
    defer { s.base.close() }
    await s.transport.arm("keywords")
    let old = Task { try await s.keywords.read(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    let result = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    #expect(result.outcome == .unknown)
    s.transport.release.release()
    _ = try await old.value
    #expect(try s.journal.pending(owner: s.base.owner) != nil)
    #expect(throws: (any Error).self) {
      try s.journal.finish(
        MutedKeywordReceipt(
          owner: s.base.owner.id,
          operation: .create, intent: NotificationFilterTestSystem.intent(), oldID: nil),
        owner: s.base.owner)
    }
    #expect(await s.transport.writes == 1)
  }
  @Test(arguments: Route.allCases, [false, true])
  func failedPreflightOrCancellationBeforeStartNeverDispatchesOrLeavesAReceipt(
    _ route: Route, _ cancelled: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    var target: MutedKeyword?
    if route == .update || route == .destroy {
      target = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner
      ).value?.first
    }
    let before = await s.transport.writes
    if !cancelled {
      // No write reads first; a replaced session is what keeps each of them from dispatching.
      _ = try await s.base.loginAgain()
    }
    let done = TestEvents<Void>()
    let start = TestSuspension()
    let job = Task { @MainActor in
      done.send(())
      try? await start.wait()
      if route == .quality {
        return await s.settings.changeQuality(false, owner: s.base.owner).dispatched
      }
      if route == .advanced {
        return await s.settings.changeAdvanced(.newUsers, value: true, owner: s.base.owner)
          .dispatched
      }
      let result = await s.keywords.change(
        MutedKeywordOperation(rawValue: route.rawValue)!,
        intent: NotificationFilterTestSystem.intent(), target: target, owner: s.base.owner)
      guard case .notSent = result.outcome else {
        Issue.record("Preflight failure became a write outcome")
        return true
      }
      return result.dispatched
    }
    _ = try await done.next()
    if cancelled { job.cancel() }
    start.release()
    #expect(await job.value == false)
    #expect(await s.transport.writes == before)
    #expect(try s.journal.pending(owner: s.base.owner) == nil)
  }
  @Test(
    arguments: [MutedKeywordOperation.create, .update, .destroy],
    ["", String(repeating: "x", count: 141), "bad\u{0}word"])
  func invalidKeywordIntentCannotDispatchAtAnyEntry(
    _ operation: MutedKeywordOperation, _ word: String
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let intent = MutedKeywordIntent(
      keyword: word, surfaces: [.notifications], excludeFollowing: false, duration: .forever)
    let result = await s.keywords.change(
      operation, intent: intent, target: nil, owner: s.base.owner)
    #expect(!result.dispatched)
    #expect(await s.transport.writes == 0)
    #expect(try s.journal.pending(owner: s.base.owner) == nil)
  }

}

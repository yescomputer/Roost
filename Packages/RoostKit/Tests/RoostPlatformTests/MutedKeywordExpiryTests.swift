import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MutedKeywordExpiryTests {
  private func word(_ id: String, created: Int64, until: Int64?) throws -> MutedKeyword {
    try #require(
      MutedKeyword.list(
        .object([
          "muted_keywords": .array([
            .object([
              "id": .string(id), "keyword": .string("SYNTHETIC-word"),
              "created_at": .string(String(created)), "valid_from": .null,
              "valid_until": until.map { .string(String($0)) } ?? .null,
              "mute_surfaces": .array([.string("notifications")]), "mute_options": .array([]),
            ])
          ])
        ])
      ).first)
  }

  @Test(arguments: [MutedKeywordDuration.day, .week, .month], [false, true])
  func finiteEditsUseThePreviousExpiryButPermanentEditsStartNow(
    _ duration: MutedKeywordDuration, _ finite: Bool
  ) throws {
    let created: Int64 = 1_700_000_000_000
    let oldExpiry = finite ? created + 86_400_000 : nil
    let previous = try word("SYNTHETIC-old", created: created, until: oldExpiry)
    let newCreated = created + 60_000
    let requested = try #require(duration.milliseconds)
    let expected = (oldExpiry ?? newCreated) + requested
    let intent = MutedKeywordIntent(
      keyword: previous.keyword, surfaces: [.notifications], excludeFollowing: false,
      duration: duration)
    let updated = try word("SYNTHETIC-new", created: newCreated, until: expected)
    #expect(intent.matches(updated, previous: previous))
    let wrong = try word("SYNTHETIC-new", created: newCreated, until: expected + 1001)
    #expect(!intent.matches(wrong, previous: previous))
    if finite {
      let restarted = try word("SYNTHETIC-new", created: newCreated, until: newCreated + requested)
      #expect(!intent.matches(restarted, previous: previous))
      #expect(!intent.matches(updated))
    }
  }

  @Test(arguments: [Optional<Int64>.none, 1_700_086_400_000, 1_600_086_400_000])
  func preservingUsesTheExactFinitePermanentOrExpiredValue(_ until: Int64?) throws {
    let previous = try word("SYNTHETIC-old", created: 1_500_000_000_000, until: until)
    let intent = MutedKeywordIntent(
      keyword: previous.keyword, surfaces: [.notifications], excludeFollowing: false,
      duration: nil)
    let updated = try word("SYNTHETIC-new", created: 1_500_000_000_100, until: until)
    #expect(intent.matches(updated, previous: previous))
    #expect(!intent.matches(updated))
    let wrong = try word(
      "SYNTHETIC-new", created: 1_500_000_000_100, until: until.map { $0 + 1 } ?? 1_700_000_000_000)
    #expect(!intent.matches(wrong, previous: previous))
  }

  @Test func finiteExtensionAndScopeOnlyUpdateConfirmWithoutAnUnknownReceipt() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(.day), target: nil, owner: s.base.owner)
    let day = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    let extended = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.week), target: day, owner: s.base.owner)
    #expect(extended.outcome == .confirmed(.ack))
    let week = try #require(extended.value?.first)
    let dayExpiry = try #require(day.validUntil)
    #expect(week.validUntil == dayExpiry + 604_800_000)
    let preserve = MutedKeywordIntent(
      keyword: week.keyword, surfaces: [.notifications], excludeFollowing: false, duration: nil)
    let changed = await s.keywords.change(
      .update, intent: preserve, target: week, owner: s.base.owner)
    #expect(changed.outcome == .confirmed(.ack))
    let current = try #require(changed.value?.first)
    #expect(current.id != week.id && current.validUntil == week.validUntil)
    let requests = await s.transport.requests
    let update = try #require(requests.last { $0.httpMethod == "POST" })
    #expect(await s.transport.fields(update)["duration"] == nil)
    #expect(try await s.keywords.pending(owner: s.base.owner) == nil)
    let writes = await s.transport.writes
    let unchanged = await s.keywords.change(
      .update, intent: preserve, target: current, owner: s.base.owner)
    #expect(unchanged.outcome == .confirmed(.ack) && !unchanged.dispatched)
    #expect(await s.transport.writes == writes)
    let invalid = await s.keywords.change(
      .create, intent: preserve, target: nil, owner: s.base.owner)
    #expect(!invalid.dispatched)
    #expect(await s.transport.writes == writes)
  }

  @Test(arguments: [false, true])
  func coldRecoveryRetainsThePreWriteExpiryAndNeverExtendsTwice(_ acknowledged: Bool)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(.day), target: nil, owner: s.base.owner)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    let changed = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.week), target: old, owner: s.base.owner)
    #expect(changed.outcome == .unknown)
    if acknowledged { try await s.loseAcknowledgedAnswer() }
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    #expect(try journal.pending(owner: s.base.owner)?.previous == old)
    let cold = LiveMutedKeywords(context: s.context, journal: journal)
    await s.transport.configure(.none)
    let current = try #require(try await cold.read(owner: s.base.owner).value.first)
    let oldExpiry = try #require(old.validUntil)
    #expect(current.validUntil == oldExpiry + 604_800_000)
    if !acknowledged {
      let pending = try #require(try await cold.pending(owner: s.base.owner))
      #expect(pending.adoptionCandidate(in: [current])?.id == current.id)
      try await cold.resolve(candidateID: current.id, owner: s.base.owner)
    }
    #expect(try await cold.pending(owner: s.base.owner) == nil)
    #expect(await s.transport.writes == 2)
  }

  @Test func failedRecheckDoesNotPresentAnOlderConflictAsAFreshResult() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    await model.load()
    await model.change(.create, intent: NotificationFilterTestSystem.intent())
    let old = try #require(model.words.first)
    await s.transport.setIdentityMode("old-and-new")
    await model.change(.update, intent: NotificationFilterTestSystem.intent(.day), target: old)
    await s.transport.setIdentityMode(nil)
    await model.load()
    #expect(model.identityConflict && model.receipt != nil)
    await s.transport.setReadStatus(503)
    await model.load()
    #expect(model.failed && !model.identityConflict && model.receipt != nil)
    #expect(model.adoptionCandidate == nil && model.currentXCandidate == nil)
    #expect(!model.canResolveAbsence && !model.writable)
    #expect(await s.transport.writes == 2)
  }

  @Test func coldReadFailureKeepsTheReceiptVisibleAndDoesNotUnlockOrSend() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(.day), target: nil, owner: s.base.owner)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    _ = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.week), target: old, owner: s.base.owner)
    try await s.loseAcknowledgedAnswer()
    await s.transport.configure(.none)
    await s.transport.setReadStatus(503)
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    let model = MutedKeywordsModel(
      source: LiveMutedKeywords(context: s.context, journal: journal), owner: s.base.owner)
    await model.load()
    #expect(model.failed && !model.loaded && !model.recoveryReadReady)
    #expect(model.receipt?.previous == old && !model.writable && !model.identityConflict)
    #expect(model.currentXCandidate == nil && model.adoptionCandidate == nil)
    #expect(!model.canResolveAbsence)
    #expect(await s.transport.writes == 2)
  }

  @Test func returningToTheListKeepsConfirmationOnlyWhileTheFreshValuesStillMatch() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    await model.load()
    await model.change(.create, intent: NotificationFilterTestSystem.intent())
    #expect(model.result?.outcome == .confirmed(.ack))
    await model.load()
    #expect(model.result?.outcome == .confirmed(.ack) && model.writable)
    var changed = try #require(await s.transport.words.first?.objectValue)
    changed["mute_options"] = .array([])
    await s.transport.setWords([.object(changed)])
    await model.load()
    #expect(model.result == nil && model.words.first?.options == [])
    #expect(await s.transport.writes == 1)
  }
}

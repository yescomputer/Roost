import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MutedKeywordRetiredIdentityTests {
  private enum Lifecycle { case rebuilt, coldService, replacedSession }

  @Test func rebuiltServiceCannotAdoptMatchingRetiredID() async throws {
    try await verify(.rebuilt, otherWord: false, operation: .update)
  }
  @Test func rebuiltServiceCannotAdoptMatchingNewIDWhileRetiredOtherWordRemains() async throws {
    try await verify(.rebuilt, otherWord: true, operation: .update)
  }
  @Test func coldServiceCannotAdoptAndUpdateMatchingRetiredID() async throws {
    try await verify(.coldService, otherWord: false, operation: .update)
  }
  @Test func coldServiceCannotAdoptAndUpdateWithRetiredOtherWord() async throws {
    try await verify(.coldService, otherWord: true, operation: .update)
  }
  @Test func replacedSessionCannotAdoptAndUpdateMatchingRetiredID() async throws {
    try await verify(.replacedSession, otherWord: false, operation: .update)
  }
  @Test func replacedSessionCannotAdoptAndUpdateWithRetiredOtherWord() async throws {
    try await verify(.replacedSession, otherWord: true, operation: .update)
  }
  @Test func coldServiceCannotAdoptAndDeleteMatchingRetiredID() async throws {
    try await verify(.coldService, otherWord: false, operation: .destroy)
  }
  @Test func replacedSessionCannotAdoptAndDeleteMatchingRetiredID() async throws {
    try await verify(.replacedSession, otherWord: false, operation: .destroy)
  }

  @Test(arguments: [MutedKeywordOperation.update, .destroy], [false, true])
  func confirmedReplacementStillRejectsDirectRetiredIDWritesAfterReceiptClearing(
    _ operation: MutedKeywordOperation, _ replaceSession: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let original = try #require(created.value?.first)
    let originalRaw = try #require(await s.transport.words.first)
    let updated = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: original,
      owner: s.base.owner)
    #expect(updated.outcome == .confirmed(.ack))
    #expect(try await s.keywords.pending(owner: s.base.owner) == nil)
    var owner = s.base.owner
    if replaceSession { owner = try await s.base.loginAgain() }
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([owner])
    let source = LiveMutedKeywords(context: s.context, journal: journal)
    await s.transport.setWords([originalRaw])
    let requests = await s.transport.requests.count
    let writes = await s.transport.writes
    let refused = await source.change(
      operation, intent: NotificationFilterTestSystem.intent(.week), target: original, owner: owner)
    #expect(!refused.dispatched && refused.value == nil)
    #expect(await s.transport.requests.count == requests)
    #expect(await s.transport.writes == writes)
    let model = MutedKeywordsModel(source: source, owner: owner)
    await model.load()
    #expect(model.receipt == nil && model.identityConflict && !model.writable)
    #expect(model.adoptionCandidate == nil && model.currentXCandidate == nil)
  }

  @Test func retiredIDFromAnEarlierReceiptBlocksAutomaticConfirmationAndCreateAbsenceResolution()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let original = try #require(created.value?.first)
    let originalRaw = try #require(await s.transport.words.first)
    _ = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: original,
      owner: s.base.owner)
    let intent = MutedKeywordIntent(
      keyword: "SYNTHETIC-another-word", surfaces: [.notifications], excludeFollowing: false,
      duration: .forever)
    await s.transport.configure(.timeout)
    let unknown = await s.keywords.change(.create, intent: intent, target: nil, owner: s.base.owner)
    #expect(unknown.outcome == .unknown && unknown.dispatched)
    try await s.loseAcknowledgedAnswer()
    let after = await s.transport.words
    await s.transport.setWords(after + [originalRaw])
    await s.transport.configure(.none)
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    let source = LiveMutedKeywords(context: s.context, journal: journal)
    let model = MutedKeywordsModel(source: source, owner: s.base.owner)
    await model.load()
    #expect(model.identityConflict && model.receipt != nil)
    #expect(model.adoptionCandidate == nil && model.currentXCandidate == nil)
    await s.transport.setWords([originalRaw])
    await model.load()
    #expect(!model.canResolveAbsence && model.receipt != nil)
    let requests = await s.transport.requests.count
    await #expect(throws: NotificationFilterError.conflict) {
      try await source.resolve(candidateID: nil, owner: s.base.owner)
    }
    #expect(await s.transport.requests.count == requests)
    #expect(try await source.pending(owner: s.base.owner) != nil)
  }

  private func verify(_ lifecycle: Lifecycle, otherWord: Bool, operation: MutedKeywordOperation)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let original = try #require(created.value?.first)
    let originalRaw = try #require(await s.transport.words.first?.objectValue)
    await s.transport.configure(.timeout)
    let updated = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: original,
      owner: s.base.owner)
    #expect(updated.outcome == .unknown && updated.dispatched)
    try await s.loseAcknowledgedAnswer()
    var current = try #require(await s.transport.words.first?.objectValue)
    let acknowledgedID = try #require(current["id"]?.stringValue)
    #expect(acknowledgedID != original.id)
    var backend: [JSONValue]
    if otherWord {
      var retired = originalRaw
      retired["keyword"] = .string("SYNTHETIC-other-word")
      backend = [.object(current), .object(retired)]
    } else {
      current["id"] = .string(original.id)
      backend = [.object(current)]
    }
    await s.transport.setWords(backend)
    await s.transport.configure(.none)
    var owner = s.base.owner
    if lifecycle == .replacedSession { owner = try await s.base.loginAgain() }
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([owner])
    let source = LiveMutedKeywords(context: s.context, journal: journal)
    let model = MutedKeywordsModel(source: source, owner: owner)
    await model.load()
    let receipt = try #require(model.receipt)
    #expect(receipt.acknowledged?.id == acknowledgedID && receipt.oldID == original.id)
    #expect(model.identityConflict && model.adoptionCandidate == nil)
    let candidate = try #require(
      model.words.first { $0.id == (otherWord ? acknowledgedID : original.id) })
    let requests = await s.transport.requests.count
    let writes = await s.transport.writes
    await model.resolve(candidateID: candidate.id)
    #expect(await s.transport.requests.count == requests)
    #expect(try await source.pending(owner: owner) != nil)
    #expect(model.receipt != nil && !model.writable && model.currentXCandidate == nil)
    await model.change(
      operation, intent: NotificationFilterTestSystem.intent(.week), target: candidate)
    #expect(await s.transport.writes == writes)
    let direct = await source.change(
      operation, intent: NotificationFilterTestSystem.intent(.week), target: candidate, owner: owner
    )
    #expect(direct.value == nil)
    #expect(await s.transport.writes == writes)
  }
}

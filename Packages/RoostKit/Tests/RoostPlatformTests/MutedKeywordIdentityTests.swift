import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MutedKeywordIdentityTests {
  enum ReadCase: String, Sendable, CaseIterable {
    case sameID = "same-id"
    case newID = "new-id-old-absent"
    case both = "old-and-new"
    case missingID = "missing-id"
    case one = "same-keyword-one"
    case many = "same-keyword-many"
    case absent = "keyword-absent"
    case options = "wrong-options"
    case expiry = "wrong-expiry"
    case failure = "failure"
  }
  /// X's answer is the confirmation: exactly one returned word carrying the intent confirms a
  /// create or update, `"Done"`-style success confirms a deletion, and anything else leaves a
  /// receipt for a later read. Reads only ever settle that receipt; nothing is sent again.
  @Test(arguments: MutedKeywordOperation.allCasesForTests, ReadCase.allCases)
  func everyOperationIsConfirmedOnlyByAMatchingAcknowledgement(
    _ operation: MutedKeywordOperation, _ readCase: ReadCase
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    var target: MutedKeyword?
    if operation != .create {
      let created = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
      target = try #require(created.value?.first)
    }
    await s.transport.configure(
      readCase == .one ? .timeout : readCase == .failure ? .readFailure : .none)
    await s.transport.setIdentityMode(readCase.rawValue)
    let intent = NotificationFilterTestSystem.intent(.day)
    let result = await s.keywords.change(
      operation, intent: intent, target: target, owner: s.base.owner)
    let confirmed =
      operation == .destroy
      ? ![.one, .missingID].contains(readCase)
      : [.sameID, .newID, .failure].contains(readCase)
    #expect(result.outcome == (confirmed ? .confirmed(.ack) : .unknown))
    #expect(result.dispatched)
    let pending = try await s.keywords.pending(owner: s.base.owner)
    #expect((pending == nil) == confirmed)
    let writes = await s.transport.writes
    if readCase != .failure, readCase != .missingID {
      _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    }
    #expect(await s.transport.writes == writes)
  }
  @Test func independentServiceInstancesShareTheSamePreflightClaimAndCannotCreateTwice()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let secondJournal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try secondJournal.synchronize([s.base.owner])
    let second = LiveMutedKeywords(context: s.context, journal: secondJournal)
    await s.transport.arm("POST")
    let first = Task {
      await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    }
    _ = try await s.transport.held.next()
    let blocked = await second.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    // The second instance sees the first's receipt and sends nothing of its own.
    #expect(blocked.value == nil && blocked.outcome == .unknown)
    #expect(await s.transport.requests.count == 1)
    s.transport.release.release()
    #expect(await first.value.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == 1)
  }
  @Test func anotherServiceCannotTreatAnActiveDeleteAsColdRecoveryOrRetireItsReceipt() async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let seed = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let word = try #require(seed.value?.first)
    let secondJournal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try secondJournal.synchronize([s.base.owner])
    let second = LiveMutedKeywords(context: s.context, journal: secondJournal)
    await s.transport.arm("POST")
    let deletion = Task {
      await s.keywords.change(
        .destroy, intent: NotificationFilterTestSystem.intent(), target: word, owner: s.base.owner)
    }
    _ = try await s.transport.held.next()
    #expect(try await second.read(owner: s.base.owner, fresh: true).value.isEmpty)
    #expect(try secondJournal.pending(owner: s.base.owner)?.recoveryFence == nil)
    #expect(try secondJournal.pending(owner: s.base.owner) != nil)
    s.transport.release.release()
    #expect(await deletion.value.outcome == .confirmed(.ack))
    #expect(try secondJournal.pending(owner: s.base.owner) == nil)
  }

}
extension MutedKeywordOperation {
  static var allCasesForTests: [Self] { [.create, .update, .destroy] }
}

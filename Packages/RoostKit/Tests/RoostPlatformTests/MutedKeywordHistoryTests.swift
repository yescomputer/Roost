import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MutedKeywordHistoryTests {

  @Test func completeFreshReadReclaimsOnlyAbsentIdentitiesWithoutAnActiveReceipt() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(created.value?.first)
    let changed = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    #expect(changed.outcome == .confirmed(.ack))
    #expect(try await s.keywords.retiredIDs(owner: s.base.owner) == [old.id])
    let writes = await s.transport.writes
    _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    #expect(try await s.keywords.retiredIDs(owner: s.base.owner).isEmpty)
    #expect(await s.transport.writes == writes)
  }

  @Test func activeOldAndAcknowledgedIDsAndServerPresenceSurviveUnrelatedHistoryCleanup()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let created = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(created.value?.first)
    await s.transport.configure(.timeout)
    _ = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    try await s.loseAcknowledgedAnswer()
    let receipt = try #require(try await s.keywords.pending(owner: s.base.owner))
    let acknowledged = try #require(receipt.acknowledged)
    _ = try seedHistory(
      s, count: 0, pending: true,
      ids: [old.id, acknowledged.id, "SYNTHETIC-unreferenced"], receipt: receipt)
    await s.transport.configure(.none)
    _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    #expect(try await s.keywords.retiredIDs(owner: s.base.owner) == [old.id, acknowledged.id])
    #expect(try await s.keywords.pending(owner: s.base.owner) != nil)
    #expect(await s.transport.writes == 2)
  }

  @Test func lateListCannotReclaimAHistoryBucketRetiredAfterTheRequestStarted() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = try seedHistory(s, count: 0, pending: false, ids: ["SYNTHETIC-prior"])
    await s.transport.arm("keywords")
    let read = Task { try await s.keywords.read(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    let next = MutedKeywordReceipt(
      owner: s.base.owner.id, operation: .create, intent: NotificationFilterTestSystem.intent(),
      oldID: nil)
    try s.journal.claim(next, owner: s.base.owner)
    try s.journal.finish(next, owner: s.base.owner, retiring: ["SYNTHETIC-newer"])
    s.transport.release.release()
    _ = try await read.value
    #expect(
      try s.journal.retiredIDs(owner: s.base.owner) == ["SYNTHETIC-prior", "SYNTHETIC-newer"])
    _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    #expect(try s.journal.retiredIDs(owner: s.base.owner).isEmpty)
    #expect(await s.transport.writes == 0)
  }

  @Test func coalescedOlderListCannotProveAnIdentityRetiredAfterThatListIsAbsent() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.arm("keywords")
    let reader = LiveNotificationFilterReads(context: s.context)
    let first = Task { try await reader.keywords(owner: s.base.owner, fresh: false) }
    _ = try await s.transport.held.next()
    _ = try seedHistory(s, count: 0, pending: false, ids: ["SYNTHETIC-newer"])
    let requests = await s.transport.requests.count
    let stream = await s.pipeline.debugReadFlights()
    let second = Task { try await s.keywords.read(owner: s.base.owner, fresh: false) }
    try await withTestDeadline(.seconds(5)) {
      for await stats in stream { if stats.waiters == 2 { return } }
      throw TestWaitFailure.timedOut
    }
    s.transport.release.release()
    _ = try await first.value
    _ = try await second.value
    #expect(await s.transport.requests.count == requests)
    #expect(try s.journal.retiredIDs(owner: s.base.owner) == ["SYNTHETIC-newer"])
    _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    #expect(try s.journal.retiredIDs(owner: s.base.owner).isEmpty)
  }

  @Test func sessionReplacementRejectsOldCleanupAndPreservesTheOtherAccount() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = try seedHistory(s, count: 0, pending: false, ids: ["SYNTHETIC-prior"])
    let other = AccountRef(id: .init(userID: "SYNTHETIC-other-owner"), sessionGeneration: 1)
    try s.journal.synchronize([s.base.owner, other])
    let otherReceipt = MutedKeywordReceipt(
      owner: other.id, operation: .create, intent: NotificationFilterTestSystem.intent(), oldID: nil
    )
    try s.journal.claim(otherReceipt, owner: other)
    try s.journal.finish(otherReceipt, owner: other, retiring: ["SYNTHETIC-other-protected"])
    let otherFile = try #require(
      FileManager.default.contentsOfDirectory(
        at: s.base.root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first {
        (try? JSONValue.parse(Data(contentsOf: $0)).at(["account", "userID"])?.stringValue)
          == other.id.userID
      })
    let otherBytes = try Data(contentsOf: otherFile)
    await s.transport.arm("keywords")
    let oldRead = Task { try await s.keywords.read(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    let current = try await s.base.loginAgain()
    try s.journal.synchronize([current, other])
    let currentReceipt = MutedKeywordReceipt(
      owner: current.id, operation: .create, intent: NotificationFilterTestSystem.intent(),
      oldID: nil)
    try s.journal.claim(currentReceipt, owner: current)
    try s.journal.finish(currentReceipt, owner: current, retiring: ["SYNTHETIC-current"])
    s.transport.release.release()
    await #expect(throws: (any Error).self) { _ = try await oldRead.value }
    #expect(try s.journal.retiredIDs(owner: current) == ["SYNTHETIC-prior", "SYNTHETIC-current"])
    let source = LiveMutedKeywords(context: s.context, journal: s.journal)
    _ = try await source.read(owner: current, fresh: true)
    #expect(try s.journal.retiredIDs(owner: current).isEmpty)
    #expect(try Data(contentsOf: otherFile) == otherBytes)
    #expect(try s.journal.retiredIDs(owner: other) == ["SYNTHETIC-other-protected"])
    #expect(await s.transport.writes == 0)
  }

  @Test func partialListKeepsFullHistoryReadOnlyUntilACompleteRead() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let file = try seedHistory(s, count: 4_096, pending: false)
    let before = try Data(contentsOf: file)
    await s.transport.setWords([
      .object(["id": .string("SYNTHETIC-partial"), "keyword": .string("SYNTHETIC-unresolved")])
    ])
    let model = MutedKeywordsModel(source: s.keywords, owner: s.base.owner)
    await model.load()
    #expect(model.loaded && !model.failed && !model.writable)
    #expect(try Data(contentsOf: file) == before)
    let requests = await s.transport.requests.count
    await model.change(.create, intent: NotificationFilterTestSystem.intent())
    #expect(await s.transport.requests.count == requests)
    #expect(await s.transport.writes == 0)
    #expect(try Data(contentsOf: file) == before)
    await s.transport.setWords([])
    await model.load()
    #expect(model.loaded && !model.failed && model.writable)
    #expect(try s.journal.retiredIDs(owner: s.base.owner).isEmpty)
  }

  @Test func serviceReclaimsSafeHistoryBeforeSendingANewWriteAtTheCountLimit() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = try seedHistory(s, count: 4_096, pending: false)
    let changed = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    #expect(changed.outcome == .confirmed(.ack))
    #expect(try s.journal.retiredIDs(owner: s.base.owner).isEmpty)
    #expect(await s.transport.writes == 1)
  }

  @Test(arguments: [false, true])
  func failedOrCancelledListPreservesHistoryUntilASuccessfulNewRead(_ cancel: Bool) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    let file = try seedHistory(s, count: 0, pending: false, ids: ["SYNTHETIC-retained"])
    let before = try Data(contentsOf: file)
    if cancel {
      await s.transport.arm("keywords")
      let read = Task { try await s.keywords.read(owner: s.base.owner, fresh: true) }
      _ = try await s.transport.held.next()
      read.cancel()
      s.transport.release.release()
      await #expect(throws: (any Error).self) { _ = try await read.value }
    } else {
      await s.transport.setReadStatus(500)
      await #expect(throws: (any Error).self) {
        _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
      }
      await s.transport.setReadStatus(200)
    }
    #expect(try Data(contentsOf: file) == before)
    #expect(try s.journal.retiredIDs(owner: s.base.owner) == ["SYNTHETIC-retained"])
    _ = try await s.keywords.read(owner: s.base.owner, fresh: true)
    #expect(try s.journal.retiredIDs(owner: s.base.owner).isEmpty)
    #expect(await s.transport.writes == 0)
  }

  /// Writes the account's journal in the current format with the given history bucket.
  private func seedHistory(
    _ s: NotificationFilterTestSystem, count: Int, pending: Bool, ids: [String]? = nil,
    receipt supplied: MutedKeywordReceipt? = nil
  ) throws -> URL {
    let placeholder = MutedKeywordReceipt(
      owner: s.base.owner.id, operation: .create, intent: NotificationFilterTestSystem.intent(),
      oldID: nil)
    if try s.journal.pending(owner: s.base.owner) == nil {
      try s.journal.claim(placeholder, owner: s.base.owner)
    }
    let file = try #require(
      FileManager.default.contentsOfDirectory(
        at: s.base.root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil
      ).first { $0.pathExtension == "json" })
    var record = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    record["receipt"] =
      pending
      ? try JSONSerialization.jsonObject(with: JSONEncoder().encode(#require(supplied)))
      : NSNull()
    record["retirements"] = [
      [
        "sessionGeneration": s.base.owner.sessionGeneration,
        "ids": ids ?? (0..<count).map { "9" + $0.zeroPadded(toWidth: 19) },
        "revision": UUID().uuidString,
      ]
    ]
    try JSONSerialization.data(withJSONObject: record, options: .sortedKeys).write(to: file)
    return file
  }

}

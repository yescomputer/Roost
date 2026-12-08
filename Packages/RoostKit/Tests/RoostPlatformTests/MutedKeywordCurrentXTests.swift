import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct MutedKeywordCurrentXTests {
  @Test func unknownUpdateCanAcceptUniqueCurrentXSettingsWithoutSendingOrRevivingTheOldID()
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    await s.transport.setIdentityMode("wrong-options")
    let attempted = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    #expect(attempted.outcome == .unknown && attempted.dispatched)
    let unreadID = try #require(await s.transport.words.first?.at(["id"])?.stringValue)
    let beforeRecheck = await s.transport.requests.count
    await #expect(throws: (any Error).self) {
      try await s.keywords.resolve(candidateID: unreadID, owner: s.base.owner)
    }
    #expect(await s.transport.requests.count == beforeRecheck)
    await s.transport.configure(.none)
    await s.transport.setIdentityMode(nil)
    let current = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    #expect(current.id != old.id && current.options == [])
    let requests = await s.transport.requests.count
    let writes = await s.transport.writes
    try await s.keywords.resolve(candidateID: current.id, owner: s.base.owner)
    #expect(await s.transport.requests.count == requests)
    #expect(await s.transport.writes == writes)
    #expect(try await s.keywords.pending(owner: s.base.owner) == nil)
    #expect(try await s.keywords.read(owner: s.base.owner).value == [current])
    // The editor now holds X's current word; a change to it is one new write.
    let explicitNew = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.week), target: current,
      owner: s.base.owner)
    #expect(explicitNew.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == writes + 1)
  }
  @Test(arguments: ["options", "surfaces", "expiry"], [false, true])
  func freshUnknownUpdateAdoptsCurrentValuesAfterColdRecoveryOrAnAcknowledgedWrite(
    _ difference: String, _ cold: Bool
  ) async throws {
    for acknowledged in [false, true] {
      let s = try await NotificationFilterTestSystem.make()
      defer { s.base.close() }
      _ = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
      let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
      await s.transport.configure(.timeout)
      let outcome = await s.keywords.change(
        .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner
      )
      #expect(outcome.outcome == .unknown && outcome.dispatched)
      if acknowledged { try await s.loseAcknowledgedAnswer() }
      await s.transport.configure(.none)
      let raw = try #require(await s.transport.words.first?.objectValue)
      var current = raw
      switch difference {
      case "options": current["mute_options"] = .array([])
      case "surfaces": current["mute_surfaces"] = .array([.string("notifications")])
      default: current["valid_until"] = .null
      }
      await s.transport.setWords([.object(current)])
      let journal = MutedKeywordJournal(
        root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
      try journal.synchronize([s.base.owner])
      let source =
        cold
        ? LiveMutedKeywords(context: s.context, journal: journal)
        : s.keywords
      if cold {
        await #expect(throws: (any Error).self) {
          try await source.resolve(candidateID: old.id, owner: s.base.owner)
        }
      }
      let model = MutedKeywordsModel(source: source, owner: s.base.owner)
      await model.load()
      let adopted = try #require(model.currentXCandidate)
      #expect(adopted.id != old.id && model.receipt != nil)
      let requests = await s.transport.requests.count
      await model.resolve(candidateID: adopted.id)
      #expect(await s.transport.requests.count == requests)
      #expect(model.receipt == nil && model.result == nil && model.writable)
      #expect(model.words == [adopted] && model.currentXCandidate == nil)
      #expect(try await source.pending(owner: s.base.owner) == nil)
      await #expect(throws: (any Error).self) {
        try await source.resolve(candidateID: adopted.id, owner: s.base.owner)
      }
      let stale = await source.change(
        .destroy, intent: NotificationFilterTestSystem.intent(), target: old, owner: s.base.owner)
      #expect(!stale.dispatched)
      #expect(await s.transport.writes == 2)
    }
  }
  @Test(arguments: [
    "duplicate", "old-and-new", "old-other-word", "missing", "partial", "retired-old-only",
  ])
  func conflictingFreshListsKeepTheReceiptAndDoNotOfferUseCurrentX(_ conflict: String)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let oldRaw = try #require(await s.transport.words.first)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    let result = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    #expect(result.outcome == .unknown)
    try await s.loseAcknowledgedAnswer()
    await s.transport.configure(.none)
    var current = try #require(await s.transport.words.first?.objectValue)
    current["mute_options"] = .array([])
    let newID = try #require(current["id"]?.stringValue)
    var list: [JSONValue] = [.object(current)]
    switch conflict {
    case "duplicate":
      var second = current
      second["id"] = .string("SYNTHETIC-duplicate")
      list.append(.object(second))
    case "old-and-new": list.append(oldRaw)
    case "old-other-word":
      var second = try #require(oldRaw.objectValue)
      second["keyword"] = .string("SYNTHETIC-other-word")
      list.append(.object(second))
    case "missing": list = []
    case "partial":
      current["created_at"] = nil
      list = [.object(current)]
    default: list = [oldRaw]
    }
    await s.transport.setWords(list)
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    let source = LiveMutedKeywords(context: s.context, journal: journal)
    let model = MutedKeywordsModel(source: source, owner: s.base.owner)
    await model.load()
    #expect(model.receipt != nil && !model.writable && model.currentXCandidate == nil)
    let requests = await s.transport.requests.count
    await #expect(throws: (any Error).self) {
      try await source.resolve(
        candidateID: conflict == "retired-old-only" ? old.id : newID, owner: s.base.owner)
    }
    #expect(await s.transport.requests.count == requests)
    #expect(try await source.pending(owner: s.base.owner) != nil)
  }
  @Test func replacedSessionCannotRetireTheUnknownUpdateReceipt() async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    await s.transport.setIdentityMode("wrong-options")
    _ = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    await s.transport.configure(.none)
    let current = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    let pending = try await s.keywords.pending(owner: s.base.owner)
    _ = try await s.base.loginAgain()
    await #expect(throws: (any Error).self) {
      try await s.keywords.resolve(candidateID: current.id, owner: s.base.owner)
    }
    #expect(try await s.keywords.pending(owner: s.base.owner) == pending)
    #expect(await s.transport.writes == 2)
  }
  @Test(arguments: ["dispatched", "acknowledged"])
  func interruptedDispatchAndAcknowledgementReceiptsCanAdoptCurrentXAfterRelaunch(_ phase: String)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    _ = await s.keywords.change(
      .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
    let old = try #require(try await s.keywords.read(owner: s.base.owner).value.first)
    await s.transport.configure(.timeout)
    let result = await s.keywords.change(
      .update, intent: NotificationFilterTestSystem.intent(.day), target: old, owner: s.base.owner)
    #expect(result.outcome == .unknown)
    if phase == "acknowledged" { try await s.loseAcknowledgedAnswer() }
    // Synthetic filesystem boundary: the process exited before its catch could persist unknown.
    let files = try FileManager.default.contentsOfDirectory(
      at: s.base.root.appendingPathComponent("MutedKeywords"), includingPropertiesForKeys: nil)
    let file = try #require(files.first { $0.pathExtension == "json" })
    var document = try #require(JSONValue.parse(Data(contentsOf: file)).objectValue)
    var receipt = try #require(document["receipt"]?.objectValue)
    receipt["phase"] = .string(phase)
    document["receipt"] = .object(receipt)
    try JSONEncoder().encode(JSONValue.object(document)).write(to: file, options: .atomic)
    var current = try #require(await s.transport.words.first?.objectValue)
    current["mute_options"] = .array([])
    await s.transport.setWords([.object(current)])
    await s.transport.configure(.none)
    let journal = MutedKeywordJournal(
      root: try ApplicationSupportRoot.temporaryForTesting(s.base.root))
    try journal.synchronize([s.base.owner])
    let source = LiveMutedKeywords(context: s.context, journal: journal)
    let model = MutedKeywordsModel(source: source, owner: s.base.owner)
    await model.load()
    let candidate = try #require(model.currentXCandidate)
    #expect(candidate.id != old.id && model.receipt?.phase.rawValue == phase)
    let requests = await s.transport.requests.count
    await model.resolve(candidateID: candidate.id)
    #expect(await s.transport.requests.count == requests)
    #expect(try await source.pending(owner: s.base.owner) == nil)
    #expect(model.writable && model.words == [candidate])
    let stale = await source.change(
      .destroy, intent: NotificationFilterTestSystem.intent(), target: old, owner: s.base.owner)
    #expect(!stale.dispatched)
    #expect(await s.transport.writes == 2)
  }
}

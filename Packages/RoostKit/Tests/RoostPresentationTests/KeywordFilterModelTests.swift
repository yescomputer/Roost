import Foundation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostTestSupport
import Testing

@testable import RoostUI

private actor KeywordMemoryStore: FilterRuleStoring {
  private var data: [AccountID: [KeywordFilterScope: KeywordFilterList]]
  private var gate: TestSuspension?
  private var holdsReads = false
  private var refuses = false
  let entered = TestEvents<AccountRef>()
  init(_ data: [AccountID: [KeywordFilterScope: KeywordFilterList]] = [:]) { self.data = data }
  func hold(reads: Bool = false) {
    gate = TestSuspension()
    holdsReads = reads
  }
  func release() {
    gate?.release()
    gate = nil
    holdsReads = false
  }
  func refuse(_ value: Bool) { refuses = value }
  func read(owner: AccountRef) async throws -> StoredFilterRules {
    let captured = data[owner.id] ?? [:]
    if holdsReads, let gate {
      entered.send(owner)
      try await gate.wait()
    }
    return StoredFilterRules(local: [], bundles: [], unreadableSources: [], keywords: captured)
  }
  func saveKeywords(_ list: KeywordFilterList, scope: KeywordFilterScope, owner: AccountRef)
    async throws
  {
    if let gate {
      entered.send(owner)
      try await gate.wait()
    }
    if refuses { throw FilterRuleStoreError.unsupportedVersion }
    data[owner.id, default: [:]][scope] = list
  }
  func saveLocal(_ rules: [FilterRule], owner: AccountRef) async throws {}
  func saveBundle(_ bundle: VerifiedFilterBundle, owner: AccountRef) async throws {}
  func removeBundle(_ source: String, owner: AccountRef) async throws {}
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct KeywordFilterModelTests {
  let first = AccountRef(id: AccountID(userID: "first"), sessionGeneration: 1)
  let second = AccountRef(id: AccountID(userID: "second"), sessionGeneration: 1)

  @Test func explicitSaveNormalizesOnlyAfterSuccessAndPublishesBothScopesWithoutGlobalRules()
    async throws
  {
    let store = KeywordMemoryStore()
    let model = FilterRulesModel(store: store, owner: first)
    #expect(!model.filters.settled)
    try await waitForObservation { model.state == .ready }
    let oldRevision = model.filters.revision
    let feed = try KeywordFilterList(text: "feed")
    #expect(await model.saveKeywords(" feed \nfeed\n", scope: .feed, owner: first) == .saved(feed))
    #expect(model.keywordLists[.feed]?.text == "feed")
    #expect(model.filters.revision > oldRevision)
    #expect(model.filters.rules.isEmpty && model.bundles.isEmpty && model.local.isEmpty)
    #expect(model.filters.feedKeywords.matches("FEED"))
    #expect(model.filters.replyKeywords.isEmpty)
    let reply = try KeywordFilterList(text: "reply")
    #expect(await model.saveKeywords("reply", scope: .replies, owner: first) == .saved(reply))
    #expect(model.filters.feedKeywords.matches("FEED"))
    #expect(model.filters.replyKeywords.matches("REPLY"))
    let revision = model.filters.revision
    await store.refuse(true)
    #expect(await model.saveKeywords("replacement", scope: .feed, owner: first) == .failed)
    #expect(model.saveFailed && !model.saving)
    #expect(model.keywordLists[.feed] == feed && model.filters.revision == revision)
    #expect(
      await model.saveKeywords(String(repeating: "x", count: 129), scope: .feed, owner: first)
        == .invalid(.keywordTooLong(line: 1, limit: 128)))
    #expect(model.keywordLists[.feed] == feed && model.saveFailed && !model.saving)
    await store.refuse(false)
    #expect(await model.saveKeywords("\n  ", scope: .feed, owner: first) == .saved(.empty))
    #expect(model.filters.feedKeywords.isEmpty && !model.filters.replyKeywords.isEmpty)
    #expect(model.filters.revision > revision)
  }

  @Test func overlappingKeywordSavesPreserveQueueOrderAndKeepFinalValidList() async throws {
    let store = KeywordMemoryStore()
    let model = FilterRulesModel(store: store, owner: first)
    try await waitForObservation { model.state == .ready }
    await store.hold()
    let firstSave = Task { await model.saveKeywords("first-word", scope: .feed, owner: first) }
    #expect(try await store.entered.next() == first)
    let secondQueued = TestEvents<Int>()
    let secondSave = Task {
      secondQueued.send(1)
      return await model.saveKeywords("second-word", scope: .feed, owner: first)
    }
    _ = try await secondQueued.next()
    let invalidQueued = TestEvents<Int>()
    let invalidSave = Task {
      invalidQueued.send(1)
      return await model.saveKeywords(
        String(repeating: "x", count: 129), scope: .feed, owner: first)
    }
    _ = try await invalidQueued.next()
    await store.release()

    let firstList = try KeywordFilterList(text: "first-word")
    let secondList = try KeywordFilterList(text: "second-word")
    #expect(await firstSave.value == .saved(firstList))
    #expect(await secondSave.value == .saved(secondList))
    #expect(await invalidSave.value == .invalid(.keywordTooLong(line: 1, limit: 128)))
    #expect(model.keywordLists[.feed] == secondList)
    #expect(model.filters.feedKeywords.matches("SECOND-WORD"))
    #expect(!model.filters.feedKeywords.matches("first-word"))
    #expect(try await store.read(owner: first).keywords[.feed] == secondList)
    #expect(!model.saving && !model.saveFailed)
  }

  @Test func savesShareOneQueueAndLateResultsCannotCrossAccountOrSession() async throws {
    let store = KeywordMemoryStore([second.id: [.replies: try KeywordFilterList(text: "second")]])
    let model = FilterRulesModel(store: store, owner: first)
    try await waitForObservation { model.state == .ready }
    await store.hold()
    let late = Task { await model.saveKeywords("first-only", scope: .feed, owner: first) }
    #expect(try await store.entered.next() == first)
    let queued = Task { await model.saveKeywords("queued-old", scope: .replies, owner: first) }
    model.invalidate()
    let secondModel = FilterRulesModel(store: store, owner: second)
    #expect(!secondModel.filters.settled && secondModel.keywordLists.isEmpty)
    await store.release()
    #expect(await late.value == .discarded)
    #expect(await queued.value == .discarded)
    try await waitForObservation { secondModel.state == .ready }
    #expect(secondModel.filters.account == second.id && secondModel.filters.feedKeywords.isEmpty)
    #expect(secondModel.keywordLists[.replies]?.text == "second")
    #expect(try await store.read(owner: first).keywords[.feed]?.text == "first-only")
    #expect(await secondModel.saveKeywords("wrong-owner", scope: .feed, owner: first) == .discarded)
    await store.hold()
    let oldSession = Task {
      await secondModel.saveKeywords("old-session", scope: .feed, owner: second)
    }
    _ = try await store.entered.next()
    let replacement = AccountRef(id: second.id, sessionGeneration: 2)
    secondModel.invalidate()
    let replacementModel = FilterRulesModel(store: store, owner: replacement)
    await store.release()
    #expect(await oldSession.value == .discarded)
    try await waitForObservation { replacementModel.state == .ready }
    #expect(
      replacementModel.owner == replacement && replacementModel.filters.settled
        && !replacementModel.saving)
  }

  @Test func lateReadsAreDiscardedAndEachAccountWaitsForItsOwnKeywords() async throws {
    let store = KeywordMemoryStore([
      first.id: [.feed: try KeywordFilterList(text: "first-only")],
      second.id: [.replies: try KeywordFilterList(text: "second-only")],
    ])
    await store.hold(reads: true)
    let model = FilterRulesModel(store: store, owner: first)
    _ = try await store.entered.next()
    model.invalidate()
    let secondModel = FilterRulesModel(store: store, owner: second)
    #expect(!secondModel.filters.settled && secondModel.keywordLists.isEmpty)
    await store.release()
    try await waitForObservation { secondModel.state == .ready }
    #expect(secondModel.filters.account == second.id && secondModel.filters.feedKeywords.isEmpty)
    #expect(secondModel.keywordLists == [.replies: try KeywordFilterList(text: "second-only")])
    secondModel.invalidate()
    #expect(
      secondModel.keywordLists.isEmpty && secondModel.filters.feedKeywords.isEmpty
        && secondModel.filters.replyKeywords.isEmpty)
  }
}

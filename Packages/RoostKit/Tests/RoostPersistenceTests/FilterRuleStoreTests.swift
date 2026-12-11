import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

struct FilterRuleStoreTests {
  @Test @MainActor func scopedKeywordsSurviveRestartStaySeparateAndLeaveWithTheirAccount()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("keywords.store")
    let database = try await PersistenceActor.open(url: url)
    let first = try await install("first", store: database)
    let second = try await install("second", store: database)
    let store = FilterRuleStore(persistence: database)
    let feed = try KeywordFilterList(text: "剧透\n广告")
    let replies = try KeywordFilterList(text: "争吵")
    try await store.saveLocal([keyword("global", "global", order: 0)], owner: first)
    try await store.saveBundle(bundle("community-list", version: "abc123"), owner: first)
    try await store.saveKeywords(feed, scope: .feed, owner: first)
    try await store.saveKeywords(replies, scope: .replies, owner: first)
    try await store.saveKeywords(replies, scope: .feed, owner: second)
    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = FilterRuleStore(persistence: reopenedDatabase)
    let restored = try await reopened.read(owner: first)
    #expect(restored.keywords == [.feed: feed, .replies: replies])
    #expect(restored.local.map(\.id) == ["global"])
    #expect(restored.bundles.map(\.manifest.source.id) == ["community-list"])
    #expect(restored.unreadableSources.isEmpty)
    #expect(try await reopened.read(owner: second).keywords == [.feed: replies])
    for scope in KeywordFilterScope.allCases {
      await #expect(throws: FilterRuleStoreError.invalidSource) {
        try await reopened.removeBundle(scope.sourceID, owner: first)
      }
      await #expect(throws: FilterRuleStoreError.invalidSource) {
        try await reopened.saveBundle(bundle(scope.sourceID, version: "overwrite"), owner: first)
      }
    }
    await #expect(throws: PreferenceError.superseded) {
      try await reopened.saveKeywords(
        .empty, scope: .feed,
        owner: AccountRef(id: first.id, sessionGeneration: 0))
    }
    let metadata = try #require(
      try await reopenedDatabase.loadAccounts().accounts.first {
        $0.registration.id == first.id
      })
    let removal = try await reopenedDatabase.beginRemoval(
      account: first.id, expected: metadata.revision)
    try await reopenedDatabase.completeRemoval(account: first.id, expected: removal.revision)
    let returning = try await install("first", store: reopenedDatabase, generation: 2)
    #expect(try await reopened.read(owner: returning).keywords.isEmpty)
    #expect(try await reopened.read(owner: second).keywords == [.feed: replies])
  }

  @Test @MainActor func futureAndMalformedKeywordRowsArePreserved() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("future-keywords.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("owner", store: database)
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    for (scope, version, bytes) in [
      (KeywordFilterScope.feed, 3, #"{"future":true}"#), (.replies, 2, #"{"keywords":[""]}"#),
    ] {
      context.insert(
        FilterRuleRecord(
          key: owner.id.storageKey + ":" + scope.sourceID, accountKey: owner.id.storageKey,
          sourceID: scope.sourceID, formatVersion: version, payload: Data(bytes.utf8),
          revision: UUID(), updatedAt: Date()))
    }
    try context.save()
    let store = FilterRuleStore(persistence: try await PersistenceActor.open(url: url))
    let read = try await store.read(owner: owner)
    #expect(read.keywords.isEmpty)
    #expect(read.unreadableSources == ["keywords:feed", "keywords:replies"])
    for scope in KeywordFilterScope.allCases {
      await #expect(throws: FilterRuleStoreError.unsupportedVersion) {
        try await store.saveKeywords(.empty, scope: scope, owner: owner)
      }
    }
  }

  @Test @MainActor func hardLaborListSurvivesRestartStaysPerAccountAndProtectsFutureRows()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("hard-labor.store")
    let database = try await PersistenceActor.open(url: url)
    let first = try await install("first", store: database)
    let second = try await install("second", store: database)
    let store = FilterRuleStore(persistence: database)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let saved = HardLaborFilterList(enabled: true, handles: ["bot_a", "bot_b"], updatedAt: now)

    try await store.saveHardLabor(saved, owner: first)
    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = FilterRuleStore(persistence: reopenedDatabase)
    let restored = try await reopened.read(owner: first)
    #expect(restored.hardLabor == saved)
    #expect(restored.unreadableSources.isEmpty)
    #expect(try await reopened.read(owner: second).hardLabor == .initial)

    await #expect(throws: FilterRuleStoreError.invalidSource) {
      try await reopened.removeBundle(HardLaborFilterList.sourceID, owner: first)
    }
    await #expect(throws: FilterRuleStoreError.invalidSource) {
      try await reopened.saveBundle(
        bundle(HardLaborFilterList.sourceID, version: "overwrite"), owner: first)
    }
    await #expect(throws: PreferenceError.superseded) {
      try await reopened.saveHardLabor(
        .disabled, owner: AccountRef(id: first.id, sessionGeneration: 0))
    }

    let metadata = try #require(
      try await reopenedDatabase.loadAccounts().accounts.first {
        $0.registration.id == first.id
      })
    let removal = try await reopenedDatabase.beginRemoval(
      account: first.id, expected: metadata.revision)
    try await reopenedDatabase.completeRemoval(account: first.id, expected: removal.revision)
    let returning = try await install("first", store: reopenedDatabase, generation: 2)
    #expect(try await reopened.read(owner: returning).hardLabor == .initial)

    let futureContext = ModelContext(try await PersistenceActor.makeContainer(url: url))
    futureContext.insert(
      FilterRuleRecord(
        key: returning.id.storageKey + ":" + HardLaborFilterList.sourceID,
        accountKey: returning.id.storageKey, sourceID: HardLaborFilterList.sourceID,
        formatVersion: 3, payload: Data(#"{"future":true}"#.utf8),
        revision: UUID(), updatedAt: Date()))
    try futureContext.save()
    let futureStore = FilterRuleStore(persistence: try await PersistenceActor.open(url: url))
    let futureRead = try await futureStore.read(owner: returning)
    #expect(futureRead.hardLabor == .disabled)
    #expect(futureRead.unreadableSources == [HardLaborFilterList.sourceID])
    await #expect(throws: FilterRuleStoreError.unsupportedVersion) {
      try await futureStore.saveHardLabor(saved, owner: returning)
    }
  }

  private func install(_ id: String, store: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  private func keyword(_ id: String, _ text: String, order: Int) -> FilterRule {
    FilterRule(id: id, order: order, expression: FilterExpression(kind: .keyword, source: text))
  }

  private func bundle(_ source: String, version: String) -> VerifiedFilterBundle {
    let origin = FilterRuleSource(id: source, ordinal: 1)
    return VerifiedFilterBundle(
      manifest: FilterRuleBundleManifest(
        source: origin, version: version,
        resources: [
          .init(
            name: "words.txt", url: URL(string: "https://example.org/\(version)/words.txt")!,
            byteCount: 8, digest: .sha256(String(repeating: "a", count: 64)),
            format: .keywordLines)
        ]),
      rules: [
        FilterRule(
          id: "words.txt:1", source: origin, order: 0,
          expression: FilterExpression(kind: .keyword, source: "giveaway"))
      ], verifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test @MainActor
  func test_SETTINGS_08_rulesStayInTheirAccountSurviveRestartAndLeaveWithTheAccount()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("filters.store")
    let database = try await PersistenceActor.open(url: url)
    let first = try await install("100001", store: database)
    let second = try await install("100002", store: database)
    let store = FilterRuleStore(persistence: database)
    let local = [keyword("spoiler", "spoiler", order: 0), keyword("leak", "leak", order: 1)]
    try await store.saveLocal(local, owner: first)
    try await store.saveBundle(bundle("community-list", version: "abc123"), owner: first)
    try await store.saveLocal([keyword("other", "other", order: 0)], owner: second)

    let reopened = FilterRuleStore(persistence: try await PersistenceActor.open(url: url))
    let restored = try await reopened.read(owner: first)
    #expect(restored.local == local)
    #expect(restored.bundles.map(\.manifest.version) == ["abc123"])
    #expect(restored.unreadableSources.isEmpty)
    #expect(try await reopened.read(owner: second).local.map(\.id) == ["other"])
    #expect(try await reopened.read(owner: second).bundles.isEmpty)
    // Replacing a bundle keeps one row per source; removing it leaves the local list.
    try await reopened.saveBundle(bundle("community-list", version: "def456"), owner: first)
    #expect(try await reopened.read(owner: first).bundles.map(\.manifest.version) == ["def456"])
    try await reopened.removeBundle("community-list", owner: first)
    #expect(try await reopened.read(owner: first).bundles.isEmpty)
    #expect(try await reopened.read(owner: first).local == local)

    // Rules only belong to their own source row, and a stale session cannot write.
    await #expect(throws: FilterRuleStoreError.invalidSource) {
      try await reopened.saveLocal(
        [
          FilterRule(
            id: "x", source: FilterRuleSource(id: "list", ordinal: 1), order: 0,
            expression: FilterExpression(kind: .keyword, source: "x"))
        ], owner: first)
    }
    await #expect(throws: PreferenceError.superseded) {
      try await reopened.saveLocal([], owner: AccountRef(id: first.id, sessionGeneration: 0))
    }

    // Removing the account deletes its rules in the same save; the other account keeps its own.
    let database2 = try await PersistenceActor.open(url: url)
    let row = try #require(
      try await database2.loadAccounts().accounts.first { $0.registration.id == first.id })
    let plan = try await database2.beginRemoval(account: first.id, expected: row.revision)
    try await database2.completeRemoval(account: first.id, expected: plan.revision)
    let returning = try await install("100001", store: database2, generation: 2)
    let after = FilterRuleStore(persistence: database2)
    #expect(try await after.read(owner: returning).local.isEmpty)
    #expect(try await after.read(owner: second).local.map(\.id) == ["other"])
  }

  @Test @MainActor func rowsFromANewerBuildAreListedAndNeverOverwritten() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("future.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    try await FilterRuleStore(persistence: database).saveBundle(
      bundle("community-list", version: "abc123"), owner: owner)
    let bytes = Data(#"{"future":true}"#.utf8)
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    context.insert(
      FilterRuleRecord(
        key: owner.id.storageKey + ":local", accountKey: owner.id.storageKey, sourceID: "local",
        formatVersion: 2, payload: bytes, revision: UUID(), updatedAt: Date()))
    try context.save()
    let store = FilterRuleStore(persistence: try await PersistenceActor.open(url: url))
    let read = try await store.read(owner: owner)
    #expect(read.unreadableSources == ["local"])
    #expect(read.bundles.map(\.manifest.version) == ["abc123"])
    await #expect(throws: FilterRuleStoreError.unsupportedVersion) {
      try await store.saveLocal([keyword("a", "a", order: 0)], owner: owner)
    }
    let check = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let rows = try check.fetch(FetchDescriptor<FilterRuleRecord>())
    #expect(rows.first { $0.sourceID == "local" }?.payload == bytes)
  }

  @Test @MainActor func saveLocalAndSaveBundleEncodeOffMainActor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("off-main.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let localMainFlags = Mutex<[Bool]>([])
    let bundleMainFlags = Mutex<[Bool]>([])
    let store = FilterRuleStore(
      persistence: database,
      encodeLocal: { rules in
        localMainFlags.withLock { $0.append(Thread.isMainThread) }
        return try JSONEncoder().encode(rules)
      },
      encodeBundle: { bundle in
        bundleMainFlags.withLock { $0.append(Thread.isMainThread) }
        return try JSONEncoder().encode(bundle)
      })

    let localRules = [keyword("off-main", "spoiler", order: 0)]
    let verifiedBundle = bundle("community-list", version: "abc123")
    try await store.saveLocal(localRules, owner: owner)
    try await store.saveBundle(verifiedBundle, owner: owner)

    #expect(localMainFlags.withLock { $0 } == [false])
    #expect(bundleMainFlags.withLock { $0 } == [false])
    let restored = try await store.read(owner: owner)
    #expect(restored.local == localRules)
    #expect(restored.bundles.map(\.manifest.version) == ["abc123"])
  }
}

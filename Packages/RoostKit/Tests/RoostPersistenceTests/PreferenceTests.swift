import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

struct PreferenceTests {
  @Test func resetGroupsMatchSettingsPagesAndKeepVersionOneFilesReadable() throws {
    #expect(
      PreferenceGroup.allCases == [
        .account, .appearance, .postDisplay, .translation, .playback, .browsing, .posting,
      ])
    #expect(Set(PreferenceGroup.appearance.keys) == [.appearance, .accentColor, .tabBarTabs])
    #expect(
      Set(PreferenceGroup.postDisplay.keys) == [
        .textSize, .countDisplay, .showShare, .showViews,
        .readingDensity, .lineHeight, .mediaSize, .collapseLongPosts,
        .postLineLimit,
        .timelineActionArrangement, .showAuthorHandle, .showVerificationBadge,
      ])
    #expect(
      Set(PreferenceGroup.translation.keys) == [
        .previewTranslation, .automaticTranslation, .translationDisplayMode,
        .translationTargetLanguage, .translationSkipLanguages, .autoTranslateTimelinePosts,
        .autoTranslateReplies, .autoTranslateQuotes,
      ])
    #expect(PreferenceKey.previewTranslation.defaultValue == "on")
    #expect(PreferenceKey.automaticTranslation.defaultValue == "on")
    let previousChoice = PreferenceSnapshot(scope: .device, values: [.previewTranslation: "off"])
    #expect(previousChoice.value(.previewTranslation) == "off")
    let translationSettings = try PreferenceTransfer.decode(
      PreferenceTransfer.encode(
        PreferenceSnapshot(scope: .device, values: [.automaticTranslation: "off"])))
    #expect(translationSettings.values[.automaticTranslation] == "off")
    #expect(
      Set(PreferenceGroup.playback.keys) == [
        .mediaAutoplay, .videoQuality, .imageQuality, .closeVideoAtEnd, .landscapeVideoFullscreen,
      ])
    #expect(
      Set(PreferenceGroup.browsing.keys) == [
        .inAppBrowser, .automaticRefresh, .homeReselection, .homeChrome, .hideHomeComposer,
      ])
    #expect(
      Set(PreferenceGroup.posting.keys) == [
        .confirmLike, .confirmFollow, .confirmPost, .postSendDelay, .haptics,
      ])
    #expect(PreferenceKey.haptics.defaultValue == "on" && PreferenceKey.haptics.isDevice)
    #expect(PreferenceGroup.allCases.flatMap(\.keys).count == PreferenceGroup.portableKeys.count)
    // The backup page resets the account's group through its account file and every other
    // group through the device file, so each group keeps to one scope.
    #expect(PreferenceGroup.account.keys.allSatisfy { !$0.isDevice })
    let deviceKeys = PreferenceGroup.allCases.filter { $0 != .account }.flatMap(\.keys)
    #expect(deviceKeys.allSatisfy { $0.isDevice })
    let old = Data(
      #"{"format":"roost-preferences","version":1,"scope":"device","values":{"imageQuality":"original","showViews":"off","textSize":"large"}}"#
        .utf8)
    let decoded = try PreferenceTransfer.decode(old)
    #expect(decoded.values == [.imageQuality: "original", .showViews: "off", .textSize: "large"])
    let oldPosting = Data(
      #"{"format":"roost-preferences","version":1,"scope":"device","values":{"confirmLike":"on","confirmFollow":"on","confirmPost":"on","postSendDelay":"10"}}"#
        .utf8)
    let posting = try PreferenceTransfer.decode(oldPosting)
    // A file from before the haptics switch leaves it at its default.
    #expect(Set(posting.values.keys) == Set(PreferenceGroup.posting.keys).subtracting([.haptics]))
    #expect(posting.values[.postSendDelay] == "10")
  }
  private func install(_ id: String, store: PersistenceActor) async throws -> AccountRef {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    let context = UUID()
    let data = AccountMetadata(
      registration: AccountRegistration(id: account.id, loginContextID: context),
      credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(data)
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }
  @Test func portableSettingsRejectPrivateFieldsAndCommitAtomically() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("portable.store")
    let database = try await PersistenceActor.open(url: url)
    let store = PreferenceStore(persistence: database)
    _ = try await store.write("on", key: .checkUpdatesOnLaunch, scope: .device)
    let original = try await store.read(.device)
    let exported = try PreferenceTransfer.encode(original)
    let decoded = try PreferenceTransfer.decode(exported)
    #expect(decoded.values[.checkUpdatesOnLaunch] == nil)
    #expect(decoded.values[.notificationViews] == nil)
    #expect(decoded.values[.topicExclusions] == nil)
    #expect(decoded.scope == .device)
    await #expect(throws: PreferenceError.self) {
      try await store.apply([.appearance: "dark", .textSize: "nonsense"], expected: original)
    }
    #expect(try await store.read(.device).value(.appearance) == "system")
    let changed = try await store.apply(
      [.appearance: "dark", .textSize: "large"], expected: original)
    #expect(changed.value(.appearance) == "dark" && changed.value(.textSize) == "large")
    let reopened = PreferenceStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await reopened.read(.device).value(.appearance) == "dark")
    #expect(try await reopened.read(.device).value(.textSize) == "large")
    #expect(try await store.read(.device).value(.checkUpdatesOnLaunch) == "on")
    _ = try await store.write("extraLarge", key: .textSize, scope: .device)
    await #expect(throws: PreferenceError.self) {
      try await store.apply([.appearance: "system", .textSize: "standard"], expected: changed)
    }
    #expect(try await store.read(.device).value(.appearance) == "dark")
    #expect(try await store.read(.device).value(.textSize) == "extraLarge")
  }

  @Test func accountTransferRequiresExplicitMatchingOwnerAndKeepsOtherAccount() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("portable-a", store: database)
    let b = try await install("portable-b", store: database)
    let store = PreferenceStore(persistence: database)
    let before = try await store.read(.account(a.id), owner: a)
    await #expect(throws: PreferenceError.self) {
      try await store.apply([.replySort: "recent"], expected: before, owner: b)
    }
    let changed = try await store.apply([.replySort: "recent"], expected: before, owner: a)
    #expect(changed.value(.replySort) == "recent")
    #expect(try await store.read(.account(b.id), owner: b).value(.replySort) == "relevance")
    let bytes = try PreferenceTransfer.encode(changed)
    #expect(!String(decoding: bytes, as: UTF8.self).contains("portable-a"))
    let future = AccountRef(id: a.id, sessionGeneration: 2)
    await store.synchronize(future)
    await #expect(throws: PreferenceError.self) {
      try await store.apply([.replySort: "likes"], expected: changed, owner: a)
    }
  }

  @Test func transferFileChecksFormatTypesScopesAndSize() throws {
    func file(_ values: [String: Any], version: Int = 1) throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "format": "roost-preferences", "version": version,
        "scope": "device", "values": values,
      ])
    }
    #expect(throws: (any Error).self) {
      try PreferenceTransfer.decode(file(["checkUpdatesOnLaunch": "on"]))
    }
    #expect(throws: (any Error).self) {
      try PreferenceTransfer.decode(file(["appearance": "dark"], version: 2))
    }
    #expect(throws: (any Error).self) { try PreferenceTransfer.decode(file(["showViews": true])) }
    #expect(throws: (any Error).self) {
      try PreferenceTransfer.decode(file(["replySort": "recent"]))
    }
    #expect(throws: (any Error).self) { try PreferenceTransfer.decode(Data(count: 65_537)) }
    let parsed = try PreferenceTransfer.decode(
      file(["futureOption": "unknown", "appearance": "dark"]))
    #expect(parsed.ignoredCount == 1 && parsed.values == [.appearance: "dark"])
  }

  @Test func deviceAndAccountPreferencesSurviveRestartWithoutCrossingScopes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("preferences.store")
    let database = try await PersistenceActor.open(url: url)
    let a = try await install("A", store: database)
    let b = try await install("B", store: database)
    let store = PreferenceStore(persistence: database)
    _ = try await store.write("dark", key: .appearance, scope: .device)
    _ = try await store.write("on", key: .checkUpdatesOnLaunch, scope: .device)
    _ = try await store.write("latest", key: .homeSort, scope: .account(a.id), owner: a)
    _ = try await store.write("people", key: .searchFilter, scope: .account(b.id), owner: b)
    let exclusions = try #require(TopicExclusions(["SYNTHETIC-B", "SYNTHETIC-A"]))
    _ = try await store.write(
      exclusions.storedValue, key: .topicExclusions, scope: .account(a.id), owner: a)
    let reopened = PreferenceStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await reopened.read(.device).value(.appearance) == "dark")
    #expect(try await reopened.read(.device).value(.checkUpdatesOnLaunch) == "on")
    #expect(try await reopened.read(.account(a.id), owner: a).value(.homeSort) == "latest")
    #expect(try await reopened.read(.account(b.id), owner: b).value(.homeSort) == "ranked")
    #expect(try await reopened.read(.account(b.id), owner: b).value(.searchFilter) == "people")
    #expect(
      try await reopened.read(.account(a.id), owner: a).value(.topicExclusions)
        == exclusions.storedValue)
    #expect(try await reopened.read(.account(b.id), owner: b).value(.topicExclusions) == "[]")
    _ = try await reopened.write("[]", key: .topicExclusions, scope: .account(a.id), owner: a)
    let reset = PreferenceStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await reset.read(.account(a.id), owner: a).value(.topicExclusions) == "[]")
    await #expect(throws: PreferenceError.self) {
      try await store.write("light", key: .appearance, scope: .account(a.id), owner: a)
    }
    await #expect(throws: PreferenceError.self) { try await store.read(.account(a.id), owner: b) }
  }

  @Test @MainActor func invalidTypedValuesFallbackButFutureFormatsAndUnknownKeysArePreserved()
    async throws
  {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let context = ModelContext(container)
    context.insert(
      PreferenceRecord(
        key: "device:appearance", scope: "device", name: "appearance", formatVersion: 1,
        payload: Data("\"false\"".utf8)))
    context.insert(
      PreferenceRecord(
        key: "device:textSize", scope: "device", name: "textSize", formatVersion: 1,
        payload: Data("false".utf8)))
    context.insert(
      PreferenceRecord(
        key: "device:checkUpdatesOnLaunch", scope: "device", name: "checkUpdatesOnLaunch",
        formatVersion: 1,
        payload: Data("false".utf8)))
    let future = Data("{\"future\":true}".utf8)
    context.insert(
      PreferenceRecord(
        key: "device:imageQuality", scope: "device", name: "imageQuality", formatVersion: 2,
        payload: future))
    context.insert(
      PreferenceRecord(
        key: "device:unknown", scope: "device", name: "unknown", formatVersion: 7, payload: future))
    try context.save()
    let store = PreferenceStore(persistence: PersistenceActor(modelContainer: container))
    let read = try await store.read(.device)
    #expect(read.value(.appearance) == "system")
    #expect(read.value(.textSize) == "standard")
    #expect(read.value(.imageQuality) == "auto")
    #expect(read.issues.count == 4)
    #expect(
      read.issues.contains(PreferenceIssue(key: .checkUpdatesOnLaunch, reason: .invalidValue)))
    #expect(!read.canWrite(.imageQuality))
    await #expect(throws: PreferenceError.self) {
      try await store.write("original", key: .imageQuality, scope: .device)
    }
    #expect(
      try await store.write("dark", key: .appearance, scope: .device).value(.appearance) == "dark")
    let fresh = ModelContext(container)
    let rows = try fresh.fetch(FetchDescriptor<PreferenceRecord>())
    #expect(rows.first { $0.name == "unknown" }?.payload == future)
    #expect(rows.first { $0.name == "imageQuality" }?.payload == future)
    #expect(rows.count == 5)
  }

  @Test func removalDeletesOnlyAccountPreferencesAndLateWritesCannotRecreateThem() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("A", store: database)
    let b = try await install("B", store: database)
    let store = PreferenceStore(persistence: database)
    _ = try await store.write("large", key: .textSize, scope: .device)
    _ = try await store.write("latest", key: .homeSort, scope: .account(a.id), owner: a)
    _ = try await store.write("videos", key: .searchFilter, scope: .account(b.id), owner: b)
    for owner in [a, b] {
      _ = try await store.write(
        #"["SYNTHETIC-TOPIC"]"#, key: .topicExclusions, scope: .account(owner.id), owner: owner)
    }
    let metadata = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == a.id })
    let removal = try await database.beginRemoval(account: a.id, expected: metadata.revision)
    await #expect(throws: PreferenceError.self) {
      try await store.write("ranked", key: .homeSort, scope: .account(a.id), owner: a)
    }
    await #expect(throws: PreferenceError.self) {
      try await store.write("[]", key: .topicExclusions, scope: .account(a.id), owner: a)
    }
    try await database.completeRemoval(account: a.id, expected: removal.revision)
    await #expect(throws: PreferenceError.self) { try await store.read(.account(a.id), owner: a) }
    #expect(try await store.read(.device).value(.textSize) == "large")
    #expect(try await store.read(.account(b.id), owner: b).value(.searchFilter) == "videos")
    #expect(
      try await store.read(.account(b.id), owner: b).value(.topicExclusions)
        == #"["SYNTHETIC-TOPIC"]"#)
    let newA = try await install("A", store: database)
    #expect(try await store.read(.account(a.id), owner: newA).value(.topicExclusions) == "[]")
  }

  @Test(arguments: [1, 2]) @MainActor
  func damagedTopicChoicesAreFlaggedAndFutureFormatsCannotBeReset(version: Int) async throws {
    let container = try await PersistenceActor.makeContainer(inMemory: true)
    let database = PersistenceActor(modelContainer: container)
    let owner = try await install("SYNTHETIC", store: database)
    let scope = PreferenceScope.account(owner.id)
    let context = ModelContext(container)
    let payload = try JSONEncoder().encode("not-a-collection")
    context.insert(
      PreferenceRecord(
        key: scope.storageKey + ":topicExclusions", scope: scope.storageKey,
        name: "topicExclusions", formatVersion: version, payload: payload))
    try context.save()
    let store = PreferenceStore(persistence: database)
    let snapshot = try await store.read(scope, owner: owner)
    #expect(
      snapshot.issues == [
        PreferenceIssue(
          key: .topicExclusions, reason: version == 1 ? .invalidValue : .unsupportedVersion)
      ])
    if version == 1 {
      let reset = try await store.write("[]", key: .topicExclusions, scope: scope, owner: owner)
      #expect(reset.issues.isEmpty && reset.value(.topicExclusions) == "[]")
    } else {
      await #expect(throws: PreferenceError.self) {
        try await store.write("[]", key: .topicExclusions, scope: scope, owner: owner)
      }
      let rows = try ModelContext(container).fetch(
        FetchDescriptor<PreferenceRecord>())
      #expect(rows.first { $0.name == "topicExclusions" }?.payload == payload)
    }
  }

  @Test func independentKeysDoNotLoseConcurrentChangesAndOldOwnersAreRejected() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("A", store: database)
    let store = PreferenceStore(persistence: database)
    async let first = store.write("light", key: .appearance, scope: .device)
    async let second = store.write("extraLarge", key: .textSize, scope: .device)
    async let third = store.write("original", key: .imageQuality, scope: .device)
    _ = try await (first, second, third)
    let snapshot = try await store.read(.device)
    #expect(snapshot.value(.appearance) == "light")
    #expect(snapshot.value(.textSize) == "extraLarge")
    #expect(snapshot.value(.imageQuality) == "original")
    await store.synchronize(AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: PreferenceError.self) {
      try await store.write("latest", key: .homeSort, scope: .account(owner.id), owner: owner)
    }
  }

}

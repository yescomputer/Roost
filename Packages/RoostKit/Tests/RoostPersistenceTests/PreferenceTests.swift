import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Synchronization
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

  @Test @MainActor func mainActorOperationsRunOffMainThreadAndPreserveFIFOAndPriority()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("off-main-fifo.store")
    let database = try await PersistenceActor.open(url: url)
    let a = try await install("fifo-a", store: database)
    let b = try await install("fifo-b", store: database)
    let observations = Mutex<[(isMainThread: Bool, priority: TaskPriority)]>([])
    let store = PreferenceStore(
      persistence: database,
      onExecution: { isMainThread, priority in
        observations.withLock { $0.append((isMainThread, priority)) }
      },
      onSnapshotDecode: nil)

    await store.synchronize(a)
    let initialDevice = try await store.read(.device)
    #expect(initialDevice.value(.appearance) == "system")
    let writtenDevice = try await store.write("dark", key: .appearance, scope: .device)
    #expect(writtenDevice.value(.appearance) == "dark")
    let appliedDevice = try await store.apply([.textSize: "large"], expected: writtenDevice)
    #expect(appliedDevice.value(.textSize) == "large")
    _ = try await store.write("latest", key: .homeSort, scope: .account(b.id), owner: b)
    try await store.removeAccount(b)
    #expect(try await store.read(.account(b.id), owner: b).value(.homeSort) == "ranked")

    let allNotifications = try #require(
      NotificationViews((0..<512).map { "notification-\($0)-\(UUID().uuidString)" }))
    let scope = PreferenceScope.account(a.id)
    let t1 = Task { @MainActor in
      try await store.write(
        allNotifications.storedValue, key: .notificationViews, scope: scope, owner: a)
    }
    let t2 = Task { @MainActor in
      try await store.write("latest", key: .homeSort, scope: scope, owner: a)
    }
    let t3 = Task { @MainActor in
      try await store.write("ranked", key: .homeSort, scope: scope, owner: a)
    }
    let t4 = Task { @MainActor in
      try await store.read(scope, owner: a)
    }
    let t5 = Task { @MainActor in
      await store.synchronize(AccountRef(id: a.id, sessionGeneration: 2))
    }
    let t6 = Task { @MainActor in
      try await store.write("latest", key: .homeSort, scope: scope, owner: a)
    }

    let s1 = try await t1.value
    let s2 = try await t2.value
    let s3 = try await t3.value
    let s4 = try await t4.value
    await t5.value
    await #expect(throws: PreferenceError.superseded) {
      _ = try await t6.value
    }

    #expect(s1.value(.notificationViews) == allNotifications.storedValue)
    #expect(s1.value(.homeSort) == "ranked")
    #expect(s2.value(.homeSort) == "latest")
    #expect(s3.value(.homeSort) == "ranked")
    #expect(s4 == s3)

    let observed = observations.withLock { $0 }
    #expect(!observed.isEmpty)
    #expect(observed.allSatisfy { !$0.isMainThread })

    observations.withLock { $0.removeAll() }
    let (utilityStream, utilityContinuation) =
      AsyncStream<Result<PreferenceSnapshot, any Error>>.makeStream()
    Task.detached(priority: .utility) {
      do {
        utilityContinuation.yield(.success(try await store.read(.device)))
      } catch {
        utilityContinuation.yield(.failure(error))
      }
      utilityContinuation.finish()
    }
    var utilityOutcome: Result<PreferenceSnapshot, any Error>?
    for await outcome in utilityStream {
      utilityOutcome = outcome
      break
    }
    let utilityResult = try #require(utilityOutcome)
    _ = try utilityResult.get()

    let (highStream, highContinuation) =
      AsyncStream<Result<PreferenceSnapshot, any Error>>.makeStream()
    Task.detached(priority: .high) {
      do {
        highContinuation.yield(.success(try await store.read(.device)))
      } catch {
        highContinuation.yield(.failure(error))
      }
      highContinuation.finish()
    }
    var highOutcome: Result<PreferenceSnapshot, any Error>?
    for await outcome in highStream {
      highOutcome = outcome
      break
    }
    let highResult = try #require(highOutcome)
    _ = try highResult.get()

    let priorityObserved = observations.withLock { $0 }
    #expect(priorityObserved.count == 2)
    #expect(priorityObserved.allSatisfy { !$0.isMainThread })
    #expect(priorityObserved[0].priority == .utility)
    #expect(priorityObserved[1].priority == .high)
  }

  @Test @MainActor func cancelledAndFailedOperationsDoNotBlockOrCorruptSubsequentFIFOOperations()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let executions = Mutex(0)
    let store = PreferenceStore(
      persistence: database,
      onExecution: { _, _ in executions.withLock { $0 += 1 } },
      onSnapshotDecode: nil)

    let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
    let (releaseStream, releaseContinuation) = AsyncStream<Void>.makeStream()
    let cancelled = Task { @MainActor in
      startedContinuation.yield(())
      startedContinuation.finish()
      for await _ in releaseStream { break }
      return try await store.write("dark", key: .appearance, scope: .device)
    }
    for await _ in startedStream { break }
    cancelled.cancel()
    releaseContinuation.yield(())
    releaseContinuation.finish()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelled.value
    }
    #expect(executions.withLock { $0 } == 0)

    let invalidWrite = Task { @MainActor in
      try await store.write("not-valid", key: .appearance, scope: .device)
    }
    let validWrite = Task { @MainActor in
      try await store.write("paper", key: .appearance, scope: .device)
    }
    let followUpRead = Task { @MainActor in
      try await store.read(.device)
    }
    await #expect(throws: PreferenceError.invalidValue) {
      _ = try await invalidWrite.value
    }
    let written = try await validWrite.value
    let read = try await followUpRead.value
    #expect(written.value(.appearance) == "paper")
    #expect(read == written)
  }

  @Test @MainActor
  func writeSkipsRedundantDecodeForWrittenKeyWhileValidatingUntouchedRowsAndMultiWindowVisibility()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("write-reuse.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("notif-owner", store: database)
    let scope = PreferenceScope.account(owner.id)

    let initialAll = try #require(NotificationViews((0..<64).map { "all-\($0)" }))
    let mentions = try #require(NotificationViews((0..<64).map { "mention-\($0)" }))
    let seedStore = PreferenceStore(persistence: database)
    _ = try await seedStore.write(
      initialAll.storedValue, key: .notificationViews, scope: scope, owner: owner)
    _ = try await seedStore.write(
      mentions.storedValue, key: .notificationMentionViews, scope: scope, owner: owner)

    let container = try await PersistenceActor.makeContainer(url: url)
    let context = ModelContext(container)
    context.insert(
      PreferenceRecord(
        key: scope.storageKey + ":topicExclusions", scope: scope.storageKey,
        name: "topicExclusions", formatVersion: 1, payload: Data("false".utf8)))
    context.insert(
      PreferenceRecord(
        key: scope.storageKey + ":replySort", scope: scope.storageKey,
        name: "replySort", formatVersion: 2, payload: Data(#"{"future":true}"#.utf8)))
    context.insert(
      PreferenceRecord(
        key: "wrong:searchFilter", scope: scope.storageKey,
        name: "searchFilter", formatVersion: 1, payload: try JSONEncoder().encode("latest")))
    try context.save()

    let decodedKeys = Mutex<[PreferenceKey]>([])
    let mainThreadFlags = Mutex<[Bool]>([])
    let reopened = try await PersistenceActor.open(url: url)
    let store = PreferenceStore(
      persistence: reopened,
      onExecution: { isMainThread, _ in
        mainThreadFlags.withLock { $0.append(isMainThread) }
      },
      onSnapshotDecode: { key in
        decodedKeys.withLock { $0.append(key) }
      })

    let updatedAll = initialAll.viewing(["all-64"])
    let written = try await store.write(
      updatedAll.storedValue, key: .notificationViews, scope: scope, owner: owner)

    let updateDecoded = decodedKeys.withLock { $0 }
    #expect(!updateDecoded.contains(.notificationViews))
    #expect(updateDecoded.contains(.notificationMentionViews))
    #expect(updateDecoded.contains(.topicExclusions))
    #expect(mainThreadFlags.withLock { $0 } == [false])
    #expect(written.value(.notificationViews) == updatedAll.storedValue)
    #expect(written.value(.notificationMentionViews) == mentions.storedValue)
    #expect(written.revisions[.notificationViews] != nil)
    #expect(written.revisions[.notificationMentionViews] != nil)
    #expect(
      Set(written.issues.map { "\($0.key.rawValue):\($0.reason.rawValue)" }) == [
        "topicExclusions:invalidValue",
        "replySort:unsupportedVersion",
        "searchFilter:invalidValue",
      ])

    decodedKeys.withLock { $0.removeAll() }
    let inserted = try await store.write("top", key: .communitySort, scope: scope, owner: owner)
    let insertDecoded = decodedKeys.withLock { $0 }
    #expect(!insertDecoded.contains(.communitySort))
    #expect(insertDecoded.contains(.notificationViews))
    #expect(insertDecoded.contains(.notificationMentionViews))
    #expect(inserted.value(.communitySort) == "top")
    #expect(inserted.revisions[.communitySort] != nil)

    let secondWindow = PreferenceStore(persistence: try await PersistenceActor.open(url: url))
    let readFromSecondWindow = try await secondWindow.read(scope, owner: owner)
    #expect(readFromSecondWindow.values == inserted.values)
    #expect(readFromSecondWindow.revisions == inserted.revisions)
    #expect(
      Set(readFromSecondWindow.issues.map { "\($0.key.rawValue):\($0.reason.rawValue)" })
        == Set(inserted.issues.map { "\($0.key.rawValue):\($0.reason.rawValue)" }))

    let applied = try await store.apply([.homeSort: "latest"], expected: inserted, owner: owner)
    #expect(applied.value(.homeSort) == "latest")
    #expect(applied.value(.notificationViews) == updatedAll.storedValue)
    #expect(applied.value(.communitySort) == "top")
  }

}

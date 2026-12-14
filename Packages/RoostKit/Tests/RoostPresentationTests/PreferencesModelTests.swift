import Dispatch
import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostTestSupport
import Testing

@testable import RoostUI

struct PreferencesModelTests {
  @Test(.timeLimit(.minutes(1))) @MainActor
  func timelineTypeChoicesRestoreWithoutCrossingListsAccountsOrSessions()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("filter-a", database: database)
    let b = try await install("filter-b", database: database)
    let store = PreferenceStore(persistence: database)
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    preferences.select(a)
    try await waitForObservation { preferences.accountState != .loading }
    let list = QueryIdentity(account: a.id, timeline: .list, owner: "list-a")
    let other = QueryIdentity(account: a.id, timeline: .list, owner: "list-b")
    preferences.setHiddenPostTypes([.reposts], for: list, owner: a)
    preferences.setHiddenPostTypes([.media], for: other, owner: a)
    await preferences.flush()
    let restored = PreferencesModel(store: store)
    restored.select(a)
    try await waitForObservation { restored.accountState != .loading }
    #expect(restored.hiddenPostTypes(for: list, owner: a) == [.reposts])
    #expect(restored.hiddenPostTypes(for: other, owner: a) == [.media])
    restored.select(b)
    try await waitForObservation { restored.accountState != .loading }
    restored.setHiddenPostTypes([.quotes], for: list, owner: a)
    await restored.flush()
    #expect(restored.hiddenPostTypes(for: list, owner: b).isEmpty)
    restored.select(a)
    try await waitForObservation { restored.accountState != .loading }
    #expect(restored.hiddenPostTypes(for: list, owner: a) == [.reposts])
    restored.setHiddenPostTypes([], for: list, owner: a)
    await restored.flush()
    #expect(restored.hiddenPostTypes(for: list, owner: a).isEmpty)
    #expect(restored.hiddenPostTypes(for: other, owner: a) == [.media])
  }
  @Test @MainActor func previewsUseTheSameKeySpecificNamesAsSettings() {
    #expect(preferenceValue(.homeSort, "latest") == String(localized: "Following"))
    #expect(preferenceValue(.searchFilter, "latest") == String(localized: "Latest"))
    #expect(preferenceValue(.textSize, "large") == String(localized: "Larger"))
    #expect(preferenceValue(.imageQuality, "large") == String(localized: "Large"))
    #expect(preferenceValue(.textSize, "extraLarge") == String(localized: "Largest"))
    #expect(preferenceValue(.textSize, "medium") == String(localized: "Slightly larger"))
    #expect(preferenceValue(.textSize, "larger") == String(localized: "Much larger"))
    #expect(preferenceValue(.lineHeight, "compact") == String(localized: "Tight"))
    #expect(preferenceValue(.lineHeight, "relaxed") == String(localized: "Relaxed"))
    #expect(preferenceValue(.appearance, "dim") == String(localized: "Dim"))
    #expect(preferenceValue(.appearance, "paper") == String(localized: "Paper"))
    #expect(preferenceValue(.accentColor, "system") == String(localized: "Blue"))
    #expect(preferenceValue(.accentColor, "teal") == String(localized: "Teal"))
    #expect(preferenceValue(.mediaSize, "compact") == String(localized: "Compact media"))
    // Dim and paper are pages of the dark and light schemes; the others keep the system page.
    #expect(
      AppAppearance.dim.colorScheme == AppAppearance.dark.colorScheme
        && AppAppearance.paper.colorScheme == AppAppearance.light.colorScheme)
    #expect(AppAppearance.allCases.filter { $0.pageBackground != nil } == [.dim, .paper])
  }
  private func install(_ id: String, database: PersistenceActor) async throws -> AccountRef {
    let owner = AccountRef(id: AccountID(userID: id), sessionGeneration: 1)
    let context = UUID()
    let metadata = AccountMetadata(
      registration: AccountRegistration(id: owner.id, loginContextID: context),
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(metadata)
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return owner
  }
  @Test @MainActor func transferPreviewsThenAppliesAndUndoesOneTransaction() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    let transfer = PreferenceTransferModel(preferences: preferences, owner: nil)
    try transfer.prepare([.appearance: "dark", .textSize: "large"])
    #expect(preferences.appearance == .system && transfer.preview?.values.count == 2)
    await transfer.apply()
    #expect(preferences.appearance == .dark && preferences.textSize == .large)
    #expect(transfer.applied && transfer.undo != nil)
    await transfer.undoImport()
    #expect(preferences.appearance == .system && preferences.textSize == .standard)
    try transfer.prepare([.appearance: "dark", .textSize: "large"])
    await transfer.apply()
    preferences.set(.textSize, value: "extraLarge")
    await preferences.flush()
    await transfer.undoImport()
    #expect(
      transfer.failed && preferences.textSize == .extraLarge && preferences.appearance == .dark)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func replySortDefaultsRestoreForOnlyTheirOwningAccount() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("reply-order-a", database: database)
    let b = try await install("reply-order-b", database: database)
    let store = PreferenceStore(persistence: database)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.replySort(for: a) == .relevance)
    model.set(.replySort, value: "recent", owner: a)
    await model.flush()
    let restored = PreferencesModel(store: store)
    await restored.loadDevice()
    restored.select(a)
    try await waitForObservation { restored.accountState != .loading }
    #expect(restored.replySort(for: a) == .recent)
    restored.select(b)
    try await waitForObservation { restored.accountState != .loading }
    #expect(restored.replySort(for: b) == .relevance)
    restored.set(.replySort, value: "likes", owner: a)
    await restored.flush()
    #expect(restored.replySort(for: b) == .relevance)
    restored.select(a)
    try await waitForObservation { restored.accountState != .loading }
    #expect(restored.replySort(for: a) == .recent)
  }
  @Test @MainActor func postingAndBrowsingResetsLeaveEachOthersValuesIntact() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    preferences.set(.inAppBrowser, value: "on")
    preferences.set(.hideHomeComposer, value: "on")
    preferences.set(.confirmLike, value: "on")
    preferences.set(.confirmFollow, value: "on")
    preferences.set(.confirmPost, value: "on")
    preferences.set(.postSendDelay, value: "10")
    preferences.set(.haptics, value: "off")
    await preferences.flush()
    let transfer = PreferenceTransferModel(preferences: preferences, owner: nil)
    func defaults(_ group: PreferenceGroup) -> [PreferenceKey: String] {
      Dictionary(uniqueKeysWithValues: group.keys.map { ($0, $0.defaultValue) })
    }
    try transfer.prepare(defaults(.browsing))
    await transfer.apply()
    // Hiding Home's compose buttons is on Browsing and navigation, so it resets with that page.
    #expect(
      !preferences.inAppBrowser && !preferences.hideHomeComposer && preferences.confirmLike
        && preferences.confirmFollow && preferences.confirmPost)
    #expect(preferences.postSendDelay.rawValue == "10")
    preferences.set(.inAppBrowser, value: "on")
    await preferences.flush()
    try transfer.prepare(defaults(.posting))
    #expect(Set(try #require(transfer.preview).values.keys) == Set(PreferenceGroup.posting.keys))
    await transfer.apply()
    #expect(
      preferences.inAppBrowser && !preferences.confirmLike && !preferences.confirmFollow
        && !preferences.confirmPost)
    #expect(preferences.postSendDelay == .off && preferences.haptics)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func homeReadingPreferencesRestoreWithoutCrossingAccountScopes() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("home-policy-a", database: database)
    let b = try await install("home-policy-b", database: database)
    let store = PreferenceStore(persistence: database)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.automaticRefresh && model.hideRecommendedFollows && !model.deduplicateHome)
    #expect(model.homeChrome == .titleAndTabs && model.homeReselection == .topThenRefresh)
    model.set(.automaticRefresh, value: "off")
    model.set(.homeChrome, value: "never")
    model.set(.homeReselection, value: "topThenReturn")
    model.set(.deduplicateHome, value: "on", owner: a)
    model.set(.hideRecommendedFollows, value: "off", owner: a)
    await model.flush()
    let reopened = PreferencesModel(store: store)
    await reopened.loadDevice()
    reopened.select(a)
    try await waitForObservation { reopened.accountState != .loading }
    #expect(!reopened.automaticRefresh && reopened.homeReselection == .topThenReturn)
    #expect(reopened.homeChrome == .never)
    #expect(
      reopened.readingProjection(for: a, home: true)
        == ReadingProjectionOptions(hideRecommendedFollows: false, deduplicate: true))
    #expect(!reopened.readingProjection(for: a, home: false).deduplicate)
    reopened.select(b)
    try await waitForObservation { reopened.accountState != .loading }
    #expect(reopened.readingProjection(for: b, home: true) == ReadingProjectionOptions())
    #expect(reopened.homeChrome == .never && !reopened.automaticRefresh)
  }

  @Test @MainActor func playbackPreferencesRestoreTypedDefaultsAndSavedChoices() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let store = PreferenceStore(persistence: database)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    #expect(model.mediaAutoplay == .wifi && model.videoQuality == .auto)
    #expect(!model.closeVideoAtEnd && !model.landscapeVideoFullscreen)
    model.set(.mediaAutoplay, value: "never")
    model.set(.videoQuality, value: "low")
    model.set(.closeVideoAtEnd, value: "on")
    model.set(.landscapeVideoFullscreen, value: "on")
    await model.flush()
    let restored = PreferencesModel(store: store)
    await restored.loadDevice()
    #expect(restored.mediaAutoplay == .never && restored.videoQuality == .low)
    #expect(restored.closeVideoAtEnd && restored.landscapeVideoFullscreen)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func readingDisplayPreferencesRestoreAndHiddenHomeNeverRequestsRanked() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("reading-A", database: database)
    let b = try await install("reading-B", database: database)
    let store = PreferenceStore(persistence: database)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    for key in [PreferenceKey.inAppBrowser, .showShare, .showViews, .hideHomeComposer] {
      #expect(!model.enabled(key))
      model.set(key, value: "on")
    }
    #expect(model.enabled(.automaticTranslation))
    model.set(.automaticTranslation, value: "off")
    model.setTopicExclusions(["kept-topic"], owner: a)
    model.set(.hideForYou, value: "on", owner: a)
    #expect(model.homeQuery(for: a)?.sort == "latest")
    #expect(model.homeQuery(for: a)?.excludedTopicIDs.isEmpty == true)
    await model.flush()
    let reopened = PreferencesModel(store: store)
    await reopened.loadDevice()
    reopened.select(a)
    try await waitForObservation { reopened.accountState != .loading }
    #expect(reopened.hidesForYou(for: a))
    #expect(reopened.showShare && reopened.showViews && reopened.inAppBrowser)
    #expect(reopened.previewTranslation && !reopened.automaticTranslation)
    #expect(reopened.homeSort(for: a) == .latest)
    reopened.select(b)
    #expect(reopened.homeQuery(for: b) == nil)
    try await waitForObservation { reopened.accountState != .loading }
    #expect(!reopened.hidesForYou(for: b))
    #expect(reopened.showShare)
    reopened.set(.hideForYou, value: "on", owner: a)
    #expect(!reopened.hidesForYou(for: b))
    reopened.select(a)
    try await waitForObservation { reopened.accountState != .loading }
    reopened.set(.hideForYou, value: "off", owner: a)
    await reopened.flush()
    #expect(reopened.homeQuery(for: a)?.excludedTopicIDs == ["kept-topic"])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func notificationAttentionFollowsReadsVisibleEntriesRestartAndAccountIsolation() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("attention-A", database: database)
    let b = try await install("attention-B", database: database)
    let store = PreferenceStore(persistence: database)
    let preferences = PreferencesModel(store: store)
    preferences.select(a)
    try await waitForObservation { preferences.accountState != .loading }
    let attention = NotificationAttention(owner: a)
    var state = TimelineState(query: QueryIdentity(account: a.id, timeline: .notifications))
    state.fetchedAt = Date(timeIntervalSince1970: 200)
    state.unreadEntries = ["first": true, "second": true]
    attention.update(state, owner: a)
    #expect(attention.hasNew(owner: a, preferences: preferences))
    preferences.viewedNotifications(["first", "first"], owner: a)
    #expect(attention.hasNew(owner: a, preferences: preferences))
    preferences.viewedNotifications(["second"], owner: a)
    #expect(!attention.hasNew(owner: a, preferences: preferences))
    #expect(state.unreadEntries == ["first": true, "second": true])
    await preferences.flush()
    // A late startup cache cannot replace the notification page's newer read.
    var stale = state
    stale.fetchedAt = Date(timeIntervalSince1970: 100)
    stale.unreadEntries = ["obsolete-cache": true]
    attention.update(stale, owner: a)
    #expect(!attention.hasNew(owner: a, preferences: preferences))
    let reopened = PreferencesModel(store: store)
    reopened.select(a)
    try await waitForObservation { reopened.accountState != .loading }
    #expect(!attention.hasNew(owner: a, preferences: reopened))
    state.fetchedAt = Date(timeIntervalSince1970: 300)
    state.unreadEntries["new"] = true
    attention.update(state, owner: a)
    #expect(attention.hasNew(owner: a, preferences: reopened))
    reopened.select(b)
    try await waitForObservation { reopened.accountState != .loading }
    reopened.viewedNotifications(["new"], owner: a)
    #expect(reopened.notificationViews.ids.isEmpty)
    #expect(!attention.hasNew(owner: b, preferences: reopened))
    #expect(PreferenceKey.notificationViews.accepts(.account(a.id)))
    #expect(!PreferenceKey.notificationViews.accepts(.device))
    #expect(!PreferenceKey.notificationViews.accepts("[1]"))
  }

  @Test @MainActor func quickChangesPersistTheLatestIntentWithoutReplacingOtherKeys() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    model.set(.appearance, value: "light")
    model.set(.appearance, value: "dark")
    model.set(.appearance, value: "light")
    model.set(.imageQuality, value: "original")
    await model.flush()
    #expect(model.appearance == .light)
    #expect(model.imageQuality == .original)
    #expect(model.saving == false)
    #expect(model.writeFailed == false)
    let saved = try await store.read(.device)
    #expect(saved.value(.appearance) == "light")
    #expect(saved.value(.imageQuality) == "original")
  }
  @Test(.timeLimit(.minutes(1))) @MainActor
  func changingAccountsCannotDisplayOrWriteThePreviousAccountsPreferences() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let a = try await install("A", database: database)
    let b = try await install("B", database: database)
    let store = PreferenceStore(persistence: database)
    _ = try await store.write("latest", key: .homeSort, scope: .account(a.id), owner: a)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    model.select(a)
    model.select(b)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.account == b)
    #expect(model.homeSort(for: b) == .ranked)
    #expect(!model.canWrite(.homeSort, owner: a))
    model.set(.homeSort, value: "ranked", owner: a)
    model.set(.appearance, value: "dark")
    await model.flush()
    #expect(try await store.read(.account(a.id), owner: a).value(.homeSort) == "latest")
    #expect(try await store.read(.device).value(.appearance) == "dark")
  }
}

private actor DelayedPreferences: PreferenceStoring {
  private var value = "system"
  private var pauseRead = false
  private var pauseWrite = false
  private var readWaiter: CheckedContinuation<Void, Never>?
  private var writeWaiter: CheckedContinuation<Void, Never>?
  private let events = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(8))
  func synchronize(_ owner: AccountRef) {}
  func prepare() {
    pauseRead = true
    pauseWrite = true
  }
  func started() -> AsyncStream<String> { events.stream }
  func read(_ scope: PreferenceScope, owner: AccountRef?) async -> PreferenceSnapshot {
    let result = PreferenceSnapshot(scope: scope, values: [.appearance: value])
    if pauseRead {
      pauseRead = false
      await withCheckedContinuation {
        readWaiter = $0
        events.continuation.yield("read")
      }
    }
    return result
  }
  func write(_ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?) async
    -> PreferenceSnapshot
  {
    if pauseWrite {
      pauseWrite = false
      await withCheckedContinuation {
        writeWaiter = $0
        events.continuation.yield("write")
      }
    }
    self.value = value
    return PreferenceSnapshot(scope: scope, values: [.appearance: value])
  }
  func releaseWrite() {
    writeWaiter?.resume()
    writeWaiter = nil
  }
  func releaseRead() {
    readWaiter?.resume()
    readWaiter = nil
  }
}

extension PreferencesModelTests {
  @Test(.timeLimit(.minutes(1))) @MainActor func lateReadCannotRollBackANewerSavedPreference()
    async throws
  {
    let store = DelayedPreferences()
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    await store.prepare()
    var events = await store.started().makeAsyncIterator()
    model.set(.appearance, value: "dark")
    #expect(await events.next() == "write")
    let reload = Task { await model.loadDevice() }
    #expect(await events.next() == "read")
    await store.releaseWrite()
    await model.flush()
    #expect(model.appearance == .dark)
    await store.releaseRead()
    await reload.value
    #expect(model.appearance == .dark)
    #expect(model.deviceState == .ready)
  }
}

private actor TopicPreferences: PreferenceStoring {
  private var values: [PreferenceScope: [PreferenceKey: String]] = [:]
  private var readFails = false
  private var writeFails = false
  private var issues: [PreferenceIssue] = []
  func synchronize(_ owner: AccountRef) {}
  func configure(readFails: Bool = false, writeFails: Bool = false, issues: [PreferenceIssue] = [])
  {
    self.readFails = readFails
    self.writeFails = writeFails
    self.issues = issues
  }
  func read(_ scope: PreferenceScope, owner: AccountRef?) throws -> PreferenceSnapshot {
    if readFails { throw PreferenceError.changed }
    return PreferenceSnapshot(
      scope: scope, values: values[scope] ?? [:], issues: issues)
  }
  func write(_ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?)
    throws -> PreferenceSnapshot
  {
    values[scope, default: [:]][key] = value
    // Model the uncertain outcome where persistence committed but the subsequent read failed.
    if writeFails { throw PreferenceError.changed }
    issues = []
    return try read(scope, owner: owner)
  }
}

extension PreferencesModelTests {
  @Test(.timeLimit(.minutes(1))) @MainActor
  func topicSelectionsPublishOnlyAfterSaveAndNeverCrossAccounts() async throws {
    let store = TopicPreferences()
    let model = PreferencesModel(store: store)
    let a = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let b = AccountRef(id: AccountID(userID: "B"), sessionGeneration: 1)
    model.select(a)
    #expect(model.topicExclusions(for: a) == nil)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.topicExclusions(for: a)?.ids == [])
    model.setTopicExclusions(["SYNTHETIC-B", "SYNTHETIC-A"], owner: a)
    #expect(model.topicExclusions(for: a)?.ids == [])
    await model.flush()
    #expect(model.topicExclusions(for: a)?.ids == ["SYNTHETIC-A", "SYNTHETIC-B"])
    #expect(model.homeQuery(for: a)?.excludedTopicIDs == ["SYNTHETIC-A", "SYNTHETIC-B"])
    #expect(model.homeQuery(for: b) == nil)
    model.set(.homeSort, value: "latest", owner: a)
    #expect(model.homeQuery(for: a)?.excludedTopicIDs == [])
    await model.flush()
    model.select(b)
    #expect(model.topicExclusions(for: a) == nil && model.topicExclusions(for: b) == nil)
    try await waitForObservation { model.accountState != .loading }
    model.setTopicExclusions(["SYNTHETIC-C"], owner: a)
    await model.flush()
    #expect(model.topicExclusions(for: b)?.ids == [])
    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.topicExclusions(for: a)?.ids == ["SYNTHETIC-A", "SYNTHETIC-B"])
    model.setTopicExclusions([], owner: a)
    await model.flush()
    #expect(model.topicExclusions(for: a)?.ids == [])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func uncertainTopicWriteBlocksQueriesUntilPreferencesAreReloaded() async throws {
    let store = TopicPreferences()
    let model = PreferencesModel(store: store)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    model.select(owner)
    try await waitForObservation { model.accountState != .loading }
    await store.configure(writeFails: true)
    model.setTopicExclusions(["SYNTHETIC-A"], owner: owner)
    await model.flush()
    #expect(model.writeFailed && model.topicExclusions(for: owner) == nil)
    #expect(model.homeQuery(for: owner) == nil)
    await store.configure()
    model.retryAccount()
    try await waitForObservation { model.accountState != .loading }
    #expect(model.topicExclusions(for: owner)?.ids == ["SYNTHETIC-A"])
  }

  @Test(arguments: [PreferenceIssue.Reason.invalidValue, .unsupportedVersion])
  @MainActor func topicIssuesDoNotEnableAnUnfilteredQuery(reason: PreferenceIssue.Reason)
    async throws
  {
    let store = TopicPreferences()
    await store.configure(issues: [.init(key: .topicExclusions, reason: reason)])
    let model = PreferencesModel(store: store)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    model.select(owner)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.topicExclusions(for: owner) == nil)
    #expect(model.homeQuery(for: owner) == nil)
    model.set(.homeSort, value: "latest", owner: owner)
    #expect(model.homeQuery(for: owner)?.excludedTopicIDs == [])
    #expect(model.canWrite(.topicExclusions, owner: owner) == (reason == .invalidValue))
    if reason == .invalidValue {
      model.setTopicExclusions([], owner: owner)
      await model.flush()
      #expect(model.topicExclusions(for: owner)?.ids == [])
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func failedTopicReadStaysUnavailableUntilRetrySucceeds() async throws {
    let store = TopicPreferences()
    await store.configure(readFails: true)
    let model = PreferencesModel(store: store)
    let owner = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    model.select(owner)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.accountState == .failed && model.topicExclusions(for: owner) == nil)
    #expect(!model.canWrite(.topicExclusions, owner: owner))
    await store.configure()
    model.retryAccount()
    try await waitForObservation { model.accountState != .loading }
    #expect(model.topicExclusions(for: owner)?.ids == [])
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func tabBarConfigurationPersistsValidatesAndRoundTripsThroughDeviceBackup() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    #expect(model.tabBarConfiguration == .defaultValue)

    let custom = try #require(
      TabBarConfiguration([.home, .messages, .lists, .communities]))
    model.setTabBarConfiguration(custom)
    #expect(model.tabBarConfiguration == custom)
    await model.flush()

    let encoded = try PreferenceTransfer.encode(model.transferSnapshot())
    let decoded = try PreferenceTransfer.decode(encoded)
    #expect(decoded.scope == .device)
    #expect(decoded.values[.tabBarTabs] == "home,messages,lists,communities")

    // Invalid tab configurations are rejected and cannot corrupt the current bar.
    model.set(.tabBarTabs, value: "home")
    model.set(.tabBarTabs, value: "home,home")
    model.set(.tabBarTabs, value: "home,search,notifications,bookmarks,messages,lists")
    model.set(.tabBarTabs, value: "home,me")
    #expect(model.tabBarConfiguration == custom)

    let restoredStore = PreferenceStore(
      persistence: try await PersistenceActor.open(inMemory: true))
    let restored = PreferencesModel(store: restoredStore)
    await restored.loadDevice()
    let before = try restored.transferSnapshot()
    _ = try await restored.applyTransfer(decoded.values, expected: before, owner: nil)
    #expect(restored.tabBarConfiguration == custom)
  }

  /// A bar saved or exported with a tab this version no longer has reads without it, and what
  /// is imported, read or written afterwards is the bar as it reads.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func tabBarFromAnOlderVersionDropsUnknownTabsOnImportReadAndWrite() async throws {
    let file = Data(
      #"{"format":"roost-preferences","version":1,"scope":"device","values":{"tabBarTabs":"home,search,notifications,bookmarks,me"}}"#
        .utf8)
    let imported = try PreferenceTransfer.decode(file)
    #expect(imported.values[.tabBarTabs] == "home,search,notifications,bookmarks")
    let tooFew = Data(
      #"{"format":"roost-preferences","version":1,"scope":"device","values":{"tabBarTabs":"home,me"}}"#
        .utf8)
    #expect(throws: PreferenceTransferError.invalidValue) {
      try PreferenceTransfer.decode(tooFew)
    }

    let persistence = try await PersistenceActor.open(inMemory: true)
    let store = PreferenceStore(persistence: persistence)
    // Written by an older version that still had the tab.
    let saved = try await store.write(
      "lists,me,home", key: .tabBarTabs, scope: .device)
    #expect(saved.value(.tabBarTabs) == "lists,home")
    let read = try await store.read(.device)
    #expect(read.value(.tabBarTabs) == "lists,home" && read.issues.isEmpty)
    let model = PreferencesModel(store: store)
    await model.loadDevice()
    #expect(model.tabBarConfiguration.tabs == [.lists, .home])
    let exported = try PreferenceTransfer.decode(
      PreferenceTransfer.encode(model.transferSnapshot()))
    #expect(exported.values[.tabBarTabs] == "lists,home")
    // Applying a backup stores the bar as it reads too.
    let applied = try await store.apply(
      [.tabBarTabs: "search,home,me"], expected: try await store.read(.device))
    #expect(applied.value(.tabBarTabs) == "search,home")
  }
}

private actor ProbePreferenceStore: PreferenceStoring {
  struct ReadRecord: Sendable, Equatable {
    let scope: PreferenceScope
    let owner: AccountRef?
  }

  nonisolated let readStarted = TestEvents<AccountRef>()
  nonisolated let readCancelled = TestEvents<AccountRef>()
  nonisolated let writeStarted = TestEvents<PreferenceKey>()
  private var values: [PreferenceScope: [PreferenceKey: String]]
  private var readGates: [AccountRef: TestSuspension] = [:]
  private var writeGates: [PreferenceKey: TestSuspension] = [:]
  private var failAccountReads = false
  private let onReadFinished: (@Sendable (AccountRef) -> Void)?
  private(set) var synchronizeCalls: [AccountRef] = []
  private(set) var readCalls: [ReadRecord] = []
  private(set) var events: [String] = []

  init(
    values: [PreferenceScope: [PreferenceKey: String]] = [:],
    onReadFinished: (@Sendable (AccountRef) -> Void)? = nil
  ) {
    self.values = values
    self.onReadFinished = onReadFinished
  }

  func setValue(_ value: String, for key: PreferenceKey, scope: PreferenceScope) {
    values[scope, default: [:]][key] = value
  }

  func setFailAccountReads(_ fail: Bool) {
    failAccountReads = fail
  }

  func setReadGate(_ gate: TestSuspension?, for owner: AccountRef) {
    readGates[owner] = gate
  }

  func setWriteGate(_ gate: TestSuspension?, for key: PreferenceKey) {
    writeGates[key] = gate
  }

  func synchronize(_ owner: AccountRef) async {
    synchronizeCalls.append(owner)
    events.append("sync:\(owner.id.userID):\(owner.sessionGeneration)")
  }

  func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
    readCalls.append(ReadRecord(scope: scope, owner: owner))
    if let owner {
      events.append("read:\(owner.id.userID):\(owner.sessionGeneration)")
      let snapshotBeforeGate = PreferenceSnapshot(scope: scope, values: values[scope] ?? [:])
      readStarted.send(owner)
      if let gate = readGates.removeValue(forKey: owner) {
        do {
          try await gate.wait()
        } catch is CancellationError {
          readCancelled.send(owner)
          throw CancellationError()
        }
      }
      if failAccountReads {
        throw PreferenceError.changed
      }
      onReadFinished?(owner)
      return snapshotBeforeGate
    }
    return PreferenceSnapshot(scope: scope, values: values[scope] ?? [:])
  }

  func write(
    _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?
  ) async throws -> PreferenceSnapshot {
    writeStarted.send(key)
    if let gate = writeGates.removeValue(forKey: key) {
      try await gate.wait()
    }
    values[scope, default: [:]][key] = value
    return PreferenceSnapshot(scope: scope, values: values[scope] ?? [:])
  }
}

extension PreferencesModelTests {
  @Test(.timeLimit(.minutes(1))) @MainActor
  func initialAccountLoadSharesOnceAndCompletesOffMainActorWhileMainActorIsBusy() async throws {
    let owner = AccountRef(id: AccountID(userID: "bg-initial"), sessionGeneration: 1)
    let readCompleted = DispatchSemaphore(value: 0)
    let store = ProbePreferenceStore(
      values: [.account(owner.id): [.homeSort: "latest"]],
      onReadFinished: { completedOwner in
        if completedOwner == owner { readCompleted.signal() }
      })
    let root = PreferencesModel(store: store)
    await root.loadDevice()
    let child = root.withInitialAccountLoadSharing {
      root.select(owner)
      return root.scoped(for: owner)
    }

    // Hold MainActor synchronously before yielding: both synchronize and read must start and
    // complete back-to-back on the detached background boundary without an intermediate MainActor hop.
    #expect(waitSynchronously(readCompleted) == .success)
    #expect(await store.synchronizeCalls == [owner])
    #expect(await store.readCalls.filter { $0.owner == owner }.count == 1)
    #expect(await store.events == ["sync:bg-initial:1", "read:bg-initial:1"])

    try await waitForObservation { root.accountState != .loading }
    try await waitForObservation { child.accountState != .loading }
    #expect(root.accountState == .ready && root.homeSort(for: owner) == .latest)
    #expect(child.accountState == .ready && child.homeSort(for: owner) == .latest)

    // Subsequent account writes stay independent while device preferences remain shared live.
    child.set(.homeSort, value: "ranked", owner: owner)
    child.set(.appearance, value: "dark")
    await child.flush()
    #expect(child.homeSort(for: owner) == .ranked)
    #expect(root.homeSort(for: owner) == .latest)
    #expect(root.appearance == .dark && child.appearance == .dark)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func sharedInitialLoadIsolationWhenOneWaiterSwitchesInvalidatesOrDeallocates() async throws {
    let a = AccountRef(id: AccountID(userID: "iso-a"), sessionGeneration: 1)
    let b = AccountRef(id: AccountID(userID: "iso-b"), sessionGeneration: 1)

    // 1. Root switches to another account while shared initial flight for `a` is paused:
    // child still receives `a` from the uncancelled flight while root loads `b` independently.
    do {
      let gate = TestSuspension()
      let store = ProbePreferenceStore(values: [
        .account(a.id): [.homeSort: "latest"],
        .account(b.id): [.replySort: "likes"],
      ])
      await store.setReadGate(gate, for: a)
      let root = PreferencesModel(store: store)
      let child = root.withInitialAccountLoadSharing {
        root.select(a)
        return root.scoped(for: a)
      }
      _ = try await store.readStarted.next { $0 == a }

      root.select(b)
      try await waitForObservation { root.accountState != .loading }
      #expect(root.account == b && root.replySort(for: b) == .likes)
      #expect(child.accountState == .loading)

      gate.release()
      try await waitForObservation { child.accountState != .loading }
      #expect(child.accountState == .ready && child.homeSort(for: a) == .latest)
      #expect(await store.synchronizeCalls.filter { $0 == a }.count == 1)
      #expect(await store.readCalls.filter { $0.owner == a }.count == 1)
    }

    // 2. Child invalidates (`select(nil)`) while shared flight is paused: root still completes.
    do {
      let gate = TestSuspension()
      let store = ProbePreferenceStore(values: [.account(a.id): [.homeSort: "latest"]])
      await store.setReadGate(gate, for: a)
      let root = PreferencesModel(store: store)
      let child = root.withInitialAccountLoadSharing {
        root.select(a)
        return root.scoped(for: a)
      }
      _ = try await store.readStarted.next { $0 == a }

      child.select(nil)
      #expect(child.accountState == .idle)
      gate.release()
      try await waitForObservation { root.accountState != .loading }
      #expect(root.accountState == .ready && root.homeSort(for: a) == .latest)
      #expect(child.accountState == .idle)
    }

    // 3. Child deallocates while root is still waiting: flight stays alive for root.
    do {
      let gate = TestSuspension()
      let store = ProbePreferenceStore(values: [.account(a.id): [.homeSort: "latest"]])
      await store.setReadGate(gate, for: a)
      let root = PreferencesModel(store: store)
      weak var weakChild: PreferencesModel?
      var child: PreferencesModel? = root.withInitialAccountLoadSharing {
        root.select(a)
        return root.scoped(for: a)
      }
      weakChild = child
      _ = try await store.readStarted.next { $0 == a }
      child = nil
      #expect(weakChild == nil)

      gate.release()
      try await waitForObservation { root.accountState != .loading }
      #expect(root.accountState == .ready && root.homeSort(for: a) == .latest)
    }

    // 4. Once all waiters leave (root cancels, then last child deallocates), underlying flight cancels.
    do {
      let gate = TestSuspension()
      let store = ProbePreferenceStore(values: [.account(a.id): [.homeSort: "latest"]])
      await store.setReadGate(gate, for: a)
      let root = PreferencesModel(store: store)
      weak var weakChild: PreferencesModel?
      var child: PreferencesModel? = root.withInitialAccountLoadSharing {
        root.select(a)
        return root.scoped(for: a)
      }
      weakChild = child
      _ = try await store.readStarted.next { $0 == a }
      root.select(nil)
      child = nil
      #expect(weakChild == nil)
      _ = try await store.readCancelled.next { $0 == a }
      #expect(root.accountState == .idle)
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func initialLoadSharingNeverCrossesSessionsAccountsRetriesReselectionsOrPersistedWrites()
    async throws
  {
    let aGen1 = AccountRef(id: AccountID(userID: "scope-a"), sessionGeneration: 1)
    let aGen2 = AccountRef(id: AccountID(userID: "scope-a"), sessionGeneration: 2)
    let b = AccountRef(id: AccountID(userID: "scope-b"), sessionGeneration: 1)

    // 1. Different session generations of the same AccountID never share a flight.
    do {
      let store = ProbePreferenceStore(values: [.account(aGen1.id): [.homeSort: "latest"]])
      let root = PreferencesModel(store: store)
      let childGen2 = root.withInitialAccountLoadSharing {
        root.select(aGen1)
        return root.scoped(for: aGen2)
      }
      try await waitForObservation { root.accountState != .loading }
      try await waitForObservation { childGen2.accountState != .loading }
      let syncs = await store.synchronizeCalls
      let readOwners = await store.readCalls.compactMap(\.owner)
      #expect(syncs.count == 2 && Set(syncs) == [aGen1, aGen2])
      #expect(readOwners.count == 2 && Set(readOwners) == [aGen1, aGen2])
    }

    // 2. Different accounts in the same initial batch never share a flight.
    do {
      let store = ProbePreferenceStore(values: [
        .account(aGen1.id): [.homeSort: "latest"],
        .account(b.id): [.communitySort: "top"],
      ])
      let root = PreferencesModel(store: store)
      let childB = root.withInitialAccountLoadSharing {
        root.select(aGen1)
        return root.scoped(for: b)
      }
      try await waitForObservation { root.accountState != .loading }
      try await waitForObservation { childB.accountState != .loading }
      let syncs = await store.synchronizeCalls
      let readOwners = await store.readCalls.compactMap(\.owner)
      #expect(syncs.count == 2 && Set(syncs) == [aGen1, b])
      #expect(readOwners.count == 2 && Set(readOwners) == [aGen1, b])
      #expect(root.homeSort(for: aGen1) == .latest && childB.communitySort(for: b) == .top)
    }

    // 3. A scope created outside the initial batch after a persisted write never reuses an
    // overlapping in-flight or completed load (no long-lived cache, no stale pre-write value).
    do {
      let gate = TestSuspension()
      let store = ProbePreferenceStore(values: [.account(aGen1.id): [.homeSort: "latest"]])
      await store.setReadGate(gate, for: aGen1)
      let root = PreferencesModel(store: store)
      root.withInitialAccountLoadSharing {
        root.select(aGen1)
      }
      _ = try await store.readStarted.next { $0 == aGen1 }

      // Persisted store changes while root's initial read is still paused in-flight.
      await store.setValue("ranked", for: .homeSort, scope: .account(aGen1.id))
      let lateChild = root.scoped(for: aGen1)
      try await waitForObservation { lateChild.accountState != .loading }
      #expect(lateChild.homeSort(for: aGen1) == .ranked)

      gate.release()
      try await waitForObservation { root.accountState != .loading }
      #expect(root.homeSort(for: aGen1) == .latest)
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 2)

      // After completion, another scoped child also reads fresh (no cached result).
      await store.setValue("latest", for: .homeSort, scope: .account(aGen1.id))
      let postCompletionChild = root.scoped(for: aGen1)
      try await waitForObservation { postCompletionChild.accountState != .loading }
      #expect(postCompletionChild.homeSort(for: aGen1) == .latest)
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 3)
    }

    // 4. Re-selection never shares even if wrapped in `withInitialAccountLoadSharing`.
    do {
      let store = ProbePreferenceStore(values: [.account(aGen1.id): [.homeSort: "latest"]])
      let root = PreferencesModel(store: store)
      root.select(aGen1)
      try await waitForObservation { root.accountState != .loading }
      root.select(nil)
      let child = root.withInitialAccountLoadSharing {
        root.select(aGen1)
        return root.scoped(for: aGen1)
      }
      try await waitForObservation { root.accountState != .loading }
      try await waitForObservation { child.accountState != .loading }
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 3)
    }

    // 5. Failed shared initial load transitions both waiters to `.failed`, and retries stay independent.
    do {
      let store = ProbePreferenceStore(values: [.account(aGen1.id): [.homeSort: "latest"]])
      await store.setFailAccountReads(true)
      let root = PreferencesModel(store: store)
      let child = root.withInitialAccountLoadSharing {
        root.select(aGen1)
        return root.scoped(for: aGen1)
      }
      try await waitForObservation { root.accountState != .loading }
      try await waitForObservation { child.accountState != .loading }
      #expect(root.accountState == .failed && child.accountState == .failed)
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 1)

      await store.setFailAccountReads(false)
      root.retryAccount()
      try await waitForObservation { root.accountState != .loading }
      #expect(root.accountState == .ready && root.homeSort(for: aGen1) == .latest)
      #expect(child.accountState == .failed)
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 2)

      child.retryAccount()
      try await waitForObservation { child.accountState != .loading }
      #expect(child.accountState == .ready && child.homeSort(for: aGen1) == .latest)
      #expect(await store.readCalls.filter { $0.owner == aGen1 }.count == 3)
    }
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func sharedInitialLoadPreparesNotificationViewsAcrossRootAndScopedWindows() async throws {
    let owner = AccountRef(id: AccountID(userID: "views-shared"), sessionGeneration: 1)
    let allIDs = (0..<NotificationViews.maximumCount).map { "all-\($0)" }
    let fullAll = try #require(NotificationViews(allIDs))
    let rawMentions = #"[ "mention-1", "mention-2" ]"#
    let readCompleted = DispatchSemaphore(value: 0)
    let store = ProbePreferenceStore(
      values: [
        .account(owner.id): [
          .notificationViews: fullAll.storedValue,
          .notificationMentionViews: rawMentions,
        ]
      ],
      onReadFinished: { completedOwner in
        if completedOwner == owner { readCompleted.signal() }
      })
    let root = PreferencesModel(store: store)
    let (window1, window2) = root.withInitialAccountLoadSharing {
      root.select(owner)
      return (root.scoped(for: owner), root.scoped(for: owner))
    }

    #expect(waitSynchronously(readCompleted) == .success)
    #expect(await store.synchronizeCalls == [owner])
    #expect(await store.readCalls.filter { $0.owner == owner }.count == 1)

    try await waitForObservation { root.accountState != .loading }
    try await waitForObservation { window1.accountState != .loading }
    try await waitForObservation { window2.accountState != .loading }

    for model in [root, window1, window2] {
      #expect(model.notificationViews.ids == allIDs)
      #expect(model.notificationViews.storedValue == fullAll.storedValue)
      #expect(model.notificationMentionViews.ids == ["mention-1", "mention-2"])
      #expect(model.notificationMentionViews.storedValue == rawMentions)
    }

    // Immediate incremental feedback on one scoped window stays isolated and persists via flush.
    window1.viewedNotifications(["all-4096"], owner: owner, tab: .all)
    window1.viewedNotifications(["mention-3"], owner: owner, tab: .mentions)
    #expect(window1.notificationViews.ids.first == "all-1")
    #expect(window1.notificationViews.ids.last == "all-4096")
    #expect(
      window1.notificationMentionViews.storedValue == #"["mention-1","mention-2","mention-3"]"#)
    #expect(root.notificationViews.ids.first == "all-0")
    #expect(root.notificationMentionViews.storedValue == rawMentions)

    // Invalidating a sibling window clears only that window.
    window2.select(nil)
    #expect(window2.accountState == .idle && window2.notificationViews.ids.isEmpty)
    #expect(window1.notificationViews.ids.last == "all-4096")

    await window1.flush()
    let saved = try await store.read(.account(owner.id), owner: owner)
    #expect(saved.value(.notificationViews) == window1.notificationViews.storedValue)
    #expect(saved.value(.notificationMentionViews) == #"["mention-1","mention-2","mention-3"]"#)
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func preparedNotificationViewsNeverOverwritePendingOrInFlightWritesAcrossReloadAndSwitch()
    async throws
  {
    let a = AccountRef(id: AccountID(userID: "dirty-a"), sessionGeneration: 1)
    let b = AccountRef(id: AccountID(userID: "dirty-b"), sessionGeneration: 1)
    let store = ProbePreferenceStore(values: [
      .account(a.id): [
        .notificationViews: #"["n-1"]"#,
        .notificationMentionViews: #"["m-1","m-2"]"#,
      ],
      .account(b.id): [
        .notificationViews: #"["b-1"]"#
      ],
    ])
    let model = PreferencesModel(store: store)
    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.notificationViews.ids == ["n-1"])
    #expect(model.notificationMentionViews.ids == ["m-1", "m-2"])

    // Pause the first write in-flight (`writing` phase) and reload `a` before it commits.
    let writeGate = TestSuspension()
    await store.setWriteGate(writeGate, for: .notificationViews)
    model.viewedNotifications(["n-2"], owner: a)
    #expect(model.notificationViews.ids == ["n-1", "n-2"])
    _ = try await store.writeStarted.next { $0 == .notificationViews }

    model.retryAccount()
    try await waitForObservation { model.accountState != .loading }
    #expect(model.notificationViews.ids == ["n-1", "n-2"])
    #expect(model.notificationMentionViews.ids == ["m-1", "m-2"])

    // Queue a newer write in `pending` while `writing` is still paused, then switch `a -> b -> a`.
    model.viewedNotifications(["n-3"], owner: a)
    #expect(model.notificationViews.ids == ["n-1", "n-2", "n-3"])

    model.select(b)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.notificationViews.ids == ["b-1"])
    #expect(model.notificationMentionViews.ids.isEmpty)

    model.select(a)
    try await waitForObservation { model.accountState != .loading }
    #expect(model.notificationViews.ids == ["n-1", "n-2", "n-3"])
    #expect(model.notificationMentionViews.ids == ["m-1", "m-2"])

    writeGate.release()
    await model.flush()
    #expect(model.notificationViews.ids == ["n-1", "n-2", "n-3"])
    #expect(
      try await store.read(.account(a.id), owner: a).value(.notificationViews)
        == #"["n-1","n-2","n-3"]"#)
  }
}

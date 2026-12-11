import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostPersistence
import Synchronization
import Testing

@testable import RoostUI

@MainActor struct NotificationTabPersistenceTests {
  func install(_ database: PersistenceActor) async throws -> AccountRef {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-tab-owner"), sessionGeneration: 1)
    let id = UUID()
    let metadata = AccountMetadata(
      registration: AccountRegistration(id: owner.id, loginContextID: id),
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1))
    try await database.beginLogin(account: owner.id, contextID: id)
    try await database.installLogin(metadata)
    try await database.commitLogin(contextID: id)
    try await database.finishLoginCleanup(contextID: id)
    return owner
  }
  func ready(_ model: PreferencesModel) async {
    while model.accountState == .loading { await Task.yield() }
  }
  @Test(arguments: [NotificationTab.all, .mentions])
  func viewingOneTabPreservesTheOtherBadgeAndSurvivesReopen(_ first: NotificationTab) async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install(database)
    let store = PreferenceStore(persistence: database)
    let preferences = PreferencesModel(store: store)
    preferences.select(owner)
    await ready(preferences)
    let attention = NotificationAttention(owner: owner)
    for tab in [NotificationTab.all, .mentions] {
      var state = TimelineState(
        query: QueryIdentity(account: owner.id, timeline: .notifications, child: tab.queryChild))
      state.fetchedAt = Date(timeIntervalSince1970: 200)
      state.unreadEntries = ["same-notification": true]
      attention.update(state, owner: owner)
    }
    preferences.viewedNotifications(["same-notification"], owner: owner, tab: first)
    let other: NotificationTab = first == .all ? .mentions : .all
    #expect(!attention.hasNew(owner: owner, preferences: preferences, tab: first))
    #expect(attention.hasNew(owner: owner, preferences: preferences, tab: other))
    await preferences.flush()
    let reopened = PreferencesModel(store: store)
    reopened.select(owner)
    await ready(reopened)
    #expect(reopened.notificationViews(for: first).ids == ["same-notification"])
    #expect(reopened.notificationViews(for: other).ids.isEmpty)
    let old = AccountRef(id: owner.id, sessionGeneration: 0)
    reopened.viewedNotifications(["stale"], owner: old, tab: other)
    #expect(reopened.notificationViews(for: other).ids.isEmpty)
  }
  @Test func legacyAllBytesNeverBecomeMentionViewsAndMalformedValuesAreRejected() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install(database)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    preferences.select(owner)
    await ready(preferences)
    // Fixed pre-CE17 encoding: one JSON array in the existing All key.
    preferences.set(.notificationViews, value: #"["SYNTHETIC-legacy"]"#, owner: owner)
    await preferences.flush()
    let reopened = PreferencesModel(store: PreferenceStore(persistence: database))
    reopened.select(owner)
    await ready(reopened)
    #expect(reopened.notificationViews.ids == ["SYNTHETIC-legacy"])
    #expect(reopened.notificationMentionViews.ids.isEmpty)
    #expect(!PreferenceKey.notificationMentionViews.accepts("[1]"))
    #expect(!PreferenceKey.notificationMentionViews.accepts(.device))
  }

  private actor CountingPreferenceStore: PreferenceStoring {
    private let base: PreferenceStore
    private(set) var writeKeys: [PreferenceKey] = []

    init(base: PreferenceStore) { self.base = base }

    func synchronize(_ owner: AccountRef) async { await base.synchronize(owner) }
    func read(_ scope: PreferenceScope, owner: AccountRef?) async throws -> PreferenceSnapshot {
      try await base.read(scope, owner: owner)
    }
    func write(
      _ value: String, key: PreferenceKey, scope: PreferenceScope, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      writeKeys.append(key)
      return try await base.write(value, key: key, scope: scope, owner: owner)
    }
    func apply(
      _ values: [PreferenceKey: String], expected: PreferenceSnapshot, owner: AccountRef?
    ) async throws -> PreferenceSnapshot {
      try await base.apply(values, expected: expected, owner: owner)
    }
  }

  private final class Counter: Sendable {
    let count = Mutex(0)
  }

  @Test func viewingAlreadyViewedIDsSkipsWritesAndUnrelatedPublishKeepsParsedPropertiesQuiet()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install(database)
    let counting = CountingPreferenceStore(base: PreferenceStore(persistence: database))
    let preferences = PreferencesModel(store: counting)
    await preferences.loadDevice()
    preferences.select(owner)
    await ready(preferences)

    preferences.viewedNotifications(["n-1", "n-2"], owner: owner, tab: .all)
    await preferences.flush()
    #expect(await counting.writeKeys == [.notificationViews])
    #expect(preferences.notificationViews.ids == ["n-1", "n-2"])

    // Re-viewing already-viewed IDs triggers zero writes and zero observation invalidations.
    let viewChanges = Counter()
    withObservationTracking {
      _ = preferences.notificationViews
    } onChange: {
      viewChanges.count.withLock { $0 += 1 }
    }
    preferences.viewedNotifications(["n-1", "n-2", "n-1"], owner: owner, tab: .all)
    await preferences.flush()
    #expect(await counting.writeKeys == [.notificationViews])
    #expect(viewChanges.count.withLock { $0 } == 0)

    // Unrelated preference writes do not invalidate unchanged parsed properties during publish().
    let parsedChanges = Counter()
    withObservationTracking {
      _ = preferences.notificationViews
      _ = preferences.notificationMentionViews
      _ = preferences.timelineContentFilters
      _ = preferences.topicExclusions
      _ = preferences.tabBarConfiguration
    } onChange: {
      parsedChanges.count.withLock { $0 += 1 }
    }
    preferences.set(.hideForYou, value: "on", owner: owner)
    await preferences.flush()
    #expect(parsedChanges.count.withLock { $0 } == 0)
  }

  @Test func notificationAttentionPerTabBadgeInvalidatesOnlyWhenBooleanFlips() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install(database)
    let preferences = PreferencesModel(store: PreferenceStore(persistence: database))
    preferences.select(owner)
    await ready(preferences)

    let attention = NotificationAttention(owner: owner)
    func countAllBadgeInvalidations(during action: () -> Void) -> Int {
      let hits = Counter()
      withObservationTracking {
        _ = attention.hasNew(for: .all)
      } onChange: {
        hits.count.withLock { $0 += 1 }
      }
      action()
      return hits.count.withLock { $0 }
    }

    var allState = TimelineState(
      query: QueryIdentity(
        account: owner.id, timeline: .notifications, child: NotificationTab.all.queryChild))
    allState.fetchedAt = Date(timeIntervalSince1970: 200)
    allState.unreadEntries = ["u-1": true, "u-2": true]

    // Flip false -> true invalidates once.
    #expect(
      countAllBadgeInvalidations {
        attention.update(allState, owner: owner)
        attention.sync(owner: owner, preferences: preferences)
      } == 1)
    #expect(attention.hasNew(for: .all))

    // Viewing one of two unread entries keeps hasNew == true -> 0 invalidations.
    #expect(
      countAllBadgeInvalidations {
        preferences.viewedNotifications(["u-1"], owner: owner, tab: .all)
        attention.sync(owner: owner, preferences: preferences)
      } == 0)
    #expect(attention.hasNew(for: .all))

    // Mentions tab flipping does not invalidate the All tab badge.
    var mentionsState = TimelineState(
      query: QueryIdentity(
        account: owner.id, timeline: .notifications, child: NotificationTab.mentions.queryChild))
    mentionsState.fetchedAt = Date(timeIntervalSince1970: 200)
    mentionsState.unreadEntries = ["m-1": true]
    #expect(
      countAllBadgeInvalidations {
        attention.update(mentionsState, owner: owner)
        attention.sync(owner: owner, preferences: preferences)
      } == 0)
    #expect(attention.hasNew(for: .mentions))

    // Viewing the last unread entry flips true -> false -> 1 invalidation.
    #expect(
      countAllBadgeInvalidations {
        preferences.viewedNotifications(["u-2"], owner: owner, tab: .all)
        attention.sync(owner: owner, preferences: preferences)
      } == 1)
    #expect(!attention.hasNew(for: .all))

    // Scrolling more already-read notifications keeps hasNew == false -> 0 invalidations.
    #expect(
      countAllBadgeInvalidations {
        preferences.viewedNotifications(["read-old-1"], owner: owner, tab: .all)
        attention.sync(owner: owner, preferences: preferences)
      } == 0)
  }

  @Test func notificationSourceLookupTouchesOnlyVisibleNotificationEntries() {
    let owner = AccountRef(id: AccountID(userID: "lookup-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .notifications)
    let model = TimelinePageModel()
    let rows: [TimelineEntryRow] = [
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "grouped"), pinned: false,
        children: [
          TimelineChildRow(
            id: "c1", content: .notification(AttributedString("Grouped likes"), target: nil))
        ],
        occurrences: [], notificationSources: ["wire-1", "wire-2"]),
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "single"), pinned: false,
        children: [
          TimelineChildRow(
            id: "c2", content: .notification(AttributedString("Single mention"), target: nil))
        ],
        occurrences: []),
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "label-row"), pinned: false,
        children: [TimelineChildRow(id: "c3", content: .label("Header"))],
        occurrences: []),
      TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: "offscreen"), pinned: false,
        children: [
          TimelineChildRow(
            id: "c4", content: .notification(AttributedString("Offscreen"), target: nil))
        ],
        occurrences: []),
    ]
    let visible = model.notificationSourceIDs(for: ["grouped", "label-row", "single"], in: rows)
    #expect(visible == ["wire-1", "wire-2", "single"])
    #expect(model.notificationSourceIDs(for: [], in: rows).isEmpty)
  }
}

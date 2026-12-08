import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostPersistence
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
}

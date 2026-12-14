import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct NotificationCommunityTests {
  @Test(arguments: ["Enabled", "Disabled", "MISSING", "Future"])
  func communityReaderIsOneSettingsReadAndKeepsUnknownPinnedValuesReadOnly(_ setting: String)
    async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(true)
    await s.transport.setPinned(setting == "MISSING" ? nil : setting)
    // The settings page offers only joined communities; the setting is read directly, without
    // reading the joined directory before or after it.
    let value = try await s.settings.community("SYNTHETIC-community", owner: s.base.owner)
    #expect(
      value.pinnedTweet == (setting == "Enabled" ? true : setting == "Disabled" ? false : nil))
    let requests = await s.transport.requests
    #expect(
      requests.count == 1
        && requests[0].url?.path.contains("NotificationSettingsModalQuery") == true)
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: ["Enabled", "Disabled", "MISSING", "Future"])
  func spaceValuesRemainAuditDataAndNeverAuthorizeANotificationWrite(_ setting: String) async throws
  {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(true)
    await s.transport.setSpace(setting == "MISSING" ? nil : setting)
    let value = try await s.settings.community("SYNTHETIC-community", owner: s.base.owner)
    #expect(value.pinnedTweet == true)
    #expect(value.spaceStarted == (setting == "MISSING" ? nil : setting))
    #expect(await s.transport.writes == 0)
  }
}

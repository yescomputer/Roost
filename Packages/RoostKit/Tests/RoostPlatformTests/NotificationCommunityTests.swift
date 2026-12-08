import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@MainActor @Suite(.serialized) struct NotificationCommunityTests {
  enum Membership: Sendable, CaseIterable { case member, nonmember, pending, left, unknown }
  @Test(arguments: Membership.allCases, ["Enabled", "Disabled", "MISSING", "Future"])
  func communityReaderIsOneSettingsReadAndKeepsUnknownPinnedValuesReadOnly(
    _ membership: Membership, _ setting: String
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(membership == .member)
    switch membership {
    case .pending: await s.transport.setMembershipReason("RequestPending")
    case .left: await s.transport.setMembershipReason("ViewerNotMember")
    case .unknown: await s.transport.setMembershipReason(nil)
    default: break
    }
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
  @Test func returnedCommunityNodeMustMatchTheRequestedOpaqueIdentity() {
    let payload: RoostIdentity.JSONValue = .object([
      "communityResults": .object([
        "result": .object([
          "id": .string(Data("Community:SYNTHETIC-other".utf8).base64EncodedString()),
          "notification_settings": .array([
            .object([
              "notification_type": .string("PinnedTweet"),
              "notification_setting": .string("Enabled"),
            ])
          ]),
        ])
      ])
    ])
    #expect(throws: (any Error).self) {
      try CommunityNotificationSettings.decode(payload, communityID: "SYNTHETIC-community")
    }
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

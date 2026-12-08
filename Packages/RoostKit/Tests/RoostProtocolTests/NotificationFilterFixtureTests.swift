import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct NotificationFilterFixtureTests {
  @Test(arguments: [
    "mutedkeywordslist-success-synthetic", "mutedkeywordslist-missing-synthetic",
    "mutedkeywordslist-error-synthetic", "discouragedkeywords-success-synthetic",
    "discouragedkeywords-missing-synthetic", "discouragedkeywords-error-synthetic",
    "advanced_filters-success-synthetic", "advanced_filters-missing-synthetic",
    "advanced_filters-error-synthetic", "notificationsettingsmodalquery-success-synthetic",
    "notificationsettingsmodalquery-missing-synthetic",
    "notificationsettingsmodalquery-error-synthetic",
    "communitiesmembershipsslice-success-synthetic",
    "communitiesmembershipsslice-missing-synthetic",
    "communitiesmembershipsslice-error-synthetic",
    "mutedkeywordscreate-write-success-synthetic", "mutedkeywordscreate-write-missing-synthetic",
    "mutedkeywordscreate-write-error-synthetic",
    "mutedkeywordsupdate-write-success-synthetic", "mutedkeywordsupdate-write-missing-synthetic",
    "mutedkeywordsupdate-write-error-synthetic",
    "mutedkeywordsupdate-extend-success-synthetic",
    "mutedkeywordsupdate-preserve-success-synthetic",
    "mutedkeywordsupdate-permanent-success-synthetic",
    "mutedkeywordsdestroy-write-success-synthetic", "mutedkeywordsdestroy-write-missing-synthetic",
    "mutedkeywordsdestroy-write-error-synthetic",
    "account-settings-write-success-synthetic", "account-settings-write-missing-synthetic",
    "account-settings-write-error-synthetic",
    "advanced_filters-write-success-synthetic", "advanced_filters-write-missing-synthetic",
    "advanced_filters-write-error-synthetic",
  ])
  func notificationFilterFixturesUseProductionDecoders(_ name: String) throws {
    let file = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json",
        subdirectory: "Fixtures/NotificationFilters"))
    let wrapper = try JSONValue.parse(Data(contentsOf: file))
    let payload = try #require(wrapper.at(["payload"]))
    let data = payload.at(["data"]) ?? payload
    func decode() throws {
      if name.hasPrefix("mutedkeywords") {
        _ = try MutedKeyword.list(data)
      } else if name.hasPrefix("discouragedkeywords") {
        _ = try NotificationFilterWire.discouraged(data)
      } else if name.hasPrefix("advanced_filters") {
        _ = try AdvancedNotificationFilters.decode(data)
      } else if name.hasPrefix("notificationsettingsmodalquery") {
        _ = try CommunityNotificationSettings.decode(data, communityID: "SYNTHETIC-community")
      } else if name.hasPrefix("account-settings") {
        _ = try QualityFilterSetting.parse(data)
      } else {
        _ = try JoinedCommunity.inventory(data)
      }
    }
    if name.contains("success") {
      try decode()
    } else {
      #expect(throws: (any Error).self) { try decode() }
    }
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

struct ExploreSettingsFixtureTests {
  @Test(arguments: [
    "explore-settings-success-synthetic", "explore-settings-missing-synthetic",
    "explore-settings-error-synthetic",
  ])
  func settingsFixturesUseProductionDecoder(_ name: String) throws {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/Explore"))
    let payload = try #require(JSONValue.parse(Data(contentsOf: file)).at(["payload"]))
    if name.contains("success") {
      let value = try ExploreSettings.decode(payload)
      #expect(value.places.isEmpty)
      #expect(value.useCurrentLocation && value.usePersonalizedTrends)
    } else {
      #expect(throws: ExploreError.self) { try ExploreSettings.decode(payload) }
    }
  }
}

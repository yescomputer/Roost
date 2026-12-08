import Foundation
import Testing

/// The privacy manifest ships in the app and declares the reasons for the APIs Roost uses:
/// UserDefaults for the active-account pointer (CA92.1), file timestamps for cache cleanup inside
/// the container (C617.1) and monotonic clocks for elapsed time within the app (35F9.1).
struct PrivacyManifestTests {
  @Test func manifestShipsWithTheAppAndDeclaresTheUsedReasons() throws {
    let url = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    // `format` is an out-pointer; nil asks for no format to be written.
    let plist = try unsafe PropertyListSerialization.propertyList(
      from: Data(contentsOf: url), format: nil)
    let manifest = try #require(plist as? [String: Any])
    #expect((manifest["NSPrivacyTracking"] as? Bool) == false)
    #expect((manifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)
    let types = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
    let reasons = Dictionary(
      uniqueKeysWithValues: types.compactMap { entry -> (String, [String])? in
        guard let type = entry["NSPrivacyAccessedAPIType"] as? String,
          let values = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
        else { return nil }
        return (type, values)
      })
    #expect(
      reasons == [
        "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
        "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
        "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
      ])
  }
}

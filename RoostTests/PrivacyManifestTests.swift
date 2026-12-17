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

  @Test func embeddedResourceBundleManifestsDeclareNoTrackingAndValidReasons() throws {
    let appURL = Bundle.main.bundleURL
    let enumerator = try #require(
      FileManager.default.enumerator(at: appURL, includingPropertiesForKeys: nil))
    var bundles: [URL] = []
    while let item = enumerator.nextObject() as? URL {
      if item.pathExtension == "bundle" {
        bundles.append(item)
      }
    }
    var checkedManifests: Set<String> = []
    for bundleURL in bundles {
      let manifestURL = bundleURL.appendingPathComponent("PrivacyInfo.xcprivacy")
      guard FileManager.default.fileExists(atPath: manifestURL.path) else { continue }
      checkedManifests.insert(bundleURL.lastPathComponent)
      let plist = try unsafe PropertyListSerialization.propertyList(
        from: Data(contentsOf: manifestURL), format: nil)
      let manifest = try #require(
        plist as? [String: Any], "Invalid manifest in \(bundleURL.lastPathComponent)")
      #expect(
        (manifest["NSPrivacyTracking"] as? Bool) == false,
        "\(bundleURL.lastPathComponent) must declare NSPrivacyTracking = false")
      let domains = (manifest["NSPrivacyTrackingDomains"] as? [String]) ?? []
      #expect(domains.isEmpty, "\(bundleURL.lastPathComponent) must not declare tracking domains")
      let collected = (manifest["NSPrivacyCollectedDataTypes"] as? [[String: Any]]) ?? []
      #expect(collected.isEmpty, "\(bundleURL.lastPathComponent) must not collect data")
      let types = (manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]]) ?? []
      for entry in types {
        let category = try #require(entry["NSPrivacyAccessedAPIType"] as? String)
        let reasons = try #require(entry["NSPrivacyAccessedAPITypeReasons"] as? [String])
        #expect(!category.isEmpty && !reasons.isEmpty)
      }
    }
    // GRDB ships a privacy manifest resource bundle; fail if linking drops it.
    #expect(
      checkedManifests.contains { $0.contains("GRDB") },
      "Expected GRDB privacy manifest bundle in app bundle, found: \(checkedManifests)")
  }
}

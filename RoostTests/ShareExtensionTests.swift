import Foundation
import RoostShare
import Testing

/// The share extension ships inside the app and reaches it only through the shared app group
/// container: no storyboard, one principal class, the content kinds Roost keeps, and its own
/// privacy manifest for the file timestamps it reads in that container (C617.1).
struct ShareExtensionTests {
  private func extensionBundle() throws -> Bundle {
    let plugIns = try #require(Bundle.main.builtInPlugInsURL)
    return try #require(Bundle(url: plugIns.appendingPathComponent("RoostShareExtension.appex")))
  }

  @Test func testTheExtensionShipsInsideTheAppAndAcceptsWhatRoostKeeps() throws {
    let bundle = try extensionBundle()
    let info = try #require(bundle.object(forInfoDictionaryKey: "NSExtension") as? [String: Any])
    #expect(info["NSExtensionPointIdentifier"] as? String == "com.apple.share-services")
    #expect(
      info["NSExtensionPrincipalClass"] as? String == "RoostShareExtension.ShareViewController")
    #expect(info["NSExtensionMainStoryboard"] == nil)
    let attributes = try #require(info["NSExtensionAttributes"] as? [String: Any])
    let rule = try #require(attributes["NSExtensionActivationRule"] as? [String: Any])
    #expect(rule["NSExtensionActivationSupportsText"] as? Bool == true)
    #expect(rule["NSExtensionActivationSupportsWebURLWithMaxCount"] as? Int == 1)
    #expect(rule["NSExtensionActivationSupportsImageWithMaxCount"] as? Int == 4)
    #expect(rule["NSExtensionActivationSupportsMovieWithMaxCount"] as? Int == 1)
    #expect(Set(bundle.localizations) == ["en", "zh-Hans"])
  }

  @Test func testTheExtensionDeclaresTheFileTimestampsItReads() throws {
    let bundle = try extensionBundle()
    let url = try #require(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
    // `format` is an out-pointer; nil asks for no format to be written.
    let plist = try unsafe PropertyListSerialization.propertyList(
      from: Data(contentsOf: url), format: nil)
    let manifest = try #require(plist as? [String: Any])
    #expect(manifest["NSPrivacyTracking"] as? Bool == false)
    #expect((manifest["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)
    #expect((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    let types = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
    #expect(types.count == 1)
    #expect(
      types.first?["NSPrivacyAccessedAPIType"] as? String
        == "NSPrivacyAccessedAPICategoryFileTimestamp")
    #expect(types.first?["NSPrivacyAccessedAPITypeReasons"] as? [String] == ["C617.1"])
  }

  /// The app and the extension meet only in this container; without it the extension reports
  /// that it cannot save instead of losing what was shared.
  @Test func testTheAppReachesTheSharedAppGroupContainer() throws {
    let appGroup = try #require(
      Bundle.main.object(forInfoDictionaryKey: "RoostAppGroupIdentifier") as? String)
    let extensionGroup = try #require(
      try extensionBundle().object(forInfoDictionaryKey: "RoostAppGroupIdentifier") as? String)
    #expect(appGroup.hasPrefix("group."))
    #expect(!appGroup.contains("$("))
    #expect(appGroup == extensionGroup)
    #expect(ShareInbox.appGroupIdentifier == appGroup)
    let container = try #require(
      FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup))
    #expect(FileManager.default.isWritableFile(atPath: container.path))
    #expect(ShareInbox.shared() != nil)
  }
}

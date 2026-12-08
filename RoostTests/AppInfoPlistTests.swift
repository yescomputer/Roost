import Foundation
import Testing

struct AppInfoPlistTests {
  @Test func appConfigurationPreservesMinimumPlatformAndTransportSecurity() {
    let bundle = Bundle.main
    #expect(bundle.object(forInfoDictionaryKey: "MinimumOSVersion") as? String == "18.0")
    let ats = bundle.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any]
    #expect(ats?["NSAllowsArbitraryLoads"] as? Bool != true)
    #expect(bundle.object(forInfoDictionaryKey: "UIDeviceFamily") as? [Int] == [1, 2])
    let urls = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]
    #expect(urls?.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] } == ["roost"])
    // Only gallery audio/PiP remains; system notification scheduling has been retired.
    #expect(bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] == ["audio"])
    #expect(bundle.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") == nil)
    // Saving media asks only to add to Photos, never to read the library.
    #expect(
      !(bundle.object(forInfoDictionaryKey: "NSPhotoLibraryAddUsageDescription") as? String ?? "")
        .isEmpty)
    #expect(bundle.object(forInfoDictionaryKey: "NSPhotoLibraryUsageDescription") == nil)
    // Picking Files imports copies; it does not expose the app's Documents to other apps.
    #expect(bundle.object(forInfoDictionaryKey: "UIFileSharingEnabled") as? Bool != true)
    #expect(
      bundle.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool != true)
    // Permission prompts follow the interface languages: Simplified Chinese first (D13).
    for language in ["zh-Hans", "en"] {
      let path = bundle.path(
        forResource: "InfoPlist", ofType: "strings", inDirectory: nil, forLocalization: language)
      let strings = path.flatMap { NSDictionary(contentsOfFile: $0) as? [String: String] } ?? [:]
      for key in ["NSFaceIDUsageDescription", "NSPhotoLibraryAddUsageDescription"] {
        #expect(!strings[key, default: ""].isEmpty, "\(language) \(key)")
      }
    }
  }
}

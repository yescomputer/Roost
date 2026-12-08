import Foundation
import Testing

struct PostWindowConfigurationTests {
  @Test func appManifestExplicitlyAllowsMultipleScenes() {
    let manifest =
      Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest")
      as? [String: Any]
    #expect(manifest?["UIApplicationSupportsMultipleScenes"] as? Bool == true)
    // Extra scenes share the gallery audio capability; they add no scheduler identifiers.
    #expect(
      Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] == ["audio"])
  }
}

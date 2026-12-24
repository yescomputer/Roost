import RoostDomain
import RoostIdentity
import Testing

@testable import RoostUI

@MainActor
struct SensitiveMediaPreferenceTests {
  private let owner = AccountRef(id: AccountID(userID: "me"), sessionGeneration: 1)

  @Test func sensitiveMediaShowsByDefaultAndFollowsTheSavedChoice() async throws {
    let store = PrivacyPreferencesStore()
    let root = PreferencesModel(store: store)
    await root.loadDevice()
    // The account's settings read the device's choice through its scoped preferences.
    let model = SensitiveMediaSettingsModel(
      source: nil, owner: owner, preferences: root.scoped(for: owner))
    #expect(model.settings(for: owner)?.showsOnDevice == true)

    root.set(.showSensitiveMedia, value: "off")
    for _ in 0..<200 where root.showSensitiveMedia || root.saving {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(!root.saving && !root.writeFailed)
    #expect(model.settings(for: owner)?.showsOnDevice == false)

    let reopened = PreferencesModel(store: store)
    await reopened.loadDevice()
    #expect(!reopened.showSensitiveMedia)
  }

  @Test func anotherAccountOrAnEndedSessionGetsNoSettings() {
    let model = SensitiveMediaSettingsModel(
      source: nil, owner: owner, preferences: PreferencesModel(store: PrivacyPreferencesStore()))
    #expect(
      model.settings(for: AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)) == nil)
    model.invalidate()
    #expect(model.settings(for: owner) == nil)
  }
}

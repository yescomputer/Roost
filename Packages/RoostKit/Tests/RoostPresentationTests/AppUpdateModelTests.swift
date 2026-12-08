import Foundation
import RoostDomain
import RoostLive
import RoostPersistence
import Testing

@testable import RoostUI

private actor CountingUpdateChecker: AppUpdateChecking {
  private(set) var calls = 0
  var outcome: AppUpdateCheckOutcome

  init(outcome: AppUpdateCheckOutcome) {
    self.outcome = outcome
  }

  func setOutcome(_ outcome: AppUpdateCheckOutcome) {
    self.outcome = outcome
  }

  func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome {
    calls += 1
    return outcome
  }
}

struct AppUpdateModelTests {
  @Test @MainActor func manualCheckPublishesOutcomeAndAlertsOnlyOnNewerRelease() async throws {
    let release = AppReleaseInfo(
      version: try #require(AppVersion("1.2.0")),
      tagName: "v1.2.0",
      releaseURL: URL(string: "https://github.com/yescomputer/Roost/releases/tag/v1.2.0")!)
    let checker = CountingUpdateChecker(outcome: .upToDate(currentVersion: "1.0"))
    let model = AppUpdateModel(checker: checker, currentVersion: "1.0")

    #expect(model.displayVersion == "V1.0")
    await model.checkManually()
    #expect(model.lastOutcome == .upToDate(currentVersion: "1.0"))
    #expect(model.manualAlertRelease == nil)
    #expect(model.launchAlertRelease == nil)

    await checker.setOutcome(.updateAvailable(release))
    await model.checkManually()
    #expect(model.lastOutcome == .updateAvailable(release))
    #expect(model.manualAlertRelease == release)
    #expect(model.launchAlertRelease == nil)
    #expect(await checker.calls == 2)
  }

  @Test @MainActor func launchCheckHonorsPreferenceRunsOnceAndStaysSilentOnFailure() async throws {
    let store = PreferenceStore(persistence: try await PersistenceActor.open(inMemory: true))
    let preferences = PreferencesModel(store: store)
    await preferences.loadDevice()
    #expect(!preferences.checkUpdatesOnLaunch)

    let release = AppReleaseInfo(
      version: try #require(AppVersion("1.3.0")),
      tagName: "v1.3.0",
      releaseURL: URL(string: "https://github.com/yescomputer/Roost/releases/tag/v1.3.0")!)
    let disabledChecker = CountingUpdateChecker(outcome: .updateAvailable(release))
    let disabledModel = AppUpdateModel(checker: disabledChecker, currentVersion: "1.0")
    await disabledModel.checkOnLaunchIfEnabled(preferences)
    #expect(await disabledChecker.calls == 0)
    #expect(!disabledModel.hasCheckedOnLaunch)

    preferences.set(.checkUpdatesOnLaunch, value: "on")
    await preferences.flush()
    #expect(preferences.checkUpdatesOnLaunch)

    let restored = PreferencesModel(store: store)
    await restored.loadDevice()
    #expect(restored.checkUpdatesOnLaunch)

    let failingChecker = CountingUpdateChecker(outcome: .failed(.network))
    let failingModel = AppUpdateModel(checker: failingChecker, currentVersion: "1.0")
    await failingModel.checkOnLaunchIfEnabled(restored)
    #expect(await failingChecker.calls == 1)
    #expect(failingModel.hasCheckedOnLaunch)
    #expect(failingModel.lastOutcome == nil)
    #expect(failingModel.launchAlertRelease == nil)
    await failingModel.checkOnLaunchIfEnabled(restored)
    #expect(await failingChecker.calls == 1)

    let availableChecker = CountingUpdateChecker(outcome: .updateAvailable(release))
    let availableModel = AppUpdateModel(checker: availableChecker, currentVersion: "1.0")
    await availableModel.checkOnLaunchIfEnabled(restored)
    #expect(await availableChecker.calls == 1)
    #expect(availableModel.launchAlertRelease == release)
    #expect(availableModel.manualAlertRelease == nil)
    #expect(availableModel.lastOutcome == .updateAvailable(release))
  }
}

public import Foundation
public import Observation
public import RoostDomain

@MainActor @Observable
public final class AppUpdateModel {
  public private(set) var checking = false
  public private(set) var lastOutcome: AppUpdateCheckOutcome?
  public var manualAlertRelease: AppReleaseInfo?
  public var launchAlertRelease: AppReleaseInfo?
  public private(set) var hasCheckedOnLaunch = false
  public let currentVersion: String
  public let buildNumber: String?
  public let sourceCodeURL: URL
  public let issuesURL: URL

  @ObservationIgnored private let checker: any AppUpdateChecking

  public init(
    checker: any AppUpdateChecking,
    currentVersion: String = AppUpdateMetadata.currentVersion(),
    buildNumber: String? = AppUpdateMetadata.currentBuild(),
    sourceCodeURL: URL = AppUpdateMetadata.repositoryURL,
    issuesURL: URL = AppUpdateMetadata.issuesURL
  ) {
    self.checker = checker
    self.currentVersion = currentVersion
    self.buildNumber = buildNumber
    self.sourceCodeURL = sourceCodeURL
    self.issuesURL = issuesURL
  }

  public var displayVersion: String {
    AppVersion(currentVersion)?.displayTag ?? ("V" + currentVersion)
  }

  public var displayVersionWithBuild: String {
    guard let buildNumber, !buildNumber.isEmpty else { return displayVersion }
    return "\(displayVersion) (\(buildNumber))"
  }

  public func checkManually() async {
    guard !checking else { return }
    checking = true
    defer { checking = false }
    let outcome = await checker.checkForUpdate(currentVersion: currentVersion)
    if case .failed(.cancelled) = outcome { return }
    lastOutcome = outcome
    if case .updateAvailable(let release) = outcome {
      manualAlertRelease = release
    }
  }

  /// Checks once per app session when the user has enabled launch checks.
  /// Failures and up-to-date results stay quiet; only a confirmed newer release alerts.
  public func checkOnLaunchIfEnabled(_ preferences: PreferencesModel) async {
    guard !hasCheckedOnLaunch,
      preferences.deviceState == .ready,
      preferences.checkUpdatesOnLaunch,
      !checking
    else { return }
    hasCheckedOnLaunch = true
    checking = true
    defer { checking = false }
    let outcome = await checker.checkForUpdate(currentVersion: currentVersion)
    switch outcome {
    case .updateAvailable(let release):
      lastOutcome = outcome
      launchAlertRelease = release
    case .upToDate:
      lastOutcome = outcome
    case .failed:
      break
    }
  }
}

#if DEBUG && canImport(UIKit)
  import Foundation
  import RoostDiagnostics
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import RoostComposition
  import RoostUI
  import Security

  @MainActor final class DevelopmentRuntime {
    let launch: LaunchConfiguration
    init(launch: LaunchConfiguration) {
      self.launch = launch
    }

    func configuration() -> ApplicationConfiguration {
      var configuration = ApplicationConfiguration()
      configuration.namespaceID = launch.testRunID
      configuration.usesSyntheticLogin = launch.usesSyntheticLogin
      configuration.pendingRoute = launch.pendingRoute
      configuration.nativeShareID = launch.nativeShareID
      configuration.debugProbeSink = DevelopmentRuntimeObservations.makeProbeSink(launch)
      configuration.debugLogin = DevelopmentRuntimeObservations.makeLoginConfiguration(launch)
      if launch.testRunID != nil, launch.usesSyntheticLogin {
        configuration.diagnosticAuthorization = SyntheticDiagnosticAuthorization()
      }
      if launch.testRunID != nil, launch.usesSyntheticLogin, launch.syntheticTimelines,
        launch.has("--roost-slow-startup")
      {
        configuration.beforeOpeningStore = { await SlowStartupSimulation().wait() }
      }
      if let runID = launch.testRunID, launch.usesSyntheticLogin,
        launch.has("--roost-synthetic-lost-sign-in")
      {
        // The saved account stays; only its keychain sign-in is gone, so the launch has to ask
        // for it again.
        let service = RoostAppIdentity.testNamespace(runID)
        configuration.beforeOpeningStore = {
          let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
          ]
          SecItemDelete(query as CFDictionary)
        }
      }
      configuration.prepareShareInbox = { [launch] inbox in
        guard launch.testRunID != nil else { return }
        if launch.has("--roost-synthetic-share") {
          DevelopmentShareSeeds.plantSyntheticShare(
            in: inbox, heic: launch.has("--roost-synthetic-heic-share"),
            gif: launch.has("--roost-synthetic-gif-share"),
            video: launch.has("--roost-synthetic-video-share")
              || launch.has("--roost-synthetic-photo-video-share"),
            photoVideo: launch.has("--roost-synthetic-photo-video-share"))
        }
      }
      configuration.reading = { [self] service, root, attachments in
        var result: ReadingConfiguration
        if launch.syntheticTimelines {
          result = try DevelopmentReadingConfiguration.synthetic(
            service: service, root: root, attachmentsRoot: attachments,
            extraPosts: launch.syntheticExtraPosts,
            networkDrop: launch.syntheticNetworkDrop, newPosts: launch.syntheticNewPosts,
            reposts: launch.syntheticReposts, staleSnapshots: launch.syntheticStaleSnapshots,
            mediaCollection: launch.has("--roost-synthetic-media-collection"),
            systemPhotosVideoFile: launch.syntheticSystemPhotos
              ? URL.documentsDirectory.appendingPathComponent("roost-system-photos/video.mp4")
              : nil,
            photoDenied: launch.testRunID != nil && launch.usesSyntheticLogin
              && launch.has("--roost-synthetic-photo-denied"),
            unsentMode: launch.syntheticUnsentMode,
            postActionsMode: [
              "settings-error", "settings-unknown", "settings-ineligible",
              "mute-read", "download-denied", "download-unknown-allowed",
              "download-unknown-denied", "download-unknown-missing", "download-unknown-failed",
              "poll-expiring", "poll-ended", "first-read-tls", "post-write-slow",
              "post-write-unknown-applied", "post-write-unknown",
            ]
            .first { launch.has("--roost-synthetic-" + $0) } ?? "success",
            profileMode: launch.syntheticProfileMode,
            searchListsMode: [
              "mute-on", "mute-unknown", "mute-write-unknown", "bookmark-error", "local-throttle",
              "notification-badges", "bookmark-empty", "bookmark-throttle", "bookmark-empty-page",
            ]
            .first { launch.has("--roost-synthetic-search-lists-" + $0) } ?? "success",
            notificationFiltersMode: [
              "unknown", "unknown-read-error", "refusal", "read-error", "nonmember", "expiry",
              "update-current",
              "update-conflict", "capacity",
            ]
            .first { launch.has("--roost-synthetic-notification-filters-" + $0) } ?? "success",
            exploreMode: [
              "unknown", "refusal", "read-error", "empty", "restore-cooldown", "restore-offline",
            ].first {
              launch.has("--roost-synthetic-explore-" + $0)
            } ?? "success",
            loseCreateAcknowledgement: launch.usesSyntheticLogin
              && launch.has("--roost-synthetic-publish-unknown"),
            scrollBenchProfile: launch.scrollBenchProfile)
        } else {
          result = launch.usesSyntheticLogin ? .local : .production
        }
        return result
      }
      configuration.afterReading = { [launch] archive in
        guard launch.testRunID != nil, launch.usesSyntheticLogin,
          launch.has("--roost-synthetic-metrics"), try await archive.files().isEmpty,
          let summary = MetricSummary(
            periodStart: Date(timeIntervalSince1970: 1_700_000_000),
            periodEnd: Date(timeIntervalSince1970: 1_700_086_400),
            includesMultipleAppVersions: false, cpuSeconds: 12.5,
            peakMemoryBytes: 67_108_864, scrollHitchRatio: 0.01,
            firstDraw: MetricHistogram(buckets: [
              .init(lowerSeconds: 0, upperSeconds: 0.4, count: 95),
              .init(lowerSeconds: 0.4, upperSeconds: 1, count: 5),
            ]))
        else { return }
        _ = try await archive.store(
          Data(#"{"text":"Synthetic private content"}"#.utf8), summary: summary)
        Diagnostics(category: .ui).record(.applicationStarted)
      }
      configuration.afterReady = { [self] reading, service in
        await runStartupProbes(reading: reading, service: service)
      }
      return configuration
    }
  }

  private actor SlowStartupSimulation {
    func wait() { Thread.sleep(forTimeInterval: 30) }
  }
#endif

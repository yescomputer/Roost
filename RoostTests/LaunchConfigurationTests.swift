#if DEBUG
  import Foundation
  import RoostComposition
  import RoostUI
  import Testing
  @testable import RoostSynthetic

  @MainActor struct LaunchConfigurationTests {
    private let namespace = UUID()

    @Test(arguments: [
      "followed", "off", "unknown", "refusal", "missing", "not-followed", "empty", "error",
    ])
    func syntheticProfileModeStaysLocal(_ mode: String) {
      let flag = "--roost-synthetic-profile-" + mode
      #expect(
        LaunchConfiguration(
          arguments: [
            "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines", flag,
          ], environment: [:]
        ).syntheticProfileMode == mode)
      #expect(
        LaunchConfiguration(arguments: [flag], environment: [:]).syntheticProfileMode
          == "success")
    }

    @Test(arguments: [
      "no-match", "candidates", "read-error", "loading", "media", "local-cleanup",
      "source-cleanup", "partial-delete",
    ])
    func unsentRecoveryOverrideRequiresSyntheticScopeAndPreservesItsScenario(_ mode: String) {
      let flag = "--roost-synthetic-unsent-" + mode
      #expect(
        LaunchConfiguration(
          arguments: [
            "--roost-ui-test", namespace.uuidString,
            "--roost-synthetic-timelines", flag,
          ], environment: [:]
        ).syntheticUnsentMode == mode)
      #expect(
        LaunchConfiguration(arguments: [flag], environment: [:]).syntheticUnsentMode == "success")
    }

    @Test func unscopedFlagsCannotEnableSyntheticTimelinesOrNativeShares() {
      let launch = LaunchConfiguration(
        arguments: [
          "--roost-synthetic-timelines", "--roost-native-share-item",
          UUID().uuidString,
        ], environment: [:])
      #expect(launch.testRunID == nil)
      #expect(!launch.syntheticTimelines)
      #expect(!launch.usesSyntheticLogin)
      #expect(launch.nativeShareID == nil)
    }

    @Test func syntheticLaunchClampsWorkAndParsesLocalOptions() {
      let launch = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
          "--roost-synthetic-timeline-size", "5000", "--roost-synthetic-offline",
          "--roost-synthetic-stale-snapshots", "--roost-system-photos",
        ], environment: [:])
      #expect(launch.testRunID == namespace)
      #expect(launch.usesSyntheticLogin)
      #expect(launch.syntheticTimelines)
      #expect(launch.syntheticExtraPosts == 2000)
      #expect(launch.syntheticNetworkDrop)
      #expect(launch.syntheticStaleSnapshots)
      #expect(launch.syntheticSystemPhotos)
    }

    @Test func nativeReceiptAndRouteRequireLocalSyntheticPages() {
      let receipt = UUID()
      let arguments = [
        "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
        "--roost-native-share-item", receipt.uuidString,
        "--roost-synthetic-route", "roost://post/800050",
      ]
      let local = LaunchConfiguration(arguments: arguments, environment: [:])
      #expect(local.nativeShareID == receipt)
      #expect(local.pendingRoute?.scheme == "roost")
      let unscoped = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-native-share-item",
          receipt.uuidString,
        ],
        environment: [:])
      #expect(unscoped.nativeShareID == nil)
      #expect(unscoped.pendingRoute == nil)
    }

    @Test func syntheticPreSignedInAccountRequiresSyntheticScopeAndKnownID() {
      let valid = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
          "--roost-synthetic-signed-in", "100001",
        ],
        environment: [:])
      #expect(valid.syntheticSignedInAccountID == "100001")
      let unknown = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
          "--roost-synthetic-signed-in", "999999",
        ],
        environment: [:])
      #expect(unknown.syntheticSignedInAccountID == nil)
      let unscoped = LaunchConfiguration(
        arguments: ["--roost-synthetic-signed-in", "100001"],
        environment: [:])
      #expect(unscoped.syntheticSignedInAccountID == nil)
    }

    @Test func scrollProbeRequiresValidUITestUUIDSyntheticTimelinesAndEvidenceFlag() {
      let enabled = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
          "--roost-scroll-restore-evidence",
        ], environment: [:])
      #expect(DevelopmentRuntimeObservations.makeProbeSink(enabled).scroll != nil)

      let rejected: [([String], [String: String])] = [
        ([], [:]),
        (["--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines"], [:]),
        (["--roost-ui-test", namespace.uuidString, "--roost-scroll-restore-evidence"], [:]),
        (["--roost-synthetic-timelines", "--roost-scroll-restore-evidence"], [:]),
        (
          ["--roost-synthetic-timelines", "--roost-scroll-restore-evidence"],
          ["ROOST_TEST_MODE": "1"]
        ),
        (
          [
            "--roost-ui-test", "not-a-uuid", "--roost-synthetic-timelines",
            "--roost-scroll-restore-evidence",
          ],
          ["ROOST_TEST_MODE": "1"]
        ),
        (
          ["--roost-synthetic-timelines", "--roost-scroll-restore-evidence", "--roost-ui-test"],
          [:]
        ),
      ]
      for (arguments, environment) in rejected {
        let launch = LaunchConfiguration(arguments: arguments, environment: environment)
        #expect(DevelopmentRuntimeObservations.makeProbeSink(launch).scroll == nil)
      }
    }

    @Test func postImageProbeRequiresSyntheticScopeMediaCollectionAndPostImageFlag() {
      let enabled = LaunchConfiguration(
        arguments: [
          "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
          "--roost-synthetic-media-collection", "--roost-synthetic-post-image",
        ], environment: [:])
      #expect(DevelopmentRuntimeObservations.makeProbeSink(enabled).postImage != nil)

      let testModeEnabled = LaunchConfiguration(
        arguments: [
          "--roost-synthetic-timelines", "--roost-synthetic-media-collection",
          "--roost-synthetic-post-image",
        ], environment: ["ROOST_TEST_MODE": "1"])
      let testModeSink = DevelopmentRuntimeObservations.makeProbeSink(testModeEnabled)
      #expect(testModeSink.postImage != nil)
      #expect(testModeSink.scroll == nil)

      let rejected: [([String], [String: String])] = [
        ([], [:]),
        (["--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines"], [:]),
        (
          [
            "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
            "--roost-synthetic-media-collection",
          ], [:]
        ),
        (
          [
            "--roost-ui-test", namespace.uuidString, "--roost-synthetic-timelines",
            "--roost-synthetic-post-image",
          ], [:]
        ),
        (
          [
            "--roost-synthetic-timelines", "--roost-synthetic-media-collection",
            "--roost-synthetic-post-image",
          ], [:]
        ),
      ]
      for (arguments, environment) in rejected {
        let launch = LaunchConfiguration(arguments: arguments, environment: environment)
        #expect(DevelopmentRuntimeObservations.makeProbeSink(launch).postImage == nil)
      }
    }

    @Test func productionConfigurationHasNoDevelopmentEntryPoints() {
      let configuration = ApplicationConfiguration.production
      #expect(configuration.namespaceID == nil)
      #expect(!configuration.usesSyntheticLogin)
      #expect(configuration.pendingRoute == nil)
      #expect(configuration.nativeShareID == nil)
      #expect(configuration.diagnosticAuthorization == nil)
      #expect(configuration.beforeOpeningStore == nil)
      #expect(configuration.prepareShareInbox == nil)
      #expect(configuration.reading == nil)
      #expect(configuration.afterReading == nil)
      #expect(configuration.afterReady == nil)
    }
  }
#endif

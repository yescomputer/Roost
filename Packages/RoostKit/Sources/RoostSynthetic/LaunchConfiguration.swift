#if DEBUG && canImport(UIKit)
  public import Foundation
  /// One launch snapshot for offline development and synthetic UI tests. Parsing never reads files.
  @MainActor public struct LaunchConfiguration {
    public let arguments: [String]
    public let testRunID: UUID?
    public let syntheticTimelines: Bool
    public let syntheticExtraPosts: Int
    public let syntheticNetworkDrop: Bool
    public let syntheticNewPosts: Bool
    public let syntheticReposts: Bool
    public let syntheticStaleSnapshots: Bool
    public let syntheticSystemPhotos: Bool
    public let usesSyntheticLogin: Bool
    /// Pre-signed-in synthetic account ID for offline UI tests; skips repeated login sheet clicks.
    public let syntheticSignedInAccountID: String?
    /// Debug-only screenshot aid for the warned-media mask; never enabled implicitly.
    public let revealMediaWarning: Bool
    /// Debug-only programmatic scroll driver for Time Profiler sampling on the 300-row benchmark.
    public let scrollBenchProfile: Bool

    public let pendingRoute: URL?
    public let nativeShareID: UUID?
    var syntheticCreateMode: SyntheticPostPublisher.CreateMode {
      guard usesSyntheticLogin, syntheticTimelines else { return .success }
      if has("--roost-synthetic-publish-unknown") { return .loseAcknowledgement }
      if has("--roost-synthetic-publish-limit") { return .postingLimit }
      if has("--roost-synthetic-publish-partial-limit") { return .partialPostingLimit }
      return .success
    }
    public var syntheticUnsentMode: String {
      guard usesSyntheticLogin, syntheticTimelines else { return "success" }
      for mode in [
        "refusal", "unknown", "no-match", "candidates", "read-error", "loading", "media",
        "local-cleanup", "source-cleanup", "partial-delete",
      ] {
        if arguments.contains("--roost-synthetic-unsent-" + mode) { return mode }
      }
      return "success"
    }
    public var syntheticProfileMode: String {
      guard usesSyntheticLogin, syntheticTimelines else { return "success" }
      return [
        "error", "missing", "followed", "off", "unknown", "refusal", "not-followed", "empty",
        "image-selection",
      ]
      .first { arguments.contains("--roost-synthetic-profile-" + $0) } ?? "success"
    }
    public init(
      arguments: [String],
      environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
      self.arguments = arguments
      if let index = arguments.firstIndex(of: "--roost-ui-test"),
        arguments.indices.contains(index + 1),
        let id = UUID(uuidString: arguments[index + 1])
      {
        testRunID = id
      } else if environment["ROOST_TEST_MODE"] == "1" {
        testRunID = UUID()
      } else {
        testRunID = nil
      }
      // Synthetic pages are opt-in so the default UI tests still see live reads unavailable.
      syntheticTimelines =
        testRunID != nil && arguments.contains("--roost-synthetic-timelines")
      // Performance runs add generated posts to the synthetic home timeline.
      syntheticExtraPosts =
        arguments.firstIndex(of: "--roost-synthetic-timeline-size").flatMap {
          arguments.indices.contains($0 + 1) ? Int(arguments[$0 + 1]) : nil
        }.map { min(max(0, $0), 2_000) } ?? 0
      // Synthetic pages can start without a network path that returns by itself.
      syntheticNetworkDrop = syntheticTimelines && arguments.contains("--roost-synthetic-offline")
      // Later For You reads bring newer posts, as a refresh does once new posts arrive.
      syntheticNewPosts =
        syntheticTimelines && arguments.contains("--roost-synthetic-new-posts")
      syntheticReposts = syntheticTimelines && arguments.contains("--roost-synthetic-reposts")
      // Every saved page reads as old, as when the app returns after a while.
      syntheticStaleSnapshots =
        syntheticTimelines && arguments.contains("--roost-synthetic-stale-snapshots")
      usesSyntheticLogin = testRunID != nil
      if syntheticTimelines, usesSyntheticLogin,
        let index = arguments.firstIndex(of: "--roost-synthetic-signed-in"),
        arguments.indices.contains(index + 1),
        ["100001", "100002"].contains(arguments[index + 1])
      {
        syntheticSignedInAccountID = arguments[index + 1]
      } else {
        syntheticSignedInAccountID = nil
      }
      syntheticSystemPhotos =
        syntheticTimelines && arguments.contains("--roost-system-photos")
      revealMediaWarning =
        testRunID != nil && arguments.contains("--roost-reveal-media-warning")
      scrollBenchProfile =
        syntheticTimelines && arguments.contains("--roost-scroll-bench-profile")

      if syntheticTimelines, usesSyntheticLogin,
        let index = arguments.firstIndex(of: "--roost-synthetic-route"),
        arguments.indices.contains(index + 1),
        let url = URL(string: arguments[index + 1]), url.scheme == "roost"
      {
        pendingRoute = url
      } else {
        pendingRoute = nil
      }
      nativeShareID =
        testRunID != nil && usesSyntheticLogin && syntheticTimelines
        ? arguments.firstIndex(of: "--roost-native-share-item").flatMap {
          arguments.indices.contains($0 + 1) ? UUID(uuidString: arguments[$0 + 1]) : nil
        } : nil
    }
    func has(_ flag: String) -> Bool { arguments.contains(flag) }
  }
#endif

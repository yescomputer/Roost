import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ExploreModelOrderingTests {
  @Test func settingsReentrySharesOneReadAndFailedRefreshKeepsValuesButBlocksWrites() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await s.transport.arm("get_explore_settings.json")
    let first = Task { await model.loadIfNeeded() }
    _ = try await s.transport.entered.next()
    let rebuilt = Task { await model.loadIfNeeded() }
    first.cancel()
    s.transport.release.release()
    await first.value
    await rebuilt.value
    for _ in 0..<3 { await model.loadIfNeeded() }
    #expect(await s.transport.requests.count == 1)
    #expect(model.value?.useCurrentLocation == true)
    await s.transport.setCompletion("failure")
    await model.load()
    #expect(model.value?.useCurrentLocation == true && model.failed && !model.writable)
    await model.change(.currentLocation, to: false)
    #expect(await s.transport.writes == 0)
    await s.transport.setCompletion("success")
    await model.loadIfNeeded()
    #expect(model.value?.useCurrentLocation == true && !model.failed)
    // The failed read is a reviewed GET and was retried once before failing.
    #expect(await s.transport.requests.count == 4)
  }

  @Test(
    arguments: ["overview", "story", "settings", "locations"],
    ["success", "failure", "401", "cancel"])
  func stoppedModelsIgnoreEveryOldHTTPCompletion(_ route: String, _ completion: String) async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    await s.transport.route(
      "ExplorePage", to: ExploreTestSystem.overview(ExploreTestSystem.timeline([])))
    await s.transport.route("AiTrendByRestId", to: ExploreTestSystem.story)
    await s.transport.setCompletion(completion)
    let operation =
      route == "overview"
      ? "ExplorePage"
      : route == "story"
        ? "AiTrendByRestId"
        : route == "locations"
          ? "explore_locations_with_auto_complete.json" : "get_explore_settings.json"
    await s.transport.arm(operation)
    if route == "overview" {
      let model = ExplorePageModel(owner: s.base.owner)
      let job = Task {
        await model.load(owner: s.base.owner, source: LiveExploreReads(context: s.context))
      }
      _ = try await s.transport.entered.next()
      model.stop()
      s.transport.release.release()
      await job.value
      #expect(model.value == nil && !model.failed && !model.loading)
    } else if route == "story" {
      let model = NewsStoryModel(owner: s.base.owner)
      let job = Task {
        await model.load(
          id: "SYNTHETIC-story", owner: s.base.owner, source: LiveExploreReads(context: s.context))
      }
      _ = try await s.transport.entered.next()
      model.stop()
      s.transport.release.release()
      await job.value
      #expect(model.value == nil && !model.failed && !model.loading)
    } else if route == "settings" {
      let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await s.transport.entered.next()
      model.invalidate()
      s.transport.release.release()
      await job.value
      #expect(model.value == nil && model.isInvalidated && !model.failed && !model.loading)
    } else {
      let model = ExploreLocationsModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.search("SYNTHETIC old", owner: s.base.owner) }
      _ = try await s.transport.entered.next()
      model.stop()
      s.transport.release.release()
      await job.value
      #expect(model.selection == nil && !model.failed && !model.loading)
    }
  }
  @Test(arguments: ["overview", "story", "settings", "locations"], [false, true])
  func newerReadInstallsBeforeOlderCompletionAndOldFailureCannotClearIt(
    _ route: String, _ oldFailure: Bool
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    await s.transport.route(
      "ExplorePage", to: ExploreTestSystem.overview(ExploreTestSystem.timeline([])))
    await s.transport.route("AiTrendByRestId", to: ExploreTestSystem.story)
    await s.transport.setCompletion(oldFailure ? "failure" : "success")
    let operation =
      route == "overview"
      ? "ExplorePage"
      : route == "story"
        ? "AiTrendByRestId"
        : route == "locations"
          ? "explore_locations_with_auto_complete.json" : "get_explore_settings.json"
    await s.transport.arm(operation)
    if route == "overview" {
      let model = ExplorePageModel(owner: s.base.owner)
      let source = LiveExploreReads(context: s.context)
      let job = Task { await model.load(owner: s.base.owner, source: source) }
      _ = try await s.transport.entered.next()
      await s.transport.setCompletion("success")
      await model.load(owner: s.base.owner, source: source)
      let value = model.value
      #expect(value != nil)
      s.transport.release.release()
      await job.value
      #expect(model.value == value && !model.failed && !model.loading && model.revision == 1)
    } else if route == "story" {
      let model = NewsStoryModel(owner: s.base.owner)
      let source = LiveExploreReads(context: s.context)
      let job = Task {
        await model.load(id: "SYNTHETIC-story", owner: s.base.owner, source: source)
      }
      _ = try await s.transport.entered.next()
      await s.transport.setCompletion("success")
      await model.load(id: "SYNTHETIC-story", owner: s.base.owner, source: source)
      let value = model.value
      #expect(value != nil)
      s.transport.release.release()
      await job.value
      #expect(model.value == value && !model.failed && !model.loading && model.revision == 1)
    } else if route == "settings" {
      let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.load() }
      _ = try await s.transport.entered.next()
      await s.transport.setCompletion("success")
      await model.load()
      let value = model.value
      #expect(value != nil)
      s.transport.release.release()
      await job.value
      #expect(model.value == value && !model.failed && !model.loading)
    } else {
      let model = ExploreLocationsModel(source: s.settings, owner: s.base.owner)
      let job = Task { await model.search("SYNTHETIC old", owner: s.base.owner) }
      _ = try await s.transport.entered.next()
      await s.transport.setCompletion("success")
      await model.search("SYNTHETIC new", owner: s.base.owner)
      let value = model.selection
      #expect(value?.prefix == "SYNTHETIC new")
      s.transport.release.release()
      await job.value
      #expect(model.selection == value && !model.failed && !model.loading)
    }
  }
  @Test func sharedSettingsObjectQueuesCrossFieldRapidTapsAndReopensFromFreshState() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    await s.transport.arm("POST")
    let first = Task { await model.change(.currentLocation, to: false) }
    _ = try await s.transport.entered.next()
    // Optimistic state is already visible while the first POST is in flight; tapping a second
    // switch updates immediately and queues behind the first write without blocking the UI.
    #expect(model.value?.useCurrentLocation == false && model.isPending(.currentLocation))
    let second = Task { await model.change(.personalizedTrends, to: false) }
    try await waitForObservation { model.isPending(.personalizedTrends) }
    let writesInFlight = await s.transport.writes
    #expect(
      model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == false
        && writesInFlight == 1 && model.busy)
    s.transport.release.release()
    await first.value
    await second.value
    let writesAfter = await s.transport.writes
    #expect(
      model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == false
        && writesAfter == 2 && !model.busy)
    await model.load()
    #expect(
      model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == false
        && !model.busy && model.writable)
  }
  @Test func failedExplicitFeedbackRetryKeepsPriorUnknownAndDoesNotEnableOrdinarySubmit()
    async throws
  {
    let s = try await ExploreTestSystem.make("timeout-after")
    defer { s.base.close() }
    let source = LiveTrendFeedback(context: s.context, store: s.store)
    let state = try #require(await source.prepare(try await s.seedTrend()))
    let unknown = try #require(
      await source.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner))
    #expect(unknown.result?.outcome == .unknown)
    // The explicit retry sends the captured signal again, with no Explore refresh first; its
    // answer is lost too, so the earlier unknown stays and ordinary submit sends nothing.
    let failed = try #require(await source.retry(state.id, owner: s.base.owner))
    #expect(failed.result?.outcome == .unknown)
    #expect(
      await source.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner)?.result?.outcome
        == .unknown)
    #expect(await s.transport.writes == 2)
  }
}

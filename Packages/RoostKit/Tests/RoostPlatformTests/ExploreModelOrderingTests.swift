import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostUI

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
    let afterFailure = await s.transport.requests.count
    #expect(afterFailure > 1)
    #expect(model.value?.useCurrentLocation == true && model.failed && !model.writable)
    await model.change(.currentLocation, to: false)
    #expect(await s.transport.writes == 0)
    await s.transport.setCompletion("success")
    await model.loadIfNeeded()
    #expect(model.value?.useCurrentLocation == true && !model.failed)
    // A failed read is not reused: the next display read fetches exactly once more. How often
    // the pipeline retried the failed read is the endpoint's retry policy.
    #expect(await s.transport.requests.count == afterFailure + 1)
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

  @Test(arguments: ["toggle", "place"])
  func cancellingDispatchedExploreWriteEndsPromptlyWithUnknownBarrierAndRecoversAfterLoad(
    _ route: String
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let location = try #require(selection.choices.first)
    await s.transport.arm("POST")
    let first: Task<Void, Never>
    let queued: Task<Void, Never>
    if route == "toggle" {
      first = Task { await model.change(.currentLocation, to: false) }
      _ = try await s.transport.entered.next()
      queued = Task { await model.select(location, from: selection) }
      try await waitForObservation { model.placeBusy }
    } else {
      first = Task { await model.select(location, from: selection) }
      _ = try await s.transport.entered.next()
      queued = Task { await model.change(.personalizedTrends, to: false) }
      try await waitForObservation { model.isPending(.personalizedTrends) }
    }
    // Cancel without releasing transport: dispatched write finishes promptly with unknown barrier.
    first.cancel()
    await first.value
    await queued.value
    #expect(
      !model.busy && !model.placeBusy && model.pendingSettings.isEmpty && model.value == nil
        && !model.writable && !model.canRestorePlaces
        && model.result?.outcome == .unknown && model.result?.dispatched == true
        && model.placesRecovery == .awaitingRead)
    #expect(await s.transport.writes == 1)

    await model.change(.personalizedTrends, to: false)
    #expect(await s.transport.writes == 1)
    let blocked = await s.settings.change(.personalizedTrends, to: false, owner: s.base.owner)
    #expect(blocked.outcome == .unknown && blocked.dispatched)
    #expect(await s.transport.writes == 1)

    await model.load()
    if route == "toggle" {
      #expect(
        model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == true
          && model.value?.places.isEmpty == true && model.writable && model.result == nil
          && model.placesRecovery == .unavailable)
      await model.change(.personalizedTrends, to: false)
      #expect(
        model.value?.usePersonalizedTrends == false && model.result?.outcome == .confirmed(.ack)
          && !model.busy)
      #expect(await s.transport.writes == 2)
    } else {
      #expect(
        model.value?.places.count == 1 && model.writable && model.result == nil
          && model.placesRecovery == .available && model.canRestorePlaces)
      await model.undoPlaces()
      #expect(
        model.value?.places.isEmpty == true && model.result?.outcome == .confirmed(.ack)
          && !model.busy && !model.canRestorePlaces)
      #expect(await s.transport.writes == 2)
    }
  }

  @Test
  func cancellingQueuedPlaceWriteSkipsPostWithoutCancellingToggleOrReorderingSuccessor()
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let location = try #require(selection.choices.first)
    let requestsAfterSetup = await s.transport.requests.count
    await s.transport.arm("POST")
    let first = Task { await model.change(.currentLocation, to: false) }
    _ = try await s.transport.entered.next()
    let second = Task { await model.select(location, from: selection) }
    try await waitForObservation { model.placeBusy }
    let third = Task { await model.change(.personalizedTrends, to: false) }
    try await waitForObservation { model.isPending(.personalizedTrends) }
    second.cancel()
    await second.value
    #expect(
      !model.placeBusy && model.isPending(.currentLocation) && model.isPending(.personalizedTrends)
        && model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == false)
    #expect(await s.transport.writes == 1)
    s.transport.release.release()
    await first.value
    await third.value
    #expect(
      !model.busy && !model.placeBusy && model.result?.outcome == .confirmed(.ack)
        && model.value?.useCurrentLocation == false && model.value?.usePersonalizedTrends == false
        && model.value?.places.isEmpty == true && model.placesRecovery == .unavailable)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterSetup))
    try #require(writeRequests.count == 2 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    #expect(await s.transport.fields(writeRequests[0]) == ["use_current_location": "false"])
    #expect(await s.transport.fields(writeRequests[1]) == ["use_personalized_trends": "false"])
  }

  @Test func toggleAndPlaceWritesShareFIFOAndSameFieldCancelRestoresPriorIntent() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let location = try #require(selection.choices.first)
    let requestsAfterSetup = await s.transport.requests.count
    await s.transport.arm("POST")
    let first = Task { await model.change(.currentLocation, to: false) }
    _ = try await s.transport.entered.next()
    let second = Task { await model.change(.currentLocation, to: true) }
    try await waitForObservation { model.value?.useCurrentLocation == true }
    let third = Task { await model.change(.currentLocation, to: false) }
    try await waitForObservation { model.value?.useCurrentLocation == false }
    let fourth = Task { await model.select(location, from: selection) }
    try await waitForObservation { model.placeBusy }
    third.cancel()
    await third.value
    #expect(
      model.value?.useCurrentLocation == true && model.isPending(.currentLocation)
        && model.placeBusy)
    #expect(await s.transport.writes == 1)
    s.transport.release.release()
    await first.value
    await second.value
    await fourth.value
    #expect(
      !model.busy && !model.placeBusy && model.value?.useCurrentLocation == true
        && model.value?.places.count == 1 && model.placesRecovery == .available
        && model.canRestorePlaces)
    let writeRequests = Array((await s.transport.requests).dropFirst(requestsAfterSetup))
    try #require(writeRequests.count == 3 && writeRequests.allSatisfy { $0.httpMethod == "POST" })
    #expect(await s.transport.fields(writeRequests[0]) == ["use_current_location": "false"])
    #expect(await s.transport.fields(writeRequests[1]) == ["use_current_location": "true"])
    #expect(await s.transport.fields(writeRequests[2]) == ["places": location.id])
  }

  @Test func cancellingUndispatchedExploreWritePreservesRecoveryAndAllowsQueuedPlaceWrite()
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let material = HeldExploreMaterial()
    defer { material.release.release() }
    let context = LiveRequestContext(
      service: s.base.accounts, pipeline: s.pipeline, webClient: material,
      transactions: BrowserMaterialCache(generator: s.transactions))
    let settings = LiveExploreSettings(context: context)
    let model = ExploreSettingsModel(source: settings, owner: s.base.owner)
    await model.load()
    let selection = try await settings.locations(prefix: "", owner: s.base.owner)
    await model.select(try #require(selection.choices.first), from: selection)
    #expect(model.canRestorePlaces)
    #expect(await s.transport.writes == 1)

    material.arm()
    let first = Task { await model.change(.personalizedTrends, to: false) }
    _ = try await material.held.next()
    let second = Task { await model.undoPlaces() }
    try await waitForObservation { model.placeBusy }
    first.cancel()
    await first.value
    await second.value
    #expect(
      !model.busy && !model.placeBusy && model.writable
        && model.result?.outcome == .confirmed(.ack) && model.result?.dispatched == true
        && model.value?.usePersonalizedTrends == true && model.value?.places.isEmpty == true
        && model.placesRecovery == .unavailable && !model.canRestorePlaces)
    #expect(await s.transport.writes == 2)

    let previousResult = model.result
    let ready = TestEvents<Void>()
    let go = TestSuspension()
    let preCancelled = Task {
      ready.send(())
      try? await go.wait()
      await model.clearPlaces()
    }
    _ = try await ready.next()
    preCancelled.cancel()
    go.release()
    await preCancelled.value
    #expect(model.result == previousResult && !model.busy && !model.placeBusy && model.writable)
    #expect(await s.transport.writes == 2)
  }

  @Test func queuedExplorePlaceWriteSkipsWhenPredecessorTriggersCooldown() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let material = HeldExploreMaterial()
    defer { material.release.release() }
    let context = LiveRequestContext(
      service: s.base.accounts, pipeline: s.pipeline, webClient: material,
      transactions: BrowserMaterialCache(generator: s.transactions))
    let settings = LiveExploreSettings(context: context)
    let wake = TestSuspension()
    defer { wake.release() }
    let cooldown = LocalRequestCooldown(wait: { _ in try await wake.wait() })
    let model = ExploreSettingsModel(source: settings, cooldown: cooldown, owner: s.base.owner)
    await model.load()
    let selection = try await settings.locations(prefix: "", owner: s.base.owner)
    await model.select(try #require(selection.choices.first), from: selection)
    #expect(model.canRestorePlaces)
    #expect(await s.transport.writes == 1)

    await s.configure("prepare-throttle")
    material.arm()
    let first = Task { await model.change(.currentLocation, to: false) }
    _ = try await material.held.next()
    let second = Task { await model.undoPlaces() }
    try await waitForObservation { model.placeBusy }
    material.release.release()
    await first.value
    await second.value
    #expect(
      cooldown.waiting && !model.busy && !model.placeBusy && !model.writable
        && model.placesRecovery == .available && !model.canRestorePlaces
        && model.result?.dispatched == false && model.result?.localRetryAfter == .seconds(30)
        && model.value?.useCurrentLocation == true && model.value?.places.count == 1)
    #expect(await s.transport.writes == 1)

    await s.configure("success")
    wake.release()
    try await waitForObservation { !cooldown.waiting }
    #expect(model.canRestorePlaces && model.writable)
    await model.undoPlaces()
    #expect(
      model.value?.places.isEmpty == true && !model.canRestorePlaces
        && model.result?.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == 2)
  }

  @Test func invalidatingExploreSettingsCancelsDispatchedWritePromptlyAndDropsQueuedPlaceWrite()
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let location = try #require(selection.choices.first)
    await s.transport.arm("POST")
    let first = Task { await model.change(.currentLocation, to: false) }
    _ = try await s.transport.entered.next()
    let second = Task { await model.select(location, from: selection) }
    try await waitForObservation { model.placeBusy }
    model.invalidate()
    await first.value
    await second.value
    #expect(
      model.isInvalidated && !model.busy && !model.placeBusy && model.pendingSettings.isEmpty
        && model.value == nil && model.result == nil && model.placesRecovery == .unavailable)
    #expect(await s.transport.writes == 1)
  }
}

private final class HeldExploreMaterial: WebClientMaterialProviding, Sendable {
  private let base = PostActionTestMaterial(.none)
  private let armed = Mutex(false)
  let held = TestEvents<Void>()
  let release = TestSuspension()
  init() { base.ready.withLock { $0 = true } }
  func arm() { armed.withLock { $0 = true } }
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    let shouldHold = armed.withLock { flag in
      guard flag else { return false }
      flag = false
      return true
    }
    if shouldHold {
      held.send(())
      try await release.wait()
    }
    return try await base.material(for: owner, profile: profile)
  }
  func discard(_ account: AccountID) async {
    await base.discard(account)
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct ExploreWriteStagesTests {
  nonisolated static let faults = [
    "success", "material-failed", "prepare-failed", "preflight-failed", "transport-after-handoff",
    "refused-200", "refused-4xx", "timeout-after", "disconnect-after", "cancel-after",
    "malformed-write-response", "ack-read-failed", "ack-mismatch", "ack-missing", "missing-read",
  ]
  @Test(arguments: ["current-location", "personalized-trends", "places"], faults)
  func everySettingUsesItsOwnPOSTCallbackAndFreshCompleteRead(_ route: String, _ fault: String)
    async throws
  {
    let s = try await ExploreTestSystem.make(fault)
    defer { s.base.close() }
    let result: PostActionResult<ExploreSettings>
    if route == "places" {
      // The prior autocomplete request must not turn a later pre-POST failure into sent.
      if fault == "material-failed" || fault == "preflight-failed" {
        result = await s.settings.clearPlaces(owner: s.base.owner)
      } else {
        let selection = try await s.settings.locations(prefix: "SYNTHETIC +字&", owner: s.base.owner)
        result = await s.settings.select(
          try #require(selection.choices.first), from: selection, owner: s.base.owner)
      }
    } else {
      result = await s.settings.change(
        route == "current-location" ? .currentLocation : .personalizedTrends, to: false,
        owner: s.base.owner)
    }
    let notSent = ["material-failed", "prepare-failed", "preflight-failed", "transport-before"]
      .contains(fault)
    #expect(result.dispatched == !notSent)
    #expect(await s.transport.writes == (notSent ? 0 : 1))
    if notSent {
      guard case .notSent = result.outcome else {
        Issue.record("Before-dispatch failure was marked sent")
        return
      }
    } else if fault.hasPrefix("refused") {
      #expect(result.outcome == .refused([186]))
    } else if fault == "success"
      || ["ack-read-failed", "ack-mismatch", "missing-read"].contains(fault)
    {
      #expect(result.outcome == .confirmed(.ack))
      #expect(result.value != nil && result.observation != nil)
    } else {
      #expect(result.outcome == .unknown)
    }
    if result.outcome == .unknown {
      let blocked = await s.settings.change(.currentLocation, to: true, owner: s.base.owner)
      #expect(blocked.attempt == result.attempt)
      #expect(await s.transport.writes == 1)
    }
    let requests = await s.transport.requests
    for request in requests where request.httpMethod == "POST" {
      let fields = await s.transport.fields(request)
      #expect(fields.count == 1)
      #expect(
        Set(fields.keys).isSubset(of: ["places", "use_current_location", "use_personalized_trends"])
      )
    }
    if fault == "success" {
      let events = await s.transport.events
      let complete = try #require(events.firstIndex(where: { $0.contains(":POST:complete") }))
      // Confirmed on the POST ACK without a trailing read-back GET.
      #expect(!events.dropFirst(complete + 1).contains { $0.contains(":GET:start") })
    }
  }
  @Test(
    arguments: TrendFeedbackKind.allCases.flatMap { k in [false, true].map { (k, $0) } },
    [
      "success", "prepare-failed", "transport-after-handoff", "refused-200", "refused-4xx",
      "timeout-after", "disconnect-after", "cancel-after", "malformed-write-response",
    ])
  func allSixSignalsAndUndoUseACKAndSessionBarrier(
    _ input: (TrendFeedbackKind, Bool), _ fault: String
  ) async throws {
    let (kind, undo) = input
    let s = try await ExploreTestSystem.make(undo ? "success" : fault)
    defer { s.base.close() }
    let position = try await s.seedTrend(kind)
    let service = LiveTrendFeedback(context: s.context, store: s.store)
    let state = try #require(await service.prepare(position))
    if undo {
      let submitted = try #require(
        await service.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner))
      #expect(submitted.hidden && submitted.result?.outcome == .confirmed(.ack))
      await s.configure(fault)
    }
    let before = await s.transport.writes
    let next = try #require(
      await
        (undo
        ? service.undo(state.id, owner: s.base.owner)
        : service.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner)))
    let beforeDispatch = ["prepare-failed"].contains(fault)
    #expect(next.result?.dispatched == !beforeDispatch)
    #expect(await s.transport.writes == before + (beforeDispatch ? 0 : 1))
    if beforeDispatch {
      if case .notSent = next.result?.outcome {} else { Issue.record("Bad dispatch phase") }
    } else if fault.hasPrefix("refused") {
      #expect(next.result?.outcome == .refused([186]))
    } else if fault == "success" {
      #expect(next.result?.outcome == .confirmed(.ack))
      #expect(next.hidden == !undo && next.retired == undo)
      #expect(next.result?.value == !undo)
    } else {
      #expect(next.result?.outcome == .unknown)
      let blocked = try #require(
        await service.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner))
      #expect(blocked.result?.attempt == next.result?.attempt)
      #expect(await s.transport.writes == before + 1)
      // Opening the same target in another window and reading it does not unlock unknown.
      let other = try await s.seedTrend(kind)
      #expect(await service.prepare(other)?.result?.attempt == next.result?.attempt)
      #expect(await s.transport.writes == before + 1)
    }
    if !beforeDispatch {
      let request = try #require(await s.transport.requests.last)
      let form = await s.transport.fields(request)
      #expect(form["undo"] == (undo ? "true" : "false"))
      #expect(form["feedback_type"] == "SeeFewer")
      #expect(form["feedback_metadata"] == state.menu.metadata)
      #expect(request.url?.path.hasSuffix(kind.rawValue + ".json") == true)
    }
    // ACK-only: not one settings/read-back HTTP is created by feedback.
    #expect(await s.transport.requests.allSatisfy { $0.httpMethod == "POST" })
  }
  @Test func explicitRefusalCreatesNewAttemptButUnknownHasNoAutomaticReplay() async throws {
    let s = try await ExploreTestSystem.make("refused-200")
    defer { s.base.close() }
    let first = await s.settings.change(.currentLocation, to: false, owner: s.base.owner)
    await s.transport.configure("success")
    let second = await s.settings.change(.currentLocation, to: false, owner: s.base.owner)
    #expect(first.attempt != second.attempt && second.outcome == .confirmed(.ack))
    await s.transport.configure("timeout-after")
    let unknown = await s.settings.change(.personalizedTrends, to: false, owner: s.base.owner)
    #expect(unknown.outcome == .unknown)
    let reopened = LiveExploreSettings(context: s.context)
    // A new session object starts by reading. Merely constructing one sends no POST.
    #expect(
      try await reopened.read(owner: s.base.owner, fresh: true).value.usePersonalizedTrends == false
    )
    #expect(await s.transport.writes == 3)
  }
  @Test func forgedOrOldPlaceSelectionAndWrongFeedbackOwnerMakeNoPOST() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let old = try await s.settings.locations(prefix: "old", owner: s.base.owner)
    _ = try await s.settings.locations(prefix: "new", owner: s.base.owner)
    let result = await s.settings.select(
      try #require(old.choices.first), from: old, owner: s.base.owner)
    #expect(!result.dispatched)
    let position = try await s.seedTrend()
    let service = LiveTrendFeedback(context: s.context, store: s.store)
    let state = try #require(await service.prepare(position))
    #expect(await service.submit(state.id, key: "forged", owner: s.base.owner)?.result == nil)
    await service.retain([])
    #expect(await service.submit(state.id, key: "SYNTHETIC-key", owner: s.base.owner) == nil)
    #expect(await s.transport.writes == 0)
  }
}

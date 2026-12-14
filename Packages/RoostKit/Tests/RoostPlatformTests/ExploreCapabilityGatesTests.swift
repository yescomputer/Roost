import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

/// The production models used by the views and the direct services share the real account,
/// request pipeline and decoders. All unavailable data and failures originate at HTTP.
@MainActor @Suite(.serialized, .timeLimit(.minutes(4)))
struct ExploreCapabilityGatesTests {
  nonisolated private static let states = [
    "known-allowed", "known-denied", "unknown-read-success", "unknown-read-failure",
  ]
  @Test(arguments: ["segment", "story"], states)
  func descriptorModelRequiresAReadAndRejectsRetiredTargets(_ route: String, _ state: String)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    await s.transport.route(
      "ExplorePage", to: ExploreTestSystem.overview(ExploreTestSystem.timeline([])))
    await s.transport.route("AiTrendByRestId", to: ExploreTestSystem.story)
    if state == "unknown-read-failure" { await s.configure("preflight-failed") }
    let source = LiveExploreReads(context: s.context)
    if route == "segment" {
      let model = ExplorePageModel(owner: s.base.owner)
      if state.hasPrefix("unknown") {
        model.select("trending")
        #expect(model.selection == nil && model.value == nil)
      }
      await model.load(owner: s.base.owner, source: source)
      let before = model.selection
      model.select(state == "known-denied" ? "SYNTHETIC-retired" : "trending")
      if state == "unknown-read-failure" {
        #expect(model.failed && model.selection == nil)
      } else if state == "known-denied" {
        #expect(model.selection == before)
      } else {
        #expect(model.selection?.id == "trending" && !model.failed)
      }
    } else {
      let model = NewsStoryModel(owner: s.base.owner)
      if state.hasPrefix("unknown") {
        model.select("SYNTHETIC-latest")
        #expect(model.selection == nil && model.value == nil)
      }
      await model.load(id: "SYNTHETIC-story", owner: s.base.owner, source: source)
      let before = model.selection
      model.select(state == "known-denied" ? "SYNTHETIC-retired" : "SYNTHETIC-latest")
      if state == "unknown-read-failure" {
        #expect(model.failed && model.selection == nil)
      } else if state == "known-denied" {
        #expect(model.selection == before)
      } else {
        #expect(model.selection?.timelineID == "SYNTHETIC-latest" && !model.failed)
      }
    }
    let requests = await s.transport.requests
    if state == "unknown-read-failure" {
      // One read was attempted and nothing else; how often the pipeline retries a failed read
      // is the endpoint's retry policy, asserted with the reviewed catalog.
      #expect(!requests.isEmpty && Set(requests.map { $0.url?.path }).count == 1)
    } else {
      #expect(requests.count == 1)
    }
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: states)
  func settingsModelGatesOriginalReadBeforeAnyWrite(_ state: String) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    if state.hasPrefix("unknown") {
      await model.change(.currentLocation, to: false)
      #expect(!model.writable)
      #expect(await s.transport.writes == 0)
    }
    if state == "known-denied" { await s.transport.fixture(.object([:])) }
    if state == "unknown-read-failure" { await s.configure("preflight-failed") }
    await model.load()
    await model.change(.currentLocation, to: false)
    let allowed = state == "known-allowed" || state == "unknown-read-success"
    #expect(await s.transport.writes == (allowed ? 1 : 0))
    if allowed {
      #expect(model.result?.outcome == .confirmed(.ack))
    } else {
      #expect(!model.writable && model.failed)
    }
  }
  @Test func manualLocationChoiceRequiresAConfirmedCurrentLocationOffSetting() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    #expect(!model.canChooseLocation)
    await model.load()
    #expect(model.value?.useCurrentLocation == true && !model.canChooseLocation)
    await model.change(.currentLocation, to: false)
    #expect(model.value?.useCurrentLocation == false && model.canChooseLocation)
    await model.change(.currentLocation, to: true)
    #expect(!model.canChooseLocation)
    model.invalidate()
    #expect(!model.canChooseLocation)
  }

  @Test func directSettingsServiceRejectsIncompleteOriginalBeforePOST() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    await s.transport.fixture(.object([:]))
    let result = await s.settings.change(.currentLocation, to: false, owner: s.base.owner)
    #expect(!result.dispatched)
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: [false, true])
  func pickerModelUsesOnlyTheCurrentServerSelection(_ stale: Bool) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let old = try await s.settings.locations(prefix: "SYNTHETIC first", owner: s.base.owner)
    let current = try await s.settings.locations(prefix: "SYNTHETIC second", owner: s.base.owner)
    let selection = stale ? old : current
    await model.select(try #require(selection.choices.first), from: selection)
    #expect(await s.transport.writes == (stale ? 0 : 1))
    #expect(model.canRestorePlaces == !stale)
    if stale {
      #expect(model.result?.dispatched == false)
    } else {
      #expect(model.result?.outcome == .confirmed(.ack))
    }
  }
  private func feedback(_ s: ExploreTestSystem, menu: Bool) async throws
    -> (LiveTrendFeedback, FeedbackPosition, ExploreTrend.Identity)
  {
    var content: [String: JSONValue] = [
      "entryType": .string("TimelineTimelineItem"),
      "itemContent": .object([
        "__typename": .string("TimelineTrend"), "name": .string("SYNTHETIC gate trend"),
        "trend_url": .object(["url": .string("twitter://search?query=SYNTHETIC")]),
      ]),
    ]
    if menu {
      content["feedbackInfo"] = .object([
        "feedbackKeys": .array([.string("SYNTHETIC-key")]),
        "feedbackMetadata": .string("SYNTHETIC metadata"),
      ])
    }
    let actions: JSONValue = .array([
      .object([
        "key": .string("SYNTHETIC-key"),
        "value": .object([
          "feedbackType": .string("SeeFewer"), "prompt": .string("SYNTHETIC prompt"),
          "confirmation": .string("SYNTHETIC confirmation"),
          "feedbackUrl": .string(
            "/2/guide/insert_feedback/" + TrendFeedbackKind.notInterested.rawValue + ".json"),
        ]),
      ])
    ])
    let snapshot = try await s.readSurface(
      "explore",
      entries: [
        .object([
          "entryId": .string("SYNTHETIC-gate"), "sortIndex": .string("100"),
          "content": .object(content),
        ])
      ], feedbackActions: actions)
    let entry = try #require(snapshot.state.entries.first)
    guard case .item(.trend(let trend)) = entry.content else { throw ExploreError.incomplete }
    return (
      LiveTrendFeedback(context: s.context, store: s.store),
      FeedbackPosition(
        binding: snapshot.binding, generation: snapshot.state.generation, entryID: entry.id.entryID),
      trend.identity
    )
  }
  @Test(arguments: [false, true])
  func feedbackModelRequiresMetadataFromTheActualHTTPAppearance(_ menu: Bool) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (source, position, identity) = try await feedback(s, menu: menu)
    let model = TrendFeedbackModel(source: source, owner: s.base.owner)
    await model.prepare(position, identity: identity)
    await model.submit(identity, key: "SYNTHETIC-key")
    #expect(await s.transport.writes == (menu ? 1 : 0))
    if menu {
      #expect(model.states[identity]?.hidden == true)
    } else {
      #expect(model.failed.contains(identity) && model.states[identity] == nil)
    }
  }
  @Test(arguments: [false, true])
  func nativeMenuSubmissionRechecksItsAppearanceBeforeWriting(_ stale: Bool) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (source, position, identity) = try await feedback(s, menu: true)
    let model = TrendFeedbackModel(source: source, owner: s.base.owner)
    await model.prepare(position, identity: identity)
    let choice = try #require(model.states[identity]?.menu.choices.first)
    let target = FeedbackPosition(
      binding: position.binding,
      generation: stale ? position.generation + 1 : position.generation, entryID: position.entryID)
    await model.submit(identity, choice: choice, at: target)
    #expect(await s.transport.writes == (stale ? 0 : 1))
    #expect(model.failed.contains(identity) == stale)
    #expect(model.states[identity]?.hidden == !stale)
  }

  @Test(arguments: [false, true], [false, true])
  func undoMaterialRequiresPriorACKThroughBothEntryPoints(_ direct: Bool, _ submitted: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (source, position, identity) = try await feedback(s, menu: true)
    if direct {
      let prepared = try #require(await source.prepare(position))
      if submitted {
        _ = await source.submit(prepared.id, key: "SYNTHETIC-key", owner: s.base.owner)
      }
      let state = try #require(await source.undo(prepared.id, owner: s.base.owner))
      #expect(state.retired == submitted)
    } else {
      let model = TrendFeedbackModel(source: source, owner: s.base.owner)
      await model.prepare(position, identity: identity)
      if submitted { await model.submit(identity, key: "SYNTHETIC-key") }
      await model.undo(identity)
      #expect(model.states[identity]?.retired == submitted)
    }
    #expect(await s.transport.writes == (submitted ? 2 : 0))
  }
  private func user(_ s: ExploreTestSystem, mode: String, surface: String = "connect") async throws
    -> (
      TimelineSnapshot, UserRowModel
    )
  {
    let id = mode == "self" ? s.base.owner.id.userID : "900001"
    var raw = ProfileTimelineWire.user(id).objectValue!
    raw["relationship_perspectives"] =
      mode == "unknown"
      ? .object([:])
      : .object(["following": .bool(false), "blocking": .bool(mode == "blocked")])
    let snapshot = try await s.readSurface(
      surface,
      entries: [
        .object([
          "entryId": .string("SYNTHETIC-user"), "sortIndex": .string("100"),
          "content": .object([
            "itemContent": .object([
              "__typename": .string("TimelineUser"),
              "user_results": .object(["result": .object(raw)]),
            ])
          ]),
        ])
      ])
    let rows = try await TimelineProjector().project(snapshot).flatMap(\.children)
    let value = try #require(
      rows.compactMap { if case .user(let user) = $0.content { user } else { nil } }.first)
    return (snapshot, value)
  }
  @Test(arguments: ["allowed", "self", "blocked", "unknown"])
  func recommendationControlUsesKnownRelationshipAndSharesCommittedFollow(_ mode: String)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (snapshot, row) = try await user(s, mode: mode)
    await s.transport.route("create.json", to: .object(["id_str": .string(row.id.userID)]))
    let source = LiveFollowing(context: s.context, catalog: ReviewedFollowCatalog())
    let model = FollowModel(coordinator: FollowCoordinator(store: s.store, performer: source))
    #expect(model.canDisplayControl(for: row, owner: s.base.owner) == (mode == "allowed"))
    if mode != "allowed" {
      model.requestFollow(row, owner: s.base.owner, confirmation: nil, required: false)
      #expect(!model.isPending(row, owner: s.base.owner))
      #expect(await s.transport.writes == 0)
      return
    }
    let (otherPage, _) = try await user(s, mode: mode, surface: "explore")
    await s.transport.arm("POST")
    model.requestFollow(row, owner: s.base.owner, confirmation: nil, required: false)
    _ = try await s.transport.entered.next()
    s.transport.release.release()
    try await RoostTestSupport.waitForObservation(
      { !model.isPending(row, owner: s.base.owner) }, timeout: .seconds(5))
    let current = try await s.store.snapshot(snapshot.binding)
    let rows = try await TimelineProjector().project(current).flatMap(\.children)
    let followed = try #require(
      rows.compactMap { if case .user(let user) = $0.content { user } else { nil } }.first)
    #expect(followed.followed == true && model.failure == nil)
    #expect(await s.transport.writes == 1)
    let otherFollowing = try await TimelineProjector().project(s.store.snapshot(otherPage.binding))
      .flatMap(\.children)
    #expect(
      otherFollowing.contains {
        if case .user(let user) = $0.content { user.followed == true } else { false }
      })
    await s.transport.route("destroy.json", to: .object(["id_str": .string(row.id.userID)]))
    await s.transport.arm("POST")
    model.toggle(followed, owner: s.base.owner)
    _ = try await s.transport.entered.next()
    s.transport.release.release()
    try await RoostTestSupport.waitForObservation(
      { !model.isPending(row, owner: s.base.owner) }, timeout: .seconds(5))
    for binding in [snapshot.binding, otherPage.binding] {
      let rows = try await TimelineProjector().project(s.store.snapshot(binding)).flatMap(
        \.children)
      #expect(
        rows.contains {
          if case .user(let user) = $0.content { user.followed == false } else { false }
        })
    }
    #expect(await s.transport.writes == 2)
  }
  @Test(arguments: [false, true])
  func recommendationUnknownRelationshipIsRecheckedOnlyAfterAnActualRead(_ succeeds: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let (snapshot, unknown) = try await user(s, mode: "unknown")
    let source = LiveFollowing(context: s.context, catalog: ReviewedFollowCatalog())
    let model = FollowModel(coordinator: FollowCoordinator(store: s.store, performer: source))
    #expect(!model.canDisplayControl(for: unknown, owner: s.base.owner))
    model.requestFollow(unknown, owner: s.base.owner, confirmation: nil, required: false)
    #expect(await s.transport.writes == 0)
    if !succeeds { await s.configure("preflight-failed") }
    do {
      _ = try await user(s, mode: "allowed")
      #expect(succeeds)
    } catch { #expect(!succeeds) }
    let rows = try await TimelineProjector().project(s.store.snapshot(snapshot.binding))
      .flatMap(\.children)
    let current = try #require(
      rows.compactMap { if case .user(let user) = $0.content { user } else { nil } }.first)
    #expect(model.canDisplayControl(for: current, owner: s.base.owner) == succeeds)
    if succeeds {
      await s.transport.route("create.json", to: .object(["id_str": .string(current.id.userID)]))
      await s.transport.arm("POST")
    }
    model.requestFollow(current, owner: s.base.owner, confirmation: nil, required: false)
    if succeeds {
      try await withTestDeadline(.seconds(5)) { _ = try await s.transport.entered.next() }
      s.transport.release.release()
      try await RoostTestSupport.waitForObservation(
        { !model.isPending(current, owner: s.base.owner) }, timeout: .seconds(5))
      #expect(model.failure == nil)
    }
    #expect(await s.transport.writes == (succeeds ? 1 : 0))
  }
  @Test(arguments: [false, true])
  func directFollowServiceRejectsSelfBeforePOSTAndAcceptsPeer(_ own: Bool) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let id = own ? s.base.owner.id.userID : "900001"
    await s.transport.route("create.json", to: .object(["id_str": .string(id)]))
    let source = LiveFollowing(context: s.context, catalog: ReviewedFollowCatalog())
    if own {
      await #expect(throws: (any Error).self) {
        try await source.setFollowing(true, user: UserIdentity(userID: id), owner: s.base.owner)
      }
    } else {
      #expect(
        try await source.setFollowing(true, user: UserIdentity(userID: id), owner: s.base.owner)
          == .applied)
    }
    #expect(await s.transport.writes == (own ? 0 : 1))
  }
}

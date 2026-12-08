import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(4)))
struct ExploreReadOrderingTests {
  private func entries(_ id: String, surface: String) -> [JSONValue] {
    let entry: JSONValue
    if surface == "connect" {
      entry = .object([
        "entryId": .string(id), "sortIndex": .string("100"),
        "content": .object([
          "itemContent": .object([
            "__typename": .string("TimelineUser"),
            "user_results": .object(["result": ProfileTimelineWire.user(id)]),
          ])
        ]),
      ])
    } else {
      entry = ProfileTimelineWire.entry(
        id, tweet: ProfileTimelineWire.tweet(id, author: "SYNTHETIC-author"))
    }
    return [entry, ProfileTimelineWire.cursor("SYNTHETIC cursor/+=& " + id)]
  }
  private func route(_ s: ExploreTestSystem, surface: String, id: String) async {
    let timeline = ExploreTestSystem.timeline(entries(id, surface: surface))
    if surface == "explore" {
      await s.transport.route("ExplorePage", to: ExploreTestSystem.overview(timeline))
    } else if surface == "connect" {
      await s.transport.route(
        "ConnectTabTimeline",
        to: .object([
          "data": .object(["connect_tab_timeline": .object(["timeline": timeline])])
        ]))
    } else {
      await s.transport.route(
        "GenericTimelineById",
        to: .object([
          "data": .object(["timeline": .object(["timeline": timeline])])
        ]))
    }
  }
  private func wait(_ model: TimelinePageModel, id: String) async throws {
    try await RoostTestSupport.waitForObservation(
      {
        model.state?.entries.contains { $0.id.entryID.contains(id) } == true
      }, timeout: .seconds(5))
  }
  @Test(arguments: ["explore", "segment", "story-top", "story-latest", "connect"], [false, true])
  func refreshAndAppendReverseCompletionsRespectEachPageGeneration(
    _ surface: String, _ refreshFirst: Bool
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    _ = try await s.readSurface(surface, entries: entries("SYNTHETIC-initial", surface: surface))
    let reader = TimelineReader(
      store: s.store,
      cache: try TimelineFileCache(root: s.base.root.appendingPathComponent("order-cache")),
      source: LiveTimelineDataSource(context: s.context, catalog: ReviewedTimelineCatalog()))
    let model = TimelinePageModel()
    defer { model.stop() }
    model.start(query: s.query(surface), account: s.base.owner, reader: reader)
    try await wait(model, id: "SYNTHETIC-initial")
    // The projection can arrive before the initial load's final callback removes its job.
    // Await that real job before requesting append; observing rows alone is not a drain.
    await model.refresh()
    let operation =
      surface == "explore"
      ? "ExplorePage" : surface == "connect" ? "ConnectTabTimeline" : "GenericTimelineById"
    if refreshFirst {
      await route(s, surface: surface, id: "SYNTHETIC-new")
      await s.transport.arm(operation)
      let refresh = Task { await model.refresh() }
      try await withTestDeadline(.seconds(5)) { _ = try await s.transport.entered.next() }
      let beforeAppend = await s.transport.requests.count
      model.load(.append)
      #expect(await s.transport.requests.count == beforeAppend)
      s.transport.release.release()
      await refresh.value
      try await wait(model, id: "SYNTHETIC-new")
    } else if surface == "connect" {
      #expect(model.state?.cursors[.bottom] == nil)
      let before = await s.transport.requests.count
      model.load(.append)
      await route(s, surface: surface, id: "SYNTHETIC-new")
      await model.refresh()
      try await wait(model, id: "SYNTHETIC-new")
      #expect(await s.transport.requests.count == before + 1)
    } else {
      await route(s, surface: surface, id: "SYNTHETIC-stale")
      await s.transport.arm(operation)
      model.load(.append)
      try await withTestDeadline(.seconds(5)) { _ = try await s.transport.entered.next() }
      let held = await s.transport.ordinal
      await route(s, surface: surface, id: "SYNTHETIC-new")
      let refresh = Task { await model.refresh() }
      try await wait(model, id: "SYNTHETIC-new")
      s.transport.release.release()
      try await withTestDeadline(.seconds(5)) {
        _ = try await s.transport.completed.next(where: { $0 == held })
      }
      await refresh.value
      #expect(model.state?.entries.contains { $0.id.entryID.contains("SYNTHETIC-stale") } == false)
    }
    #expect(model.phase == .ready)
    #expect(await s.transport.writes == 0)
  }
}

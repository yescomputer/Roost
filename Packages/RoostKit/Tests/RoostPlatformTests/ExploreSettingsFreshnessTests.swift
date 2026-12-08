import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import RoostTestSupport
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(4))) struct ExploreSettingsFreshnessTests {
  @Test(
    arguments: ["set", "restore", "known-to-missing"],
    [
      "prewrite-read", "post-dispatch-pre-ack", "preunknown-read", "coalesced-late-consumer",
      "late-install", "two-fresh", "cancel-one-fresh", "different-profile", "cache-only",
      "postunknown-fresh",
    ])
  func actualInitiationOrderControlsConfirmationAndUnknownBarrier(
    _ direction: String, _ schedule: String
  ) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    if direction == "restore" {
      #expect(
        await s.settings.change(.currentLocation, to: false, owner: s.base.owner).outcome
          == .confirmed(.ack))
    }
    let intended = direction == "restore"
    if ["two-fresh", "cancel-one-fresh", "different-profile"].contains(schedule) {
      await s.transport.arm("get_explore_settings.json")
      let first = Task { try await s.settings.read(owner: s.base.owner, fresh: true) }
      _ = try await s.transport.entered.next()
      if schedule == "cancel-one-fresh" { first.cancel() }
      let second = try await s.settings.read(owner: s.base.owner, fresh: true)
      s.transport.release.release()
      if schedule == "cancel-one-fresh" {
        await #expect(throws: (any Error).self) { try await first.value }
      } else {
        let old = try await first.value
        #expect(try #require(old.observation).sequence < #require(second.observation).sequence)
      }
      #expect(await s.transport.requests.filter { $0.httpMethod == "GET" }.count >= 2)
      return
    }
    if schedule == "post-dispatch-pre-ack" {
      await s.transport.arm("POST")
      let write = Task {
        await s.settings.change(.currentLocation, to: intended, owner: s.base.owner)
      }
      _ = try await s.transport.entered.next()
      let middle = try await s.settings.read(owner: s.base.owner, fresh: true)
      s.transport.release.release()
      let result = await write.value
      #expect(result.outcome == .confirmed(.ack))
      #expect(try #require(result.observation).sequence > #require(middle.observation).sequence)
      return
    }
    await s.configure("timeout-after")
    await s.transport.arm("get_explore_settings.json")
    let fresh = schedule != "coalesced-late-consumer" && schedule != "cache-only"
    let older = Task { try await s.settings.read(owner: s.base.owner, fresh: fresh) }
    _ = try await s.transport.entered.next()
    var consumer: Task<ExploreRead<ExploreSettings>, any Error>?
    if schedule == "coalesced-late-consumer" {
      let stream = await s.pipeline.debugReadFlights()
      consumer = Task { try await s.settings.read(owner: s.base.owner, fresh: false) }
      try await withTestDeadline(.seconds(5)) {
        for await stats in stream { if stats.waiters >= 2 { return } }
        throw TestWaitFailure.timedOut
      }
    }
    let unknown = await s.settings.change(.currentLocation, to: intended, owner: s.base.owner)
    #expect(unknown.outcome == .unknown && unknown.dispatched)
    s.transport.release.release()
    let late = try await older.value
    #expect(late.blocked)
    if let consumer { #expect(try await consumer.value.observation == late.observation) }
    let blocked = await s.settings.change(.personalizedTrends, to: false, owner: s.base.owner)
    #expect(blocked.attempt == unknown.attempt)
    if direction == "known-to-missing" {
      await s.transport.replace(.object([:]))
      await #expect(throws: (any Error).self) {
        try await s.settings.read(owner: s.base.owner, fresh: true)
      }
      #expect(
        await s.settings.change(.currentLocation, to: intended, owner: s.base.owner).attempt
          == unknown.attempt)
      await s.transport.replace(ExploreTestTransport.original)
    }
    await s.configure("success")
    let current = try await s.settings.read(owner: s.base.owner, fresh: true)
    #expect(!current.blocked)
    #expect(try #require(current.observation).sequence > #require(late.observation).sequence)
    let next = await s.settings.change(.currentLocation, to: intended, owner: s.base.owner)
    #expect(next.attempt != unknown.attempt && next.outcome == .confirmed(.ack))
  }
  @Test(arguments: [false, true], [false, true])
  func togglesPreserveAllOtherFieldsAcrossAllCombinations(_ current: Bool, _ personalized: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    var wire = try #require(ExploreTestTransport.original.objectValue)
    wire["use_current_location"] = .bool(current)
    wire["use_personalized_trends"] = .bool(personalized)
    await s.transport.replace(.object(wire))
    for field in ExploreSetting.allCases {
      let original = try await s.settings.read(owner: s.base.owner, fresh: true).value
      let target = field == .currentLocation ? !current : !personalized
      let changed = await s.settings.change(field, to: target, owner: s.base.owner)
      #expect(changed.outcome == .confirmed(.ack))
      let restored = await s.settings.change(field, to: !target, owner: s.base.owner)
      #expect(restored.value == original && restored.outcome == .confirmed(.ack))
    }
  }
  @Test(arguments: [0, 1, 2])
  func locationRestoreRetainsEntireOriginalArrayAndUsesZeroOnlyForEmpty(_ count: Int) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    var wire = try #require(ExploreTestTransport.original.objectValue)
    let originalPlaces: [JSONValue] = (0..<count).map {
      .object([
        "name": .string("SYNTHETIC original \($0)"),
        "place_id": .string("SYNTHETIC-original-\($0)/+=&"),
      ])
    }
    wire["places"] = .array(originalPlaces)
    await s.transport.replace(.object(wire))
    let selection = try await s.settings.locations(prefix: "字 +&/=", owner: s.base.owner)
    let changed = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    #expect(changed.outcome == .confirmed(.ack))
    let restored = await s.settings.restorePlaces(owner: s.base.owner)
    #expect(restored.value?.places == originalPlaces && restored.outcome == .confirmed(.ack))
    let post = try #require(await s.transport.requests.last(where: { $0.httpMethod == "POST" }))
    let expected =
      count == 0 ? "0" : (0..<count).map { "SYNTHETIC-original-\($0)/+=&" }.joined(separator: ",")
    #expect(await s.transport.fields(post) == ["places": expected])
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

/// Public service/model behavior with a synthetic HTTP boundary and real request ownership.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)))
struct ExplorePlacesRecoveryTests {
  @Test func throttledUndoPreservesBaselineAndWaitsForAnExplicitRetry() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let wake = TestSuspension()
    let cooldown = LocalRequestCooldown(wait: { _ in try await wake.wait() })
    let model = ExploreSettingsModel(source: s.settings, cooldown: cooldown, owner: s.base.owner)
    await model.load()
    let original = try #require(model.value)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await model.select(try #require(selection.choices.first), from: selection)
    await s.configure("prepare-throttle")
    await model.undoPlaces()
    #expect(model.result?.dispatched == false && model.result?.localRetryAfter == .seconds(30))
    #expect(model.placesRecovery == .available && !model.canRestorePlaces && cooldown.waiting)
    let requests = await s.transport.requests.count
    await model.undoPlaces()
    await model.load()
    await model.change(.currentLocation, to: false)
    #expect(await s.transport.requests.count == requests)
    #expect(await s.transport.writes == 1)
    await s.configure("success")
    wake.release()
    try await waitForObservation { !cooldown.waiting }
    #expect(model.canRestorePlaces)
    #expect(await s.transport.requests.count == requests)
    #expect(await s.transport.writes == 1)
    await model.undoPlaces()
    #expect(model.value == original && !model.canRestorePlaces)
    #expect(await s.transport.writes == 2)
  }

  @Test func failedUndoReadKeepsOriginalAndAConflictingReadExplainsWhyItCannotRestore() async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await model.select(try #require(selection.choices.first), from: selection)
    let applied = model.value
    await s.configure("prepare-failed")
    await model.undoPlaces()
    #expect(model.result?.dispatched == false && model.value == applied)
    #expect(model.canRestorePlaces)
    #expect(await s.transport.writes == 1)
    await s.configure("preflight-failed")
    await model.load()
    #expect(model.failed && !model.canRestorePlaces && model.value == applied && !model.writable)
    await s.configure("success")
    await s.transport.replace(ExploreTestTransport.original)
    await model.load()
    let conflict = await s.settings.restorePlaces(owner: s.base.owner)
    #expect(conflict.outcome == .notSent(.changed) && !conflict.dispatched)
    #expect(model.placesRecovery == .conflict && !model.canRestorePlaces)
    #expect(await s.transport.writes == 1)
  }

  private func seed(_ s: ExploreTestSystem) async throws -> ExploreSettings {
    var wire = ExploreTestTransport.original.objectValue!
    wire["places"] = .array([
      .object([
        "place_id": .string("SYNTHETIC-before/+=&"), "name": .string("SYNTHETIC original first"),
        "future_field": .object(["SYNTHETIC": .integer(7)]),
      ]),
      .object([
        "place_id": .string("SYNTHETIC-before-second"),
        "name": .string("SYNTHETIC original second"),
      ]),
    ])
    await s.transport.replace(.object(wire))
    return try await s.settings.read(owner: s.base.owner, fresh: true).value
  }
  @Test func lostPlaceWritePreservesCompleteOriginalForFreshlyConfirmedUndo() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await s.configure("timeout-after")
    let write = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    #expect(write.outcome == .unknown && write.dispatched)
    await s.configure("success")
    let fresh = try await s.settings.read(owner: s.base.owner, fresh: true)
    #expect(!fresh.blocked)
    let restore = await s.settings.restorePlaces(owner: s.base.owner)
    #expect(restore.outcome == .confirmed(.ack))
    #expect(restore.value == original)
    #expect(try await s.settings.read(owner: s.base.owner, fresh: true).value == original)
    #expect(await s.transport.writes == 2)
  }
  @Test func lostSecondPlaceEditRestoresItsOwnCompleteBaseline() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    _ = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let first = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    let beforeSecond = try #require(first.value)
    await s.configure("timeout-after")
    #expect(await s.settings.clearPlaces(owner: s.base.owner).outcome == .unknown)
    await s.configure("success")
    let fresh = try await s.settings.read(owner: s.base.owner, fresh: true)
    #expect(fresh.value.places.isEmpty && !fresh.blocked)
    let restore = await s.settings.restorePlaces(owner: s.base.owner)
    #expect(restore.outcome == .confirmed(.ack) && restore.value == beforeSecond)
    #expect(await s.transport.writes == 3)
  }
  @Test(arguments: [false, true])
  func modelOffersUndoAfterIntentIsFreshlyConfirmedAndKeepsNormalUndoControl(_ lost: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await s.configure(lost ? "timeout-after" : "success")
    await model.select(try #require(selection.choices.first), from: selection)
    if lost { #expect(model.result?.outcome == .unknown && !model.canRestorePlaces) }
    await s.configure("success")
    await model.load()
    #expect(model.canRestorePlaces && model.writable)
    await model.undoPlaces()
    #expect(model.value == original && model.result?.outcome == .confirmed(.ack))
    #expect(!model.canRestorePlaces)
  }
  @Test(arguments: [false, true])
  func externalChangeAfterLostPlaceWriteKeepsConflictAndNeverOverwrites(_ secondEdit: Bool)
    async throws
  {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    _ = try await seed(s)
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    let location = try #require(selection.choices.first)
    if secondEdit { await model.select(location, from: selection) }
    await s.configure("timeout-after")
    if secondEdit {
      await model.clearPlaces()
    } else {
      await model.select(location, from: selection)
    }
    let pending = try #require(model.result)
    #expect(pending.outcome == .unknown && !model.canRestorePlaces)
    var external = ExploreTestTransport.original.objectValue!
    external["places"] = .array([
      .object([
        "place_id": .string("SYNTHETIC-external"), "name": .string("SYNTHETIC external change"),
      ])
    ])
    await s.transport.replace(.object(external))
    await s.configure("success")
    await model.load()
    #expect(!model.writable && !model.canRestorePlaces && model.result?.outcome == .unknown)
    let count = await s.transport.writes
    await model.undoPlaces()
    let refused = await s.settings.restorePlaces(owner: s.base.owner)
    #expect(refused.attempt == pending.attempt)
    #expect(await s.transport.writes == count)
    #expect(try await s.settings.read(owner: s.base.owner, fresh: true).blocked)
    #expect(await s.transport.settings == .object(external))
  }
  @Test func predatingAndCacheOnlyReadsCannotAuthorizeLostPlaceWriteUndo() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await s.transport.arm("get_explore_settings.json")
    let older = Task { try await s.settings.read(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.entered.next()
    await s.configure("timeout-after")
    let pending = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    s.transport.release.release()
    let old = try await older.value
    #expect(old.blocked && old.value == original)
    await s.configure("success")
    let cached = try await s.settings.read(owner: s.base.owner, fresh: false)
    #expect(cached.blocked && cached.value != original)
    #expect(await s.settings.restorePlaces(owner: s.base.owner).attempt == pending.attempt)
    #expect(await s.transport.writes == 1)
    #expect(!(try await s.settings.read(owner: s.base.owner, fresh: true)).blocked)
    #expect(await s.settings.restorePlaces(owner: s.base.owner).value == original)
  }
  @Test(arguments: ["prepare-failed", "refused-200", "refused-4xx"])
  func failedNextPlaceEditPreservesEarlierConfirmedUndo(_ fault: String) async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    #expect(
      await s.settings.select(
        try #require(selection.choices.first), from: selection, owner: s.base.owner
      ).outcome == .confirmed(.ack))
    await s.configure(fault)
    let failed = await s.settings.clearPlaces(owner: s.base.owner)
    #expect(failed.outcome != .unknown && failed.outcome != .confirmed(.ack))
    await s.configure("success")
    #expect(await s.settings.restorePlaces(owner: s.base.owner).value == original)
  }
  @Test func unknownUndoRetiresOnlyAfterFreshReadMatchesFullRestoration() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let model = ExploreSettingsModel(source: s.settings, owner: s.base.owner)
    await model.load()
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await model.select(try #require(selection.choices.first), from: selection)
    await s.configure("timeout-after")
    await model.undoPlaces()
    #expect(model.result?.outcome == .unknown && !model.canRestorePlaces)
    await s.configure("success")
    await model.load()
    #expect(model.value == original && model.writable && !model.canRestorePlaces)
    await model.undoPlaces()
    #expect(await s.transport.writes == 2)
  }
  @Test func sessionRetirementAndNewServiceCannotBorrowAnOldUndoBaseline() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    _ = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    _ = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    let fresh = LiveExploreSettings(context: s.context)
    #expect(!((await fresh.restorePlaces(owner: s.base.owner)).dispatched))
    await s.settings.retain([])
    await s.settings.retain([s.base.owner])
    #expect(!((await s.settings.restorePlaces(owner: s.base.owner)).dispatched))
    #expect(await s.transport.writes == 1)
  }
  @Test func aPredatingReadCannotInvalidateAConfirmedNewerUndo() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    let original = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await s.transport.arm("get_explore_settings.json")
    let older = Task { try await s.settings.read(owner: s.base.owner, fresh: true) }
    _ = try await s.transport.entered.next()
    _ = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    s.transport.release.release()
    _ = try await older.value
    #expect(await s.settings.restorePlaces(owner: s.base.owner).value == original)
  }
  @Test func anOlderMatchingReadCannotClearANewerObservedExternalConflict() async throws {
    let s = try await ExploreTestSystem.make()
    defer { s.base.close() }
    _ = try await seed(s)
    let selection = try await s.settings.locations(prefix: "", owner: s.base.owner)
    await s.configure("timeout-after")
    let pending = await s.settings.select(
      try #require(selection.choices.first), from: selection, owner: s.base.owner)
    #expect(pending.outcome == .unknown)
    await s.configure("success")
    await s.transport.arm("get_explore_settings.json")
    let older = Task { try await s.settings.read(owner: s.base.owner, fresh: true) }
    try await withTestDeadline(.seconds(5)) { _ = try await s.transport.entered.next() }
    var external = ExploreTestTransport.original.objectValue!
    external["places"] = .array([
      .object([
        "place_id": .string("SYNTHETIC-newer-external"), "name": .string("SYNTHETIC external"),
      ])
    ])
    await s.transport.replace(.object(external))
    #expect(try await s.settings.read(owner: s.base.owner, fresh: true).blocked)
    s.transport.release.release()
    #expect(try await older.value.blocked)
    #expect(await s.settings.restorePlaces(owner: s.base.owner).attempt == pending.attempt)
    #expect(await s.transport.writes == 1)
    #expect(await s.transport.settings == .object(external))
  }
}

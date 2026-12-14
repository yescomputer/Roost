import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostLive

@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct SearchListFreshnessTests {
  enum Reader: CaseIterable, Sendable { case safety, muting, banner }
  struct Snapshot: Sendable {
    let value: Bool?
    let observation: RequestObservation?
  }
  struct Sources {
    let safety: LiveSearchSafety
    let lists: LiveListAppearance
    let banners: LiveListBanners
    init(_ s: SearchListMutationSystem) throws {
      safety = LiveSearchSafety(context: s.context)
      lists = LiveListAppearance(context: s.context)
      banners = LiveListBanners(
        context: s.context, journal: s.journal, wait: try ProcessingWaitPolicy())
    }
    func read(_ reader: Reader, owner: AccountRef, fresh: Bool) async throws -> Snapshot {
      switch reader {
      case .safety:
        let result = try await safety.read(owner: owner, fresh: fresh)
        return Snapshot(value: result.value.optInFiltering, observation: result.observation)
      case .muting:
        let result = try await lists.read("SYNTHETIC-list", owner: owner, fresh: fresh)
        return Snapshot(value: result.value.muting, observation: result.observation)
      case .banner:
        let result = try await banners.read("SYNTHETIC-list", owner: owner, fresh: fresh)
        let value: Bool?
        switch result.value.banner {
        case .custom: value = true
        case .defaultImage: value = false
        case nil: value = nil
        }
        return Snapshot(value: value, observation: result.observation)
      }
    }
  }
  func path(_ reader: Reader) -> String {
    reader == .safety ? "searchSafetyReadonly" : "ListByRestId"
  }
  func set(_ value: Bool, reader: Reader, system s: SearchListMutationSystem) async {
    switch reader {
    case .safety:
      await s.transport.setSafety(SearchSafety(optInBlocking: true, optInFiltering: value))
    case .muting: await s.transport.setMuted(value)
    case .banner: await s.transport.setMedia(value ? "SYNTHETIC-media" : nil)
    }
  }
  @Test(arguments: Reader.allCases, [false, true])
  func freshReadUsesItsOwnHTTPAndKeepsTheActualDispatchOrder(_ reader: Reader, _ initial: Bool)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let sources = try Sources(s)
    await set(initial, reader: reader, system: s)
    await s.transport.arm(path(reader))
    let old = Task { try await sources.read(reader, owner: s.base.owner, fresh: false) }
    _ = try await s.transport.held.next()
    await set(!initial, reader: reader, system: s)
    let fresh = try await sources.read(reader, owner: s.base.owner, fresh: true)
    s.transport.release.release()
    let stale = try await old.value
    #expect(stale.value == initial && fresh.value == !initial)
    let a = try #require(stale.observation)
    let b = try #require(fresh.observation)
    #expect(a.clock == b.clock && a.owner == b.owner && a.sequence < b.sequence)
    #expect(await s.transport.requests.count == 2)
  }
  @Test(arguments: Reader.allCases)
  func ordinaryLateConsumerRetainsTheFirstHTTPOrdinal(_ reader: Reader) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let sources = try Sources(s)
    await s.transport.arm(path(reader))
    defer { s.transport.release.release() }
    let first = Task { try await sources.read(reader, owner: s.base.owner, fresh: false) }
    _ = try await s.transport.held.next()
    let flights = await s.context.sender.pipeline.debugReadFlights()
    let second = Task { try await sources.read(reader, owner: s.base.owner, fresh: false) }
    try await withTestDeadline(.seconds(15)) {
      for await state in flights { if state.waiters == 2 { return } }
      throw TestWaitFailure.timedOut
    }
    s.transport.release.release()
    let a = try await first.value
    let b = try await second.value
    #expect(a.observation == b.observation)
    #expect(await s.transport.requests.count == 1)
  }
  @Test(arguments: Reader.allCases)
  func cancellingOneFreshConsumerLeavesTheOtherRequestUsable(_ reader: Reader) async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let sources = try Sources(s)
    await s.transport.arm(path(reader))
    let cancelled = Task { try await sources.read(reader, owner: s.base.owner, fresh: true) }
    _ = try await s.transport.held.next()
    cancelled.cancel()
    let current = try await sources.read(reader, owner: s.base.owner, fresh: true)
    s.transport.release.release()
    await #expect(throws: (any Error).self) { try await cancelled.value }
    #expect(current.observation?.owner == s.base.owner)
    #expect(await s.transport.requests.count == 2)
  }
  @Test(arguments: Reader.allCases, [false, true])
  func confirmationCannotJoinAPreWriteSnapshotInEitherDirection(_ reader: Reader, _ desired: Bool)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let sources = try Sources(s)
    await set(!desired, reader: reader, system: s)
    await s.transport.arm(path(reader))
    let old = Task { try await sources.read(reader, owner: s.base.owner, fresh: false) }
    _ = try await s.transport.held.next()
    let result: PostActionResult<ListAppearanceRead>?
    let safety: PostActionResult<SearchSafetyRead>?
    switch reader {
    case .safety:
      safety = await sources.safety.change(.filtering, enabled: desired, owner: s.base.owner)
      result = nil
    case .muting:
      result = await sources.lists.changeMuting(
        desired, listID: "SYNTHETIC-list", owner: s.base.owner)
      safety = nil
    case .banner:
      result = await sources.banners.changeBanner(
        desired ? try SyntheticPhotoFixture.banner(in: s.base.root) : nil,
        listID: "SYNTHETIC-list", owner: s.base.owner)
      safety = nil
    }
    s.transport.release.release()
    let stale = try await old.value
    #expect(stale.value == !desired)
    let wire = await s.transport.requests
    if reader == .safety {
      // Search safety is confirmed by the write's acknowledgement, without a read-back; the
      // pre-write snapshot still cannot stand in for it.
      #expect(safety?.outcome == .confirmed(.ack))
      #expect(safety?.value?.value.optInFiltering == desired)
      #expect(wire.last?.httpMethod == "POST")
      return
    }
    // Muting and banners are confirmed by their own answers too; the held pre-write read
    // never stands in for them and no read follows the write.
    #expect(result?.outcome == .confirmed(.ack))
    #expect(wire.last?.httpMethod == "POST")
  }
  @Test(arguments: [false, true])
  func aPreUnknownBannerReadCannotRetireAnAttemptThatDidNotExistAtItsDispatch(_ remove: Bool)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let sources = try Sources(s)
    // The suspended response already matches the eventual desired state.
    await s.transport.setMedia(remove ? nil : "SYNTHETIC-media")
    await s.transport.arm("ListByRestId")
    let old = Task {
      try await sources.banners.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    }
    _ = try await s.transport.held.next()
    if remove { await s.transport.setMedia("SYNTHETIC-before") }
    await s.transport.configure(.timeout, operation: remove ? "DeleteListBanner" : "EditListBanner")
    let result = await sources.banners.changeBanner(
      remove ? nil : try SyntheticPhotoFixture.banner(in: s.base.root),
      listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(result.outcome == .unknown)
    s.transport.release.release()
    _ = try await old.value
    #expect(try await sources.banners.pending(listID: "SYNTHETIC-list", owner: s.base.owner) != nil)
    await s.transport.configure()
    _ = try await sources.banners.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
    #expect(try await sources.banners.pending(listID: "SYNTHETIC-list", owner: s.base.owner) == nil)
  }
}

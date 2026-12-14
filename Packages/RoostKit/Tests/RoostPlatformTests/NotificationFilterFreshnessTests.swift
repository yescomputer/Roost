import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostLive

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct NotificationFilterFreshnessTests {
  enum Reader: Sendable, CaseIterable { case keywords, quality, advanced, community }
  func read(_ route: Reader, system s: NotificationFilterTestSystem, fresh: Bool) async throws
    -> RequestObservation?
  {
    let reader = LiveNotificationFilterReads(context: s.context)
    switch route {
    case .keywords: return try await reader.keywords(owner: s.base.owner, fresh: fresh).observation
    case .quality: return try await reader.quality(owner: s.base.owner, fresh: fresh).observation
    case .advanced: return try await reader.advanced(owner: s.base.owner, fresh: fresh).observation
    case .community:
      // The shared reviewed reader is the same code called after the separately tested membership gate.
      return try await reader.read(
        .rweb091Web1, owner: s.base.owner, fresh: fresh,
        values: ["communityId": .string("SYNTHETIC-community")],
        decode: CommunityNotificationSettings.decode
      ).observation
    }
  }
  func path(_ route: Reader) -> String {
    switch route {
    case .keywords: "keywords"
    case .quality: "quality"
    case .advanced: "advanced"
    case .community: "community"
    }
  }
  @Test(arguments: Reader.allCases)
  func ordinaryLateConsumerRetainsActualHTTPOrdinalAndUsesOneFlight(_ reader: Reader) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.arm(path(reader))
    let stream = await s.pipeline.debugReadFlights()
    let first = Task { try await read(reader, system: s, fresh: false) }
    _ = try await s.transport.held.next()
    let second = Task { try await read(reader, system: s, fresh: false) }
    try await withTestDeadline(.seconds(5)) {
      for await stats in stream { if stats.waiters == 2 { return } }
      throw TestWaitFailure.timedOut
    }
    s.transport.release.release()
    let a = try await first.value
    let b = try await second.value
    #expect(a != nil && a == b)
    #expect(await s.transport.requests.count == 1)
  }
  @Test(arguments: Reader.allCases, [false, true])
  func freshReadsHaveDistinctHTTPsAndCancellingOneCannotCancelTheOther(
    _ reader: Reader, _ cancel: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.arm(path(reader))
    let old = Task { try await read(reader, system: s, fresh: true) }
    _ = try await s.transport.held.next()
    if cancel { old.cancel() }
    let current = try #require(try await read(reader, system: s, fresh: true))
    s.transport.release.release()
    if cancel {
      await #expect(throws: (any Error).self) { try await old.value }
    } else {
      let previous = try #require(try await old.value)
      #expect(
        previous.clock == current.clock && previous.owner == current.owner
          && previous.sequence < current.sequence)
    }
    #expect(await s.transport.requests.count == 2)
  }
  /// A settings read that began before an unknown write cannot lift that write's barrier, even
  /// when it answers the attempted value; only a later fresh read can.
  @Test(arguments: [Reader.quality, .advanced], [false, true])
  func preUnknownSettingReadCannotUnlockALaterWrite(_ route: Reader, _ value: Bool) async throws {
    let s = try await NotificationFilterTestSystem.make(.timeout)
    defer { s.base.close() }
    func read() async throws {
      if route == .quality {
        _ = try await s.settings.quality(owner: s.base.owner, fresh: true)
      } else {
        _ = try await s.settings.advanced(owner: s.base.owner, fresh: true)
      }
    }
    func change(_ value: Bool) async -> (attempt: UUID, outcome: PostActionOutcome) {
      if route == .quality {
        let result = await s.settings.changeQuality(value, owner: s.base.owner)
        return (result.attempt, result.outcome)
      }
      let result = await s.settings.changeAdvanced(.newUsers, value: value, owner: s.base.owner)
      return (result.attempt, result.outcome)
    }
    if route == .quality {
      await s.transport.setQuality(!value)
    } else {
      await s.transport.setAdvanced(
        Dictionary(
          uniqueKeysWithValues: AdvancedNotificationFilter.allCases.map { ($0.rawValue, !value) }))
    }
    await s.transport.arm(path(route))
    let old = Task { try await read() }
    _ = try await s.transport.held.next()
    let first = await change(value)
    #expect(first.outcome == .unknown)
    s.transport.release.release()
    _ = try await old.value
    await s.transport.configure(.none)
    #expect(await change(!value).attempt == first.attempt)
    #expect(await s.transport.writes == 1)
    try await read()
    #expect(await change(!value).outcome == .confirmed(.ack))
  }
}

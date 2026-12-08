import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct SearchListMutationTests {
  enum Route: Sendable, CaseIterable { case safety, mute, unmute }
  @Test(
    arguments: Route.allCases,
    [
      PostActionFault.none, .materialOffline, .materialEnvelope, .headerOffline, .headerInvalid,
      .refusal, .httpRefusal, .missingACK, .timeout, .connection, .cancelled, .readFailure,
      .wrongRead,
    ])
  func eachWriteClassifiesItsOwnDispatchAndRequiresFreshMatchingRead(
    _ route: Route, _ fault: PostActionFault
  ) async throws {
    let s = try await SearchListMutationSystem.make(fault)
    defer { s.base.close() }
    let result: PostActionOutcome
    let dispatched: Bool
    if route == .safety {
      let r = await LiveSearchSafety(context: s.context).change(
        .filtering, enabled: false, owner: s.base.owner)
      result = r.outcome
      dispatched = r.dispatched
    } else {
      await s.transport.setMuted(route == .unmute)
      let r = await LiveListAppearance(context: s.context).changeMuting(
        route == .mute, listID: "SYNTHETIC-list", owner: s.base.owner)
      result = r.outcome
      dispatched = r.dispatched
    }
    let writes = await s.transport.writes
    let before = [.materialOffline, .materialEnvelope, .headerOffline, .headerInvalid].contains(
      fault)
    #expect(dispatched == !before && writes.count == (before ? 0 : 1))
    if before {
      guard case .notSent = result else {
        Issue.record("Preparation became a sent write")
        return
      }
    } else if [.refusal, .httpRefusal].contains(fault) {
      #expect(result == .refused([186]))
    } else if [.none, .readFailure, .wrongRead].contains(fault) {
      #expect(result == .confirmed(.ack))
    } else {
      #expect(result == .unknown)
    }
    if fault == .none {
      let wire = await s.transport.requests
      let post = try #require(wire.firstIndex { $0.httpMethod == "POST" })
      if route == .safety {
        // Cold call without a cached read fetches the baseline once, then confirms on the POST ACK.
        #expect(wire.count == 2 && post == 1 && wire[0].httpMethod == "GET")
      } else {
        // List muting sends its write alone; `"Done"` confirms it.
        #expect(wire.count == 1 && post == 0)
      }
    }
  }
  @Test(
    arguments: [(false, false), (false, true), (true, false), (true, true)],
    SearchSafetySetting.allCases)
  func completeSafetyWritePreservesTheOtherFreshBoolean(
    _ pair: (Bool, Bool), _ setting: SearchSafetySetting
  ) async throws {
    let (blocking, filtering) = pair
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    let before = SearchSafety(optInBlocking: blocking, optInFiltering: filtering)
    await s.transport.setSafety(before)
    let changed = await LiveSearchSafety(context: s.context).change(
      setting,
      enabled: setting == .blocking ? !blocking : !filtering, owner: s.base.owner)
    #expect(changed.outcome == .confirmed(.ack))
    let body = try #require(await s.transport.requests.first { $0.httpMethod == "POST" }?.httpBody)
    let actual = try JSONDecoder().decode(SearchSafety.self, from: body)
    #expect(
      actual == before.changing(setting, enabled: setting == .blocking ? !blocking : !filtering))
  }
  @Test(arguments: Route.allCases, [false, true])
  func preUnknownReadCannotUnlockAnotherWrite(_ route: Route, _ freshOld: Bool) async throws {
    let s = try await SearchListMutationSystem.make(.timeout)
    defer { s.base.close() }
    let safety = LiveSearchSafety(context: s.context)
    let lists = LiveListAppearance(context: s.context)
    let path = route == .safety ? "searchSafetyReadonly" : "ListByRestId"
    await s.transport.setMuted(route == .unmute)
    await s.transport.arm(path)
    let old = Task {
      if route == .safety {
        _ = try await safety.read(owner: s.base.owner, fresh: freshOld)
      } else {
        _ = try await lists.read("SYNTHETIC-list", owner: s.base.owner, fresh: freshOld)
      }
    }
    _ = try await s.transport.held.next()
    let attempt: UUID
    if route == .safety {
      let r = await safety.change(.filtering, enabled: false, owner: s.base.owner)
      #expect(r.outcome == .unknown)
      attempt = r.attempt
    } else {
      let r = await lists.changeMuting(
        route == .mute, listID: "SYNTHETIC-list", owner: s.base.owner)
      #expect(r.outcome == .unknown)
      attempt = r.attempt
    }
    s.transport.release.release()
    try await old.value
    await s.transport.configure()
    if route == .safety {
      #expect(
        await safety.change(.filtering, enabled: true, owner: s.base.owner).attempt == attempt)
      _ = try await safety.read(owner: s.base.owner, fresh: true)
      #expect(
        await safety.change(.filtering, enabled: true, owner: s.base.owner).outcome
          == .confirmed(.ack))
    } else {
      #expect(
        await lists.changeMuting(route != .mute, listID: "SYNTHETIC-list", owner: s.base.owner)
          .attempt == attempt)
      _ = try await lists.read("SYNTHETIC-list", owner: s.base.owner, fresh: true)
      #expect(
        await lists.changeMuting(route != .mute, listID: "SYNTHETIC-list", owner: s.base.owner)
          .outcome == .confirmed(.ack))
    }
    #expect(await s.transport.writes.count == 2)
  }
  @Test(arguments: Route.allCases, [false, true])
  func sessionChangeBeforeAndAfterDispatchCannotConfirm(_ route: Route, _ afterDispatch: Bool)
    async throws
  {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.configure(after: { _, write in
      if write == afterDispatch { _ = try await s.base.loginAgain() }
    })
    let sent: Bool
    let outcome: PostActionOutcome
    if route == .safety {
      let r = await LiveSearchSafety(context: s.context).change(
        .filtering, enabled: false, owner: s.base.owner)
      sent = r.dispatched
      outcome = r.outcome
    } else {
      let r = await LiveListAppearance(context: s.context).changeMuting(
        true, listID: "SYNTHETIC-list", owner: s.base.owner)
      sent = r.dispatched
      outcome = r.outcome
    }
    if route != .safety && !afterDispatch {
      // List muting reads nothing before its write, so no session change precedes it.
      #expect(sent && outcome == .confirmed(.ack))
      return
    }
    #expect(sent == afterDispatch)
    if sent {
      #expect(outcome == .unknown)
    } else {
      guard case .notSent = outcome else {
        Issue.record("Stale lease sent")
        return
      }
    }
  }
  /// The list's menu offers muting only from a read that stated it; the write itself reads
  /// nothing first and is confirmed by X's `"Done"`.
  @Test func listMutingIsConfirmedByItsAcknowledgementWithoutAPreRead() async throws {
    let s = try await SearchListMutationSystem.make()
    defer { s.base.close() }
    await s.transport.missing(muting: true)
    let r = await LiveListAppearance(context: s.context).changeMuting(
      true, listID: "SYNTHETIC-list", owner: s.base.owner)
    #expect(r.dispatched && r.outcome == .confirmed(.ack))
    #expect(await s.transport.requests.map(\.httpMethod) == ["POST"])
  }
}

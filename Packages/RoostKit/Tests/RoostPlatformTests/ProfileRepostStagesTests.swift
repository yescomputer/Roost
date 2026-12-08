import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct ProfileRepostStagesTests {
  @Test(arguments: ProfileServiceFault.allCases, [false, true])
  func bothDirectionsClassifyOnlyThisWritesTransportStage(
    _ fault: ProfileServiceFault, _ desired: Bool
  ) async throws {
    let s = try await ProfileServiceTestSystem.make(fault)
    defer { s.base.close() }
    await s.transport.configure(fault: fault, retweets: !desired)
    let result = await s.source.changeReposts(desired, target: s.target, owner: s.owner)
    // Nothing is read before the write, so only preparation faults keep it local.
    let before = [
      ProfileServiceFault.materialOffline, .materialEnvelope, .headerOffline, .headerInvalid,
    ].contains(fault)
    #expect(result.dispatched == !before)
    #expect(await s.transport.writes == (before ? 0 : 1))
    if before {
      guard case .notSent = result.outcome else {
        Issue.record("A zero-dispatch failure became unknown/refused")
        return
      }
    } else if fault == .refused200 || fault == .refused4xx {
      #expect(result.outcome == .refused([186]))
    } else if [
      .none, .notFollowed, .unknownFollowing, .readFailure, .mismatch, .missingReadField,
      .wrongReadTarget,
    ].contains(fault) {
      // The friendship X returns confirms the preference; read faults never reach the write.
      #expect(result.outcome == .confirmed(.ack))
      #expect(result.value?.value.wantRetweets == desired)
      #expect(await s.transport.reads == 0)
    } else {
      #expect(result.outcome == .unknown && result.value == nil)
    }
  }
  @Test func selfAndEmptyTargetsFailBeforeAnyReadOrPOST() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    for target in [UserIdentity(userID: s.owner.id.userID), UserIdentity(userID: "")] {
      let result = await s.source.changeReposts(false, target: target, owner: s.owner)
      #expect(!result.dispatched)
      guard case .notSent = result.outcome else {
        Issue.record("Invalid input was sent")
        return
      }
    }
    #expect(await s.transport.requests.isEmpty)
  }
  @Test func exactOpaqueTargetAndFixedFormNeverCallFollowOrUnfollow() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let result = await s.source.changeReposts(false, target: s.target, owner: s.owner)
    #expect(result.outcome == .confirmed(.ack))
    let requests = await s.transport.requests
    let write = try #require(requests.first { $0.httpMethod == "POST" })
    #expect(write.url?.path == "/i/api/1.1/friendships/update.json")
    let form = String(data: write.httpBody ?? Data(), encoding: .utf8) ?? ""
    #expect(form.contains("id=SYNTHETIC-target") && form.contains("retweets=false"))
    #expect(!form.contains("user_id=") && !form.contains("device="))
    #expect(requests.filter { $0.httpMethod == "POST" }.count == 1)
    // The write reads nothing before or after it.
    #expect(requests.filter { $0.url?.path.hasSuffix("friendships/list.json") == true }.count == 0)
  }
  @Test func unknownCannotBeClickedAwayButFreshReadThenExplicitChangeCanProceed() async throws {
    let s = try await ProfileServiceTestSystem.make(.timeout)
    defer { s.base.close() }
    #expect(
      await s.source.changeReposts(false, target: s.target, owner: s.owner).outcome == .unknown)
    await s.transport.configure()
    #expect(
      await s.source.changeReposts(true, target: s.target, owner: s.owner).outcome == .unknown)
    #expect(await s.transport.writes == 1)
    let actual = try await s.source.relationship(s.target, owner: s.owner, fresh: true)
    #expect(actual.value.wantRetweets == false)
    #expect(
      await s.source.changeReposts(true, target: s.target, owner: s.owner).outcome
        == .confirmed(.ack))
    #expect(await s.transport.writes == 2)
  }
  @Test func refusedExplicitSecondAttemptHasANewIdentity() async throws {
    let s = try await ProfileServiceTestSystem.make(.refused200)
    defer { s.base.close() }
    let first = await s.source.changeReposts(false, target: s.target, owner: s.owner)
    await s.transport.configure()
    let second = await s.source.changeReposts(false, target: s.target, owner: s.owner)
    #expect(first.outcome == .refused([186]) && second.outcome == .confirmed(.ack))
    #expect(first.attempt != second.attempt && second.dispatched)
    #expect(await s.transport.writes == 2)
  }
  /// The write reads nothing first, so the only interruption left is one after its dispatch.
  @Test(arguments: [true])
  func currentTaskCancellationAndSessionReplacementKeepTheDispatchBit(_ afterDispatch: Bool)
    async throws
  {
    for replace in [false, true] {
      let s = try await ProfileServiceTestSystem.make()
      defer { s.base.close() }
      let entered = TestEvents<Void>()
      let release = TestSuspension()
      if afterDispatch {
        await s.transport.configureWrite {
          entered.send(())
          try await release.wait()
        }
      } else {
        await s.transport.configureRead { _ in
          entered.send(())
          try await release.wait()
        }
      }
      let task = Task { await s.source.changeReposts(false, target: s.target, owner: s.owner) }
      _ = try await entered.next()
      if replace { _ = try await s.base.loginAgain() } else { task.cancel() }
      release.release()
      let result = await task.value
      #expect(result.dispatched == afterDispatch)
      #expect(await s.transport.writes == (afterDispatch ? 1 : 0))
      if afterDispatch {
        #expect(result.outcome == .unknown)
      } else {
        guard case .notSent = result.outcome else {
          Issue.record("Unsent cancellation retained an unknown barrier")
          continue
        }
      }
    }
  }
}

extension ProfileRepostStagesTests {
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func cancelledWhileQueuedForLocalAdmissionBeforePOSTIsUnsent(_ desired: Bool)
    async throws
  {
    let scheduler = try RequestScheduler(maximumRequests: 1, window: .seconds(3600))
    let s = try await ProfileServiceTestSystem.make(scheduler: scheduler)
    defer { s.base.close() }
    await s.transport.configure(retweets: !desired)
    // An ordinary read takes the only admission, so the write waits in the local queue.
    _ = try await s.source.relationship(s.target, owner: s.owner, fresh: true)
    let change = Task { await s.source.changeReposts(desired, target: s.target, owner: s.owner) }
    while await scheduler.queuedCount < 1 { await Task.yield() }
    change.cancel()
    let result = await change.value
    #expect(!result.dispatched && result.value == nil)
    guard case .notSent = result.outcome else {
      Issue.record("No POST was dispatched while queued for local admission")
      return
    }
    #expect(await s.transport.reads == 1)
    #expect(await s.transport.writes == 0)
    #expect(await scheduler.activeCount == 0)
    #expect(await scheduler.queuedCount == 0)
  }
  @Test func aSecondIntentCannotTakeTheRunningTargetsClaimOrDispatchAnotherPOST() async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    let entered = TestEvents<Void>()
    let release = TestSuspension()
    await s.transport.configureWrite {
      entered.send(())
      try await release.wait()
    }
    let first = Task { await s.source.changeReposts(false, target: s.target, owner: s.owner) }
    _ = try await entered.next()
    let second = await s.source.changeReposts(true, target: s.target, owner: s.owner)
    #expect(!second.dispatched)
    #expect(await s.transport.writes == 1)
    release.release()
    #expect(await first.value.outcome == .confirmed(.ack))
    #expect(await s.transport.writes == 1)
  }
}

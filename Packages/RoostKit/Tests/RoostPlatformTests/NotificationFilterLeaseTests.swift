import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(3))) struct NotificationFilterLeaseTests {
  enum Read: Sendable, CaseIterable {
    case keywords, discouraged, quality, advanced, joined, community
  }
  @Test(arguments: Read.allCases, [200, 401])
  func eachReadRejectsAReplacedSessionBeforeInstallationAndOld401DoesNotSignOutTheNewSession(
    _ route: Read, _ status: Int
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    await s.transport.setJoined(true)
    await s.transport.setReadStatus(status)
    await s.transport.configure(
      .none, after: { write in if !write { _ = try await s.base.loginAgain() } })
    let source = LiveNotificationFilterReads(context: s.context)
    await #expect(throws: (any Error).self) {
      switch route {
      case .keywords: _ = try await source.keywords(owner: s.base.owner)
      case .discouraged: _ = try await source.discouraged(owner: s.base.owner)
      case .quality: _ = try await source.quality(owner: s.base.owner)
      case .advanced: _ = try await source.advanced(owner: s.base.owner)
      case .joined: _ = try await source.joined(owner: s.base.owner)
      case .community: _ = try await source.community("SYNTHETIC-community", owner: s.base.owner)
      }
    }
    #expect(await s.transport.writes == 0)
    let latest = try #require(s.base.accounts.current?.accounts.first)
    #expect(latest.reference != s.base.owner && latest.status == .ready)
  }
  @Test(arguments: ["create", "update", "destroy", "quality", "advanced"], [false, true])
  func everyWriteEntryCapturesAndRechecksItsSessionBeforeDispatchAndAfterResponse(
    _ route: String, _ afterDispatch: Bool
  ) async throws {
    let s = try await NotificationFilterTestSystem.make()
    defer { s.base.close() }
    var target: MutedKeyword?
    if route == "update" || route == "destroy" {
      let seed = await s.keywords.change(
        .create, intent: NotificationFilterTestSystem.intent(), target: nil, owner: s.base.owner)
      target = try #require(seed.value?.first)
    }
    let before = await s.transport.writes
    if afterDispatch {
      await s.transport.configure(
        .none, after: { write in if write { _ = try await s.base.loginAgain() } })
    } else {
      _ = try await s.base.loginAgain()
    }
    let outcome: PostActionOutcome
    let dispatched: Bool
    if let operation = MutedKeywordOperation(rawValue: route) {
      let result = await s.keywords.change(
        operation, intent: NotificationFilterTestSystem.intent(.day), target: target,
        owner: s.base.owner)
      outcome = result.outcome
      dispatched = result.dispatched
    } else if route == "quality" {
      let result = await s.settings.changeQuality(false, owner: s.base.owner)
      outcome = result.outcome
      dispatched = result.dispatched
    } else {
      let result = await s.settings.changeAdvanced(.newUsers, value: true, owner: s.base.owner)
      outcome = result.outcome
      dispatched = result.dispatched
    }
    #expect(dispatched == afterDispatch)
    #expect(await s.transport.writes == before + (afterDispatch ? 1 : 0))
    if afterDispatch {
      #expect(outcome == .unknown)
    } else {
      guard case .notSent = outcome else {
        Issue.record("Invalid old session was installed")
        return
      }
    }
  }
}

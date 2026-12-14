import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostProtocol
import RoostTestSupport
import RoostUI
import Testing

@MainActor @Suite(.serialized) struct ProfileContextSummaryTests {
  /// The real read reaches the summary: a total past the preview shows, and a zero total hides it.
  @Test(arguments: [JSONValue.integer(8), .integer(0)])
  func realContextReadDrivesNamesAndExplicitTotal(_ count: JSONValue) async throws {
    let s = try await ProfileServiceTestSystem.make()
    defer { s.base.close() }
    await s.transport.overrides(context: Self.context(count))
    let page = try await s.details.followingContext(s.target, owner: s.owner)
    let summary = FollowingContextSummary(page: page, owner: s.owner, target: s.target)
    #expect(summary.names == ["@synthetic_1", "@synthetic_2", "@synthetic_3"])
    #expect(summary.total == count.integerValue.flatMap(Int.init(exactly:)))
    #expect(summary.showsTotal == (count == .integer(8)))
    #expect(summary.visible == (count != .integer(0)))
    #expect(await s.transport.writes == 0)
  }
  @Test(arguments: [
    JSONValue.integer(0), .integer(1), .integer(3), .integer(8), .null, .string("SYNTHETIC-count"),
    .integer(-1),
  ])
  func summaryShowsNamesAndOnlyAnExplicitTotalWithoutInventingCounts(_ count: JSONValue) throws {
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let target = UserIdentity(userID: "SYNTHETIC-target")
    let page = try FollowingContextPage.decode(Self.context(count), owner: owner, target: target)
    let summary = FollowingContextSummary(page: page, owner: owner, target: target)
    #expect(summary.names == ["@synthetic_1", "@synthetic_2", "@synthetic_3"])
    #expect(
      summary.total == count.integerValue.flatMap(Int.init(exactly:)).flatMap { $0 >= 0 ? $0 : nil }
    )
    #expect(summary.showsTotal == (count == .integer(8)))
    #expect(summary.visible == (count != .integer(0)))
    #expect(
      !FollowingContextSummary(
        page: page, owner: owner, target: UserIdentity(userID: owner.id.userID)
      ).visible)
  }
  private static func context(_ count: JSONValue) -> JSONValue {
    let people = (1...3).map {
      JSONValue.object([
        "id_str": .string("SYNTHETIC-person-\($0)"), "screen_name": .string("synthetic_\($0)"),
        "name": .string("SYNTHETIC person"),
      ])
    }
    return .object(["users": .array(people), "total_count": count, "next_cursor_str": .string("0")])
  }
  /// A header rebuilt by section switches, lazy rows or the first page load reuses the shared
  /// page; only a failure is read again, and another account session starts empty.
  @Test func followedByIsReadOncePerAccountSessionAndTarget() async throws {
    let source = CountingFollowingContext()
    let owner = AccountRef(id: AccountID(userID: "SYNTHETIC-owner"), sessionGeneration: 1)
    let contexts = ProfileFollowingContexts(source: source, owner: owner)
    let target = FollowTarget(owner: owner, user: UserIdentity(userID: "SYNTHETIC-target"))
    contexts.loadIfNeeded(target)
    contexts.loadIfNeeded(target)
    try await waitForObservation({ contexts.pages[target] != nil }, timeout: .seconds(5))
    contexts.loadIfNeeded(target)
    #expect(await source.calls == 1)

    let failing = FollowTarget(owner: owner, user: UserIdentity(userID: "SYNTHETIC-failing"))
    await source.fail(failing.user)
    contexts.loadIfNeeded(failing)
    try await waitForObservation({ contexts.failed.contains(failing) }, timeout: .seconds(5))
    #expect(contexts.pages[failing] == nil)
    await source.succeed(failing.user)
    contexts.loadIfNeeded(failing)
    try await waitForObservation({ contexts.pages[failing] != nil }, timeout: .seconds(5))
    #expect(!contexts.failed.contains(failing))
    #expect(await source.calls == 3)

    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    contexts.invalidate()
    let nextContexts = ProfileFollowingContexts(source: source, owner: next)
    #expect(nextContexts.pages.isEmpty)
    nextContexts.loadIfNeeded(target)
    #expect(await source.calls == 3)
    let renewed = FollowTarget(owner: next, user: target.user)
    nextContexts.loadIfNeeded(renewed)
    try await waitForObservation({ nextContexts.pages[renewed] != nil }, timeout: .seconds(5))
    #expect(await source.calls == 4)
  }
}

private actor CountingFollowingContext: ProfileDetailsReading {
  private(set) var calls = 0
  private var failing: Set<UserIdentity> = []
  func fail(_ user: UserIdentity) { failing.insert(user) }
  func succeed(_ user: UserIdentity) { failing.remove(user) }
  func about(_ target: UserIdentity, username: String, owner: AccountRef) async throws
    -> AccountAbout
  { throw CancellationError() }
  func followingContext(_ target: UserIdentity, cursor: String?, owner: AccountRef) async throws
    -> FollowingContextPage
  {
    calls += 1
    if failing.contains(target) { throw URLError(.notConnectedToInternet) }
    return try FollowingContextPage.decode(
      JSONValue.object([
        "users": .array([
          .object([
            "id_str": .string("SYNTHETIC-person"), "screen_name": .string("synthetic"),
            "name": .string("SYNTHETIC person"),
          ])
        ]), "total_count": .integer(1), "next_cursor_str": .string("0"),
      ]), owner: owner, target: target)
  }
}

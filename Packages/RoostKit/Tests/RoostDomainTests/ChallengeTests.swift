import Foundation
import RoostIdentity
import Testing

@testable import RoostDomain

/// Lets a test decide exactly when the verification budget elapses.
private actor ManualBudget {
  private var sleepers: [CheckedContinuation<Void, any Error>] = []
  private var requested: [Duration] = []
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func sleep(_ duration: Duration) async throws {
    requested.append(duration)
    for arrival in arrivals { arrival.resume() }
    arrivals.removeAll()
    try await withCheckedThrowingContinuation { sleepers.append($0) }
  }
  func waitForSleeper() async {
    if !requested.isEmpty { return }
    await withCheckedContinuation { arrivals.append($0) }
  }
  func durations() -> [Duration] { requested }
  func elapse() {
    for sleeper in sleepers { sleeper.resume() }
    sleepers.removeAll()
  }
}

/// Records every published page list so tests can wait for a specific state without polling.
private actor PresentationLog {
  private var latest: [ChallengePresentation]?
  private typealias Waiter = (
    predicate: @Sendable ([ChallengePresentation]) -> Bool,
    continuation: CheckedContinuation<[ChallengePresentation], Never>
  )
  private var waiters: [Waiter] = []
  private var consumer: Task<Void, Never>?

  func follow(_ coordinator: ChallengeCoordinator) async {
    let stream = await coordinator.presentations()
    consumer = Task { [weak self] in
      for await value in stream { await self?.record(value) }
    }
  }
  private func record(_ value: [ChallengePresentation]) {
    latest = value
    var remaining: [Waiter] = []
    for (predicate, continuation) in waiters {
      if predicate(value) {
        continuation.resume(returning: value)
      } else {
        remaining.append((predicate, continuation))
      }
    }
    waiters = remaining
  }
  func wait(until predicate: @escaping @Sendable ([ChallengePresentation]) -> Bool) async
    -> [ChallengePresentation]
  {
    if let latest, predicate(latest) { return latest }
    return await withCheckedContinuation { waiters.append((predicate, $0)) }
  }
  func stop() { consumer?.cancel() }
}

struct ChallengeTests {
  private let page = URL(string: "https://x.com/i/api/graphql/fixture/Probe?variables=%7B%7D")!
  private func owner(_ generation: UInt64) -> AccountRef {
    AccountRef(id: AccountID(userID: "100001"), sessionGeneration: generation)
  }

  @Test func accountCheckpointKeepsOnlyItsCanonicalRoute() throws {
    #expect(
      try ChallengeCoordinator.page(
        for: #require(URL(string: "https://x.com/account/access?private=SYNTHETIC#secret")))
        == URL(string: "https://x.com/account/access"))
    for url in [
      "https://other.invalid/account/access?private=SYNTHETIC",
      "https://x.com:8443/account/access", "https://x.com/account/access/",
      "https://x.com/account/%61ccess", "https://x.com/i/api/graphql/fixture/Probe",
    ] {
      #expect(try ChallengeCoordinator.page(for: #require(URL(string: url))).path == "/")
    }
    #expect(throws: ChallengeError.invalidTarget) {
      try ChallengeCoordinator.page(for: #require(URL(string: "https://user@x.com/account/access")))
    }
    #expect(
      try ChallengeCoordinator.page(
        for: #require(URL(string: "https://api.x.com/1.1/statuses/update.json")))
        == URL(string: "https://x.com/"))
    #expect(
      try ChallengeCoordinator.page(
        for: #require(URL(string: "https://upload.x.com/i/media/upload.json")))
        == URL(string: "https://x.com/"))
  }

  @Test func distinctChallengePagesForSameAccountQueueInsteadOfCoalescing() async throws {
    let budget = ManualBudget()
    let coordinator = ChallengeCoordinator(sleep: { try await budget.sleep($0) })
    let updates = PresentationLog()
    await updates.follow(coordinator)
    defer { Task { await updates.stop() } }

    let browserURL = URL(string: "https://x.com/i/api/graphql/fixture/Probe")!
    let checkpointURL = URL(string: "https://x.com/account/access")!
    let first = Task { try await coordinator.resolve(account: owner(1), challenged: browserURL) }
    let firstShown = await updates.wait { $0.first?.page == URL(string: "https://x.com/") }
    let second = Task {
      try await coordinator.resolve(account: owner(1), challenged: checkpointURL)
    }
    while await coordinator.waiterCount(for: owner(1).id) < 2 { await Task.yield() }

    await coordinator.complete(try #require(firstShown.first).id)
    #expect(try await first.value == .completed)

    let secondShown = await updates.wait {
      $0.first?.page == URL(string: "https://x.com/account/access")
    }
    #expect(secondShown.count == 1)
    await coordinator.complete(try #require(secondShown.first).id)
    #expect(try await second.value == .completed)
    #expect(await updates.wait { $0.isEmpty }.isEmpty)
  }

  @Test func test_NET_18_closingEndsEveryWaiterImmediately() async throws {
    let budget = ManualBudget()
    let coordinator = ChallengeCoordinator(sleep: { try await budget.sleep($0) })
    let updates = PresentationLog()
    await updates.follow(coordinator)
    defer { Task { await updates.stop() } }
    let first = Task { try await coordinator.resolve(account: owner(1), challenged: page) }
    let second = Task { try await coordinator.resolve(account: owner(1), challenged: page) }
    let shown = await updates.wait { !$0.isEmpty }
    #expect(shown.count == 1)
    #expect(shown.first?.page == URL(string: "https://x.com/"))
    await budget.waitForSleeper()
    #expect(await budget.durations() == [.seconds(300)])
    // Both waiters must share the page before the person closes it.
    while await coordinator.waiterCount(for: owner(1).id) < 2 { await Task.yield() }
    await coordinator.cancel(try #require(shown.first).id)
    #expect(try await first.value == .cancelled)
    #expect(try await second.value == .cancelled)
    #expect(await updates.wait { $0.isEmpty }.isEmpty)
  }

  @Test func test_NET_18_budgetProducesAnExplicitTimeout() async throws {
    let budget = ManualBudget()
    let coordinator = ChallengeCoordinator(
      policy: try ChallengePolicy(budget: .seconds(300)), sleep: { try await budget.sleep($0) })
    let waiter = Task { try await coordinator.resolve(account: owner(1), challenged: page) }
    await budget.waitForSleeper()
    await budget.elapse()
    #expect(try await waiter.value == .timedOut)
    #expect(throws: ChallengeError.self) { try ChallengePolicy(budget: .zero) }
  }

  @Test func completionResumesWaitersAndOlderSessionsCannotReplaceTheCurrentPage() async throws {
    let budget = ManualBudget()
    let coordinator = ChallengeCoordinator(sleep: { try await budget.sleep($0) })
    let updates = PresentationLog()
    await updates.follow(coordinator)
    defer { Task { await updates.stop() } }
    let current = Task { try await coordinator.resolve(account: owner(2), challenged: page) }
    let shown = await updates.wait { !$0.isEmpty }
    let stale = try await coordinator.resolve(account: owner(1), challenged: page)
    #expect(stale == .cancelled)
    await coordinator.complete(try #require(shown.first).id)
    #expect(try await current.value == .completed)
    // A late close for a finished page has no effect on a new one.
    let next = Task { try await coordinator.resolve(account: owner(2), challenged: page) }
    let old = try #require(shown.first).id
    let replaced = await updates.wait { $0.first.map { $0.id != old } ?? false }
    await coordinator.cancel(try #require(shown.first).id)
    await coordinator.complete(try #require(replaced.first).id)
    #expect(try await next.value == .completed)
  }

  @Test func cancellingTheLastWaiterClosesThePageWithoutAnOutcome() async throws {
    let budget = ManualBudget()
    let coordinator = ChallengeCoordinator(sleep: { try await budget.sleep($0) })
    let updates = PresentationLog()
    await updates.follow(coordinator)
    defer { Task { await updates.stop() } }
    let waiter = Task { try await coordinator.resolve(account: owner(1), challenged: page) }
    _ = await updates.wait { !$0.isEmpty }
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.value }
    #expect(await updates.wait { $0.isEmpty }.isEmpty)
    await #expect(throws: ChallengeError.self) {
      try await coordinator.resolve(
        account: owner(1), challenged: #require(URL(string: "http://x.com/")))
    }
  }
}

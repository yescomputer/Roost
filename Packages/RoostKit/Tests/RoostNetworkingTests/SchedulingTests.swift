import Foundation
import RoostIdentity
import Testing

@testable import RoostNetworking

private actor ManualClock: RequestClock {
  private struct Sleeper {
    let until: Duration
    let continuation: CheckedContinuation<Void, any Error>
  }
  private var instant: Duration = .zero
  private var sleepers: [UUID: Sleeper] = [:]
  private let events = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
  func now() -> Duration { instant }
  func changes() -> AsyncStream<Int> { events.stream }
  func sleep(for duration: Duration) async throws {
    try Task.checkCancellation()
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        sleepers[id] = Sleeper(until: instant + duration, continuation: continuation)
        events.continuation.yield(sleepers.count)
      }
    } onCancel: {
      Task { await self.cancel(id) }
    }
  }
  private func cancel(_ id: UUID) {
    sleepers.removeValue(forKey: id)?.continuation.resume(throwing: CancellationError())
    events.continuation.yield(sleepers.count)
  }
  func advance(by duration: Duration) {
    instant += duration
    for (id, waiter) in sleepers where waiter.until <= instant {
      sleepers.removeValue(forKey: id)
      waiter.continuation.resume()
    }
    events.continuation.yield(sleepers.count)
  }
}

private actor Order {
  var values: [String] = []
  func append(_ value: String) { values.append(value) }
}

private actor Calls {
  var count = 0
  func increment() { count += 1 }
}

private actor HeldResponse {
  private var continuation: CheckedContinuation<NetworkResponse, Never>?
  private let entered = AsyncStream<Void>.makeStream()
  func wait() async -> NetworkResponse {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      entered.continuation.yield(())
    }
  }
  func waitForEntry() async {
    var iterator = entered.stream.makeAsyncIterator()
    _ = await iterator.next()
  }
  func finish(_ response: NetworkResponse) {
    continuation?.resume(returning: response)
    continuation = nil
  }
}

struct SchedulingTests {
  @Test(.timeLimit(.minutes(1)))
  func serverBackoffSharesAnOriginWithoutHoldingCapacityAndOnlyExtends() async throws {
    let clock = ManualClock()
    let scheduler = try RequestScheduler(clock: clock)
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/first")))
    let same = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/second")))
    let other = try NetworkOrigin(#require(URL(string: "https://other.fixture.invalid/first")))
    await scheduler.deferReads(origin: origin, for: .seconds(5))
    var events = await clock.changes().makeAsyncIterator()
    let waiting = Task {
      try await scheduler.acquire(
        origin: same, serverWaitBudget: { .seconds(20) - (await clock.now()) })
    }
    #expect(await events.next() == 1)
    #expect(await scheduler.activeCount == 0)
    let independent = try await scheduler.acquire(
      origin: other, serverWaitBudget: { .seconds(20) })
    await scheduler.release(independent)
    await scheduler.deferReads(origin: origin, for: .seconds(2))
    await scheduler.deferReads(origin: origin, for: .seconds(8))
    await clock.advance(by: .seconds(5))
    while await events.next() != 1 {}
    #expect(await scheduler.activeCount == 0)
    await clock.advance(by: .seconds(3))
    let permit = try await waiting.value
    await scheduler.release(permit)
    #expect(await scheduler.activeCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func serverWaitPreservesItsBudgetCancellationAndWriteAdmission() async throws {
    let clock = ManualClock()
    let scheduler = try RequestScheduler(clock: clock)
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid")))
    await scheduler.deferReads(origin: origin, for: .seconds(5))
    for budget: Duration? in [nil, .seconds(5), .seconds(2)] {
      await #expect(throws: SchedulingError.serverBackoff(retryAfter: .seconds(5))) {
        try await scheduler.acquire(
          origin: origin, serverWaitBudget: { budget })
      }
    }
    let write = try await scheduler.acquire(origin: origin)
    await scheduler.release(write)
    var events = await clock.changes().makeAsyncIterator()
    let task = Task {
      try await scheduler.acquire(
        origin: origin, serverWaitBudget: { .seconds(20) })
    }
    #expect(await events.next() == 1)
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await scheduler.activeCount == 0)
    #expect(
      RequestFailure.localRetryAfter(for: SchedulingError.serverBackoff(retryAfter: .seconds(5)))
        == nil)
    #expect(
      RequestFailure.category(for: SchedulingError.serverBackoff(retryAfter: .seconds(5)))
        == .serviceRejection)
  }

  @Test(.timeLimit(.minutes(1)))
  func ownershipIsRevalidatedAfterServerWaitingBeforeAdmission() async throws {
    let clock = ManualClock()
    let changed = Calls()
    let scheduler = try RequestScheduler(clock: clock)
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid")))
    await scheduler.deferReads(origin: origin, for: .seconds(5))
    var events = await clock.changes().makeAsyncIterator()
    let waiting = Task {
      try await scheduler.acquire(
        origin: origin,
        serverWaitBudget: {
          guard await changed.count == 0 else { throw RequestFailure.superseded }
          return .seconds(20)
        })
    }
    #expect(await events.next() == 1)
    await changed.increment()
    await clock.advance(by: .seconds(5))
    await #expect(throws: RequestFailure.self) { try await waiting.value }
    #expect(await scheduler.activeCount == 0)
  }

  @Test func retryAfterAcceptsSecondsAndHTTPDatesWithoutOverflowOrNegativeWaits() {
    let received = Date(timeIntervalSince1970: 784_111_767)
    #expect(ServerBackoff.delay(" 12 ", receivedAt: received) == .seconds(12))
    #expect(
      ServerBackoff.delay("999999999999999999999999", receivedAt: received) == .seconds(Int64.max))
    for date in [
      "Sun, 06 Nov 1994 08:49:30 GMT", "Sunday, 06-Nov-94 08:49:30 GMT", "Sun Nov 6 08:49:30 1994",
    ] {
      #expect(ServerBackoff.delay(date, receivedAt: received) == .seconds(3))
    }
    #expect(ServerBackoff.delay("Sun, 06 Nov 1994 08:49:20 GMT", receivedAt: received) == .zero)
    for invalid in [nil, "", "-1", "+3", "1.5", "tomorrow"] {
      #expect(ServerBackoff.delay(invalid, receivedAt: received) == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func fullLocalWindowQueuesInArrivalOrderAndCancelledWaitersLeaveImmediately() async throws {
    let clock = ManualClock()
    let scheduler = try RequestScheduler(maximumRequests: 1, window: .seconds(5), clock: clock)
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/")))
    let first = try await scheduler.acquire(origin: origin)
    await scheduler.release(first)
    var events = await clock.changes().makeAsyncIterator()
    let order = Order()
    let early = Task {
      let permit = try await scheduler.acquire(origin: origin)
      await order.append("early")
      return permit
    }
    #expect(await events.next() == 1)
    let cancelled = Task { try await scheduler.acquire(origin: origin) }
    while await scheduler.queuedCount < 2 { await Task.yield() }
    let late = Task {
      let permit = try await scheduler.acquire(origin: origin)
      await order.append("late")
      return permit
    }
    while await scheduler.queuedCount < 3 { await Task.yield() }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(await scheduler.queuedCount == 2)
    #expect(await scheduler.activeCount == 0)
    await clock.advance(by: .seconds(5))
    let admitted = try await early.value
    #expect(await order.values == ["early"])
    await scheduler.release(admitted)
    while await events.next() != 1 {}
    await clock.advance(by: .seconds(5))
    await scheduler.release(try await late.value)
    #expect(await order.values == ["early", "late"])
    let abandoned = Task { try await scheduler.acquire(origin: origin) }
    while await events.next() != 1 {}
    abandoned.cancel()
    await #expect(throws: CancellationError.self) { try await abandoned.value }
    while await events.next() != 0 {}
    #expect(await scheduler.queuedCount == 0)
    #expect(await scheduler.activeCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func busyOriginQueuesUntilReleaseWithoutHoldingBackOtherOrigins() async throws {
    let scheduler = try RequestScheduler(
      maximumRequests: 100, window: .seconds(5), maximumPerOrigin: 2, clock: ManualClock())
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/")))
    let other = try NetworkOrigin(#require(URL(string: "https://other.fixture.invalid/")))
    let held = [
      try await scheduler.acquire(origin: origin), try await scheduler.acquire(origin: origin),
    ]
    let queued = Task { try await scheduler.acquire(origin: origin) }
    while await scheduler.queuedCount < 1 { await Task.yield() }
    let independent = try await scheduler.acquire(origin: other)
    #expect(await scheduler.activeCount == 3)
    #expect(await scheduler.queuedCount == 1)
    await scheduler.release(held[0])
    let admitted = try await queued.value
    #expect(admitted.origin == origin)
    #expect(await scheduler.queuedCount == 0)
    for permit in [held[1], independent, admitted] { await scheduler.release(permit) }
    #expect(await scheduler.activeCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func productionDefaultsAdmitABurstOfOrdinaryReadsWithoutQueueing() async throws {
    let scheduler = try RequestScheduler(clock: ManualClock())
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/")))
    var permits: [SchedulerPermit] = []
    for _ in 0..<8 { permits.append(try await scheduler.acquire(origin: origin)) }
    #expect(await scheduler.activeCount == 8)
    #expect(await scheduler.queuedCount == 0)
    for permit in permits { await scheduler.release(permit) }
  }

  @Test(.timeLimit(.minutes(1)))
  func test_NET_16_localWindowHasExactBoundaryAndAtomicAdmission() async throws {
    let clock = ManualClock()
    let scheduler = try RequestScheduler(
      maximumRequests: 10, window: .seconds(5), maximumPerOrigin: 20, clock: clock)
    let origin = try NetworkOrigin(#require(URL(string: "https://fixture.invalid/")))
    var events = await clock.changes().makeAsyncIterator()
    let tasks = (0..<11).map { _ in Task { try await scheduler.acquire(origin: origin) } }
    while await events.next() != 1 {}
    while await scheduler.activeCount + scheduler.queuedCount < 11 { await Task.yield() }
    #expect(await scheduler.activeCount == 10)
    #expect(await scheduler.queuedCount == 1)
    await clock.advance(by: .milliseconds(4999))
    #expect(await scheduler.queuedCount == 1)
    await clock.advance(by: .milliseconds(1))
    for task in tasks { await scheduler.release(try await task.value) }
    #expect(await scheduler.activeCount == 0)
    #expect(await scheduler.queuedCount == 0)
  }

  @Test(.timeLimit(.minutes(1))) func test_NET_10_probeDeadlineDoesNotBecomeGlobalRequestTimeout()
    async throws
  {
    let clock = ManualClock()
    var events = await clock.changes().makeAsyncIterator()
    let probe = try TimeoutProfile(name: "probe", idleSeconds: 5, overall: .seconds(5))
    let task = Task {
      try await Deadline.run(budget: probe.overall, clock: clock) {
        try await clock.sleep(for: .seconds(20))
        return 1
      }
    }
    while let count = await events.next() { if count == 2 { break } }
    await clock.advance(by: .seconds(5))
    await #expect(throws: DeadlineError.self) { try await task.value }
    let normal = try TimeoutProfile(name: "interactive", idleSeconds: 20, overall: .seconds(45))
    let normalTask = Task {
      try await Deadline.run(budget: normal.overall, clock: clock) {
        try await clock.sleep(for: .seconds(20))
        return 2
      }
    }
    while let count = await events.next() { if count == 2 { break } }
    await clock.advance(by: .seconds(20))
    #expect(try await normalTask.value == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func identicalReadsCoalesceWhileOneCancelledWaiterLeavesImmediately() async throws {
    let coalescer = ReadCoalescer<String>()
    let calls = Calls()
    let gate = AsyncStream<Void>.makeStream()
    let response = NetworkResponse(
      url: try #require(URL(string: "https://fixture.invalid/")), status: 200)
    var events = await coalescer.observations().makeAsyncIterator()
    let tasks = (0..<20).map { _ in
      Task {
        try await coalescer.perform(key: "same-read") {
          await calls.increment()
          var iterator = gate.stream.makeAsyncIterator()
          _ = await iterator.next()
          try Task.checkCancellation()
          return response
        }
      }
    }
    while let stats = await events.next() { if stats.waiters == 20 { break } }
    tasks[0].cancel()
    await #expect(throws: CancellationError.self) { try await tasks[0].value }
    gate.continuation.yield(())
    for task in tasks.dropFirst() { #expect(try await task.value.status == 200) }
    #expect(await calls.count == 1)
    #expect(await coalescer.statistics.flights == 0)
  }

  @Test(.timeLimit(.minutes(1))) func anOldFlightCannotCompleteItsReplacement() async throws {
    let coalescer = ReadCoalescer<String>()
    let old = HeldResponse()
    let new = HeldResponse()
    let url = try #require(URL(string: "https://fixture.invalid/"))
    let first = Task { try await coalescer.perform(key: "same") { await old.wait() } }
    await old.waitForEntry()
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    let second = Task { try await coalescer.perform(key: "same") { await new.wait() } }
    await new.waitForEntry()
    await old.finish(NetworkResponse(url: url, status: 200, body: Data("old".utf8)))
    await new.finish(NetworkResponse(url: url, status: 200, body: Data("new".utf8)))
    #expect(try await second.value.body == Data("new".utf8))
  }

  @Test(.timeLimit(.minutes(1)))
  func genericCoalescerSharesOneCompletionReferenceAcrossWaiters() async throws {
    final class CompletionToken: Sendable {}
    let coalescer = ReadFlightCoalescer<String, CompletionToken>()
    let calls = Calls()
    let gate = AsyncStream<Void>.makeStream()
    var events = await coalescer.observations().makeAsyncIterator()
    let tasks = (0..<4).map { _ in
      Task {
        try await coalescer.perform(key: "shared") {
          await calls.increment()
          var iterator = gate.stream.makeAsyncIterator()
          _ = await iterator.next()
          return CompletionToken()
        }
      }
    }
    while let stats = await events.next() { if stats.waiters == 4 { break } }
    gate.continuation.yield(())
    var tokens: [CompletionToken] = []
    for task in tasks { tokens.append(try await task.value) }
    let first = try #require(tokens.first)
    #expect(tokens.allSatisfy { $0 === first })
    #expect(await calls.count == 1)
    let next = try await coalescer.perform(key: "shared") {
      await calls.increment()
      return CompletionToken()
    }
    #expect(next !== first)
    #expect(await calls.count == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func bulkWaiterCancellationPreservesSurvivingWaiterAndIndependentFlight() async throws {
    let coalescer = ReadCoalescer<String>()
    let sharedCalls = Calls()
    let otherCalls = Calls()
    let shared = HeldResponse()
    let other = HeldResponse()
    let url = try #require(URL(string: "https://fixture.invalid/"))
    var events = await coalescer.observations().makeAsyncIterator()
    let count = 25
    let survivor = count / 2
    let sharedTasks = (0..<count).map { _ in
      Task {
        try await coalescer.perform(key: "shared") {
          await sharedCalls.increment()
          let response = await shared.wait()
          try Task.checkCancellation()
          return response
        }
      }
    }
    let otherTask = Task {
      try await coalescer.perform(key: "other") {
        await otherCalls.increment()
        let response = await other.wait()
        try Task.checkCancellation()
        return response
      }
    }
    while let stats = await events.next() {
      if stats == CoalescerStatistics(flights: 2, waiters: count + 1) { break }
    }
    await shared.waitForEntry()
    await other.waitForEntry()
    for index in sharedTasks.indices where index != survivor { sharedTasks[index].cancel() }
    for index in sharedTasks.indices where index != survivor {
      await #expect(throws: CancellationError.self) { try await sharedTasks[index].value }
    }
    #expect(await coalescer.statistics == CoalescerStatistics(flights: 2, waiters: 2))
    #expect(await events.next() == CoalescerStatistics(flights: 2, waiters: 2))
    await other.finish(NetworkResponse(url: url, status: 200, body: Data("other".utf8)))
    #expect(try await otherTask.value.body == Data("other".utf8))
    #expect(await coalescer.statistics == CoalescerStatistics(flights: 1, waiters: 1))
    #expect(await events.next() == CoalescerStatistics(flights: 1, waiters: 1))
    await shared.finish(NetworkResponse(url: url, status: 200, body: Data("shared".utf8)))
    #expect(try await sharedTasks[survivor].value.body == Data("shared".utf8))
    #expect(await sharedCalls.count == 1)
    #expect(await otherCalls.count == 1)
    #expect(await coalescer.statistics == CoalescerStatistics(flights: 0, waiters: 0))
    #expect(await events.next() == CoalescerStatistics(flights: 0, waiters: 0))
  }
}

import Observation
import RoostTestSupport
import Testing

@MainActor @Observable private final class ObservedCounter {
  var value = 0
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct TestSynchronizationTests {
  @Test func aSatisfiedObservationReturnsWithoutAnEvent() async throws {
    let counter = ObservedCounter()
    try await waitForObservation { counter.value == 0 }
  }

  @Test func bufferedChangesAndIntermediateValuesDoNotLoseTheFinalMutation() async throws {
    let counter = ObservedCounter()
    let evaluated = TestEvents<Void>()
    let waiter = Task {
      try await waitForObservation {
        evaluated.send(())
        return counter.value == 2
      }
    }
    _ = try await evaluated.next()
    counter.value = 1
    counter.value = 2
    try await waiter.value
    #expect(counter.value == 2)
  }

  @Test func cancellationEndsAnObservationInsteadOfClaimingTheConditionIsTrue() async throws {
    let counter = ObservedCounter()
    let evaluated = TestEvents<Void>()
    let waiter = Task {
      try await waitForObservation {
        evaluated.send(())
        return counter.value == 1
      }
    }
    _ = try await evaluated.next()
    waiter.cancel()
    await #expect(throws: CancellationError.self) { try await waiter.value }
    #expect(counter.value == 0)
    counter.value = 1
  }

  @Test func fixtureEventsBeforeAndDuringWaitingKeepTheirOrder() async throws {
    let events = TestEvents<Int>()
    events.send(1)
    events.send(2)
    #expect(try await events.next() == 1)
    #expect(try await events.next() == 2)
    events.finish()
    await #expect(throws: CancellationError.self) { try await events.next() }
  }

  @Test func aMissingCallbackTimesOutAndDrainsItsCancelledWaiter() async throws {
    let missing = TestSuspension()
    await #expect(throws: TestWaitFailure.self) {
      try await withTestDeadline(.milliseconds(20)) { try await missing.wait() }
    }
    await #expect(throws: CancellationError.self) { try await missing.wait() }
    let latest = TestEvents<Int>(bufferingPolicy: .bufferingNewest(1))
    latest.send(1)
    latest.send(2)
    #expect(try await latest.next() == 2)
  }

  @Test func releasingOrCancellingHeldWorkBeforeItRegistersCannotHangOrResumeTwice() async throws {
    let released = TestSuspension()
    released.release()
    released.release()
    try await released.wait()
    let cancelled = TestSuspension()
    let entered = TestEvents<Void>()
    let work = Task {
      entered.send(())
      try await cancelled.wait()
    }
    _ = try await entered.next()
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    cancelled.release()
    await #expect(throws: CancellationError.self) { try await cancelled.wait() }
  }
}

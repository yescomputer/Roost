import Foundation
import RoostTestSupport
import Testing

@testable import RoostComposition
@testable import RoostUI

private enum StartupFailure: Error { case expected }

/// Models a store API that does not respond to cancellation until it has returned.
private actor StartupGate {
  nonisolated let entered: AsyncStream<Void>
  private let entrance: AsyncStream<Void>.Continuation
  private var pending: CheckedContinuation<Void, any Error>?
  init() {
    let pair = AsyncStream<Void>.makeStream()
    entered = pair.stream
    entrance = pair.continuation
  }
  func wait() async throws {
    try await withCheckedThrowingContinuation {
      pending = $0
      entrance.yield(())
    }
  }
  func finish(failing: Bool = false) {
    if failing { pending?.resume(throwing: StartupFailure.expected) } else { pending?.resume() }
    pending = nil
  }
}

@MainActor struct ApplicationStartupTests {
  @Test(.timeLimit(.minutes(1)))
  func cancellationWaitsForTheStoreBeforeAllowingAnExplicitRetry() async throws {
    let startup = ApplicationStartup()
    let gate = StartupGate()
    var starts = 0
    let first = Task {
      await startup.run {
        starts += 1
        startup.advance(to: .accounts)
        try await gate.wait()
      }
    }
    for await _ in gate.entered { break }
    startup.cancel()
    #expect(startup.state == .cancelling)
    startup.advance(to: .preferences)
    #expect(startup.stage == .accounts)
    let joined = TestEvents<Void>()
    let second = Task {
      joined.send(())
      await startup.run(retry: true) { starts += 1 }
    }
    _ = try await joined.next()
    #expect(starts == 1)
    #expect(startup.state == .cancelling)
    await gate.finish()
    await first.value
    await second.value
    #expect(starts == 1)
    #expect(startup.state == .cancelled)
    // Another window appearing or a background task cannot silently undo the user's stop.
    await startup.run { starts += 1 }
    #expect(starts == 1)
    #expect(startup.state == .cancelled)
    await startup.run(retry: true) {
      #expect(startup.stage == .database)
      starts += 1
    }
    #expect(startup.state == .ready)
    #expect(starts == 2)
  }

  @Test(.timeLimit(.minutes(1)))
  func aCancelledWindowWaiterDoesNotCancelTheSharedStartup() async throws {
    let startup = ApplicationStartup()
    let gate = StartupGate()
    var starts = 0
    let first = Task {
      await startup.run {
        starts += 1
        try await gate.wait()
      }
    }
    for await _ in gate.entered { break }
    first.cancel()
    let joined = TestEvents<Void>()
    let second = Task {
      joined.send(())
      await startup.run { starts += 1 }
    }
    _ = try await joined.next()
    #expect(startup.state == .loading)
    await gate.finish()
    await first.value
    await second.value
    #expect(startup.state == .ready)
    #expect(starts == 1)
    startup.cancel()
    await startup.run(retry: true) { starts += 1 }
    #expect(startup.state == .ready)
    #expect(starts == 1)
  }

  @Test(.timeLimit(.minutes(1)))
  func aLateStoreErrorAfterCancellationKeepsTheCancelledOutcome() async {
    let startup = ApplicationStartup()
    let gate = StartupGate()
    let task = Task { await startup.run { try await gate.wait() } }
    for await _ in gate.entered { break }
    startup.cancel()
    await gate.finish(failing: true)
    await task.value
    #expect(startup.state == .cancelled)
  }

  @Test func aFailureRequiresExplicitRetryAndCanBecomeReady() async {
    let startup = ApplicationStartup()
    var starts = 0
    await startup.run {
      starts += 1
      startup.advance(to: .preferences)
      throw StartupFailure.expected
    }
    #expect(startup.state == .failed)
    await startup.run { starts += 1 }
    #expect(starts == 1)
    await startup.run(retry: true) {
      #expect(startup.stage == .database)
      starts += 1
    }
    #expect(startup.state == .ready)
    #expect(starts == 2)
  }
}

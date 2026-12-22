import Synchronization
import Testing

@testable import RoostMedia

struct ImagePrefetchGateTests {
  private func waits(_ gate: ImagePrefetchGate, for count: Int) async {
    while gate.waitingCount != count { await Task.yield() }
  }

  @Test(.timeLimit(.minutes(1)))
  func readsAheadOnlyAFewPicturesAtOnce() async throws {
    let gate = ImagePrefetchGate(limits: .init(prefetches: 2, onScreen: 4))
    try await gate.enterPrefetch()
    try await gate.enterPrefetch()
    let third = Task { try await gate.enterPrefetch() }
    await waits(gate, for: 1)
    gate.leavePrefetch()
    try await third.value
    #expect(gate.waitingCount == 0)
  }

  @Test(.timeLimit(.minutes(1)))
  func picturesOnScreenNeverWaitAndHoldBackThoseReadAhead() async throws {
    let gate = ImagePrefetchGate(limits: .init(prefetches: 3, onScreen: 2))
    gate.enterOnScreen()
    gate.enterOnScreen()
    gate.enterOnScreen()
    let ahead = Task { try await gate.enterPrefetch() }
    await waits(gate, for: 1)
    // Still two on screen: nothing is read ahead yet.
    gate.leaveOnScreen()
    #expect(gate.waitingCount == 1)
    gate.leaveOnScreen()
    try await ahead.value
  }

  @Test(.timeLimit(.minutes(1)))
  func aRowScrolledAwayGivesUpItsPlace() async throws {
    let gate = ImagePrefetchGate(limits: .init(prefetches: 1, onScreen: 4))
    try await gate.enterPrefetch()
    let gone = Task { try await gate.enterPrefetch() }
    await waits(gate, for: 1)
    let next = Task { try await gate.enterPrefetch() }
    await waits(gate, for: 2)
    gone.cancel()
    await #expect(throws: CancellationError.self) { try await gone.value }
    gate.leavePrefetch()
    try await next.value
    #expect(gate.waitingCount == 0)
  }
}

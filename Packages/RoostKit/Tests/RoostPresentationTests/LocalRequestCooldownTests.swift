import Foundation
import RoostNetworking
import RoostTestSupport
import Testing

@testable import RoostUI

@MainActor @Suite(.timeLimit(.minutes(1))) struct LocalRequestCooldownTests {
  @Test func timerEndsLocallyWithoutRetryingARequest() async throws {
    let wake = TestSuspension()
    let gate = LocalRequestCooldown(wait: { _ in try await wake.wait() })
    #expect(gate.record(RequestFailure.scheduling(.localThrottle(retryAfter: .seconds(30)))))
    #expect(gate.waiting && gate.until != nil)
    #expect(!gate.record(RequestFailure.unavailable))
    #expect(gate.waiting)
    wake.release()
    try await waitForObservation { !gate.waiting }
    #expect(gate.until == nil)
  }

  @Test func oldTimerAndAccountResetCannotClearANewerWait() async throws {
    let first = TestSuspension()
    let second = TestSuspension()
    let gate = LocalRequestCooldown(wait: { duration in
      if duration == .seconds(10) { try await first.wait() } else { try await second.wait() }
    })
    #expect(gate.record(SchedulingError.localThrottle(retryAfter: .seconds(10))))
    gate.reset()
    #expect(!gate.waiting)
    #expect(gate.record(SchedulingError.localThrottle(retryAfter: .seconds(20))))
    first.release()
    #expect(gate.waiting)
    second.release()
    try await waitForObservation { !gate.waiting }
  }
}

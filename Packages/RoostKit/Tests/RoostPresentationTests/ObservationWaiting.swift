import Dispatch
import RoostTestSupport
import Testing

/// Missing/cancelled state transitions fail the test instead of exhausting a polling budget.
@MainActor func expectObservation(_ condition: () -> Bool) async {
  do { try await waitForObservation(condition) } catch { Issue.record(error) }
}

/// Keep the main actor occupied while verifying that work starts on a different executor.
func waitSynchronously(
  _ semaphore: DispatchSemaphore, timeout: DispatchTimeInterval = .seconds(10)
) -> DispatchTimeoutResult {
  semaphore.wait(timeout: .now() + timeout)
}

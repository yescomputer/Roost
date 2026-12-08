import RoostTestSupport
import Testing

/// Missing/cancelled state transitions fail the test instead of exhausting a polling budget.
@MainActor func expectObservation(_ condition: () -> Bool) async {
  do { try await waitForObservation(condition) } catch { Issue.record(error) }
}

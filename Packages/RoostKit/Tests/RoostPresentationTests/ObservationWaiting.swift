import Dispatch
import Observation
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

/// Observation changes recorded since `trackChanges` started tracking a read.
struct ObservedChanges {
  fileprivate let changes = AsyncStream<Void>.makeStream()
}

/// Starts tracking what `read` reads; `changeCount` then says how often that would have redrawn.
@MainActor func trackChanges(_ read: () -> Void) -> ObservedChanges {
  let tracked = ObservedChanges()
  let continuation = tracked.changes.continuation
  withObservationTracking(read) { continuation.yield(()) }
  return tracked
}

/// Ends the tracking and counts the changes it recorded.
func changeCount(_ tracked: ObservedChanges) async -> Int {
  tracked.changes.continuation.finish()
  var count = 0
  for await _ in tracked.changes.stream { count += 1 }
  return count
}

/// How often what `read` reads would have redrawn during `change`.
@MainActor func countNotifications(
  observing read: () -> Void, during change: () async throws -> Void
) async rethrows -> Int {
  let tracked = trackChanges(read)
  try await change()
  return await changeCount(tracked)
}

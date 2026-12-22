import Foundation
import Synchronization

/// Lets pictures on screen go first. A picture read ahead for a row below the screen waits while
/// several on-screen ones are still arriving, and only a few are read ahead at once: on a slow
/// network every transfer under way takes its share from the one the reader is looking at.
///
/// An on-screen transfer never waits. One that needs a picture still waiting here reads it
/// itself, and the waiting one finds it in memory afterwards.
final class ImagePrefetchGate: Sendable {
  struct Limits: Sendable {
    /// Read ahead at the same time.
    var prefetches = 3
    /// With this many on-screen transfers under way nothing new is read ahead.
    var onScreen = 4
  }
  private struct State {
    var onScreen = 0
    var prefetches = 0
    var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    /// Cancelled before their continuation was stored.
    var cancelled: Set<UUID> = []
  }
  private let limits: Limits
  private let state = Mutex(State())

  init(limits: Limits = Limits()) { self.limits = limits }

  var waitingCount: Int { state.withLock { $0.waiting.count } }

  func enterOnScreen() { state.withLock { $0.onScreen += 1 } }
  func leaveOnScreen() { leave { $0.onScreen -= 1 } }

  /// Returns once the prefetch may start; throws `CancellationError` when cancelled first.
  func enterPrefetch() async throws {
    try Task.checkCancellation()
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        let outcome: Result<Void, any Error>? = state.withLock { state in
          if state.cancelled.remove(id) != nil { return .failure(CancellationError()) }
          if state.waiting.isEmpty, admits(state) {
            state.prefetches += 1
            return .success(())
          }
          state.waiting.append((id, continuation))
          return nil
        }
        if let outcome { continuation.resume(with: outcome) }
      }
    } onCancel: {
      let waiting = state.withLock { state in
        guard let index = state.waiting.firstIndex(where: { $0.id == id }) else {
          state.cancelled.insert(id)
          return CheckedContinuation<Void, any Error>?.none
        }
        return state.waiting.remove(at: index).continuation
      }
      waiting?.resume(throwing: CancellationError())
    }
    // A cancellation that came after the prefetch was let in leaves its mark unused.
    state.withLock { _ = $0.cancelled.remove(id) }
  }
  func leavePrefetch() { leave { $0.prefetches -= 1 } }

  private func admits(_ state: State) -> Bool {
    state.prefetches < limits.prefetches && state.onScreen < limits.onScreen
  }

  private func leave(_ change: (inout State) -> Void) {
    let admitted = state.withLock { state in
      change(&state)
      var admitted: [CheckedContinuation<Void, any Error>] = []
      while !state.waiting.isEmpty, admits(state) {
        state.prefetches += 1
        admitted.append(state.waiting.removeFirst().continuation)
      }
      return admitted
    }
    for continuation in admitted { continuation.resume() }
  }
}

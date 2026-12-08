import Foundation
package import RoostDomain
package import RoostIdentity
import Synchronization

/// Lightweight per-key mutex and unknown-outcome barrier for receipt-less read-write-verify
/// settings and feedback adapters. Keeps no domain enums or persistent journal state.
package nonisolated final class GuardedMutationExecutor<
  Key: Hashable & Sendable, Value: Sendable & Equatable
>: Sendable {
  private struct Barrier: Sendable {
    let result: PostActionResult<Value>
    let fence: RequestObservation?
  }

  private struct State: Sendable {
    var running: Set<Key> = []
    var unknown: [Key: Barrier] = [:]
  }

  private let state = Mutex(State())

  package init() {}

  package func isRunning(_ key: Key) -> Bool {
    state.withLock { $0.running.contains(key) }
  }

  package func hasUnknownBarrier(_ key: Key) -> Bool {
    state.withLock { $0.unknown[key] != nil }
  }

  package func unknownResult(for key: Key) -> PostActionResult<Value>? {
    state.withLock { $0.unknown[key]?.result }
  }

  package func unknownFence(for key: Key) -> RequestObservation? {
    state.withLock { $0.unknown[key]?.fence }
  }

  package func clearUnknownBarrier(for key: Key) {
    state.withLock { $0.unknown[key] = nil }
  }

  package func retain(where keep: (Key) -> Bool) {
    state.withLock { current in
      current.unknown = current.unknown.filter { keep($0.key) }
    }
  }

  package func clearUnknownBarrierIfNewer(key: Key, observation: RequestObservation?) {
    state.withLock { current in
      guard !current.running.contains(key), let fence = current.unknown[key]?.fence,
        let observation, observation.clock == fence.clock,
        observation.owner == fence.owner, observation.sequence > fence.sequence
      else { return }
      current.unknown[key] = nil
    }
  }

  package func execute(
    key: Key, owner: AccountRef, observations: RequestObservationClock,
    requireObservationFence: Bool = false,
    allowRetryUnknown: Bool = false,
    storeUnknownBarrier: Bool = true,
    run: (PostActionDispatch) async -> PostActionResult<Value>
  ) async -> PostActionResult<Value> {
    let gate: PostActionResult<Value>? = state.withLock { current in
      if !allowRetryUnknown, let prior = current.unknown[key] { return prior.result }
      guard current.running.insert(key).inserted else {
        return .init(outcome: .notSent(.unavailable), dispatched: false)
      }
      return nil
    }
    if let gate { return gate }
    defer { _ = state.withLock { $0.running.remove(key) } }
    let dispatch = PostActionDispatch()
    let result = await run(dispatch)
    if result.outcome == .unknown {
      if storeUnknownBarrier {
        let fence = try? observations.begin(owner)
        if !requireObservationFence || fence != nil {
          state.withLock { $0.unknown[key] = Barrier(result: result, fence: fence) }
        }
      }
    } else if allowRetryUnknown, case .confirmed = result.outcome {
      state.withLock { $0.unknown[key] = nil }
    }
    return result
  }
}

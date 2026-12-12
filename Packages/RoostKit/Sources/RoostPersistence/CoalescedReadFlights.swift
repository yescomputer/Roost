import Foundation

/// Actor-owned table of in-flight off-actor reads coalesced by `(key, stamp)`.
///
/// Each caller waits on its own `AsyncStream`, so cancelling one waiter wakes only that caller
/// without cancelling shared readers. When the last waiter leaves, the slot is cleared and the
/// underlying task is cancelled immediately so a subsequent reader can reschedule without being
/// cleared by the stale task's late completion.
struct CoalescedReadFlights<Key: Hashable & Sendable, Stamp: Equatable & Sendable, Value: Sendable>
{
  enum Outcome: Sendable {
    case value(Value)
    case failed(any Error)
    case invalidated
  }

  final class Flight {
    let id = UUID()
    let stamp: Stamp
    var task: Task<Void, Never>?
    var result: Outcome?
    var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(stamp: Stamp) {
      self.stamp = stamp
    }

    func finish(_ outcome: Outcome) {
      guard result == nil else { return }
      result = outcome
      wakeWaiters()
    }

    func invalidate() {
      result = .invalidated
      wakeWaiters()
    }

    private func wakeWaiters() {
      for continuation in waiters.values {
        continuation.finish()
      }
    }
  }

  struct Subscription {
    let key: Key
    let flight: Flight
    let waiterID: UUID
    let stream: AsyncStream<Void>
    let joined: Bool
  }

  private var active: [Key: Flight] = [:]

  var count: Int { active.count }

  /// Joins a matching still-running flight or replaces any stale/completed slot with a new flight.
  /// Every returned `Subscription` must be paired with `leave(_:)`.
  mutating func subscribe(for key: Key, stamp: Stamp) -> Subscription {
    let flight: Flight
    let joined: Bool
    if let current = active[key], current.result == nil, current.stamp == stamp {
      flight = current
      joined = true
    } else {
      if let previous = active.removeValue(forKey: key) {
        previous.task?.cancel()
        if previous.result == nil {
          previous.invalidate()
        }
      }
      let created = Flight(stamp: stamp)
      active[key] = created
      flight = created
      joined = false
    }
    let waiterID = UUID()
    let signal = AsyncStream<Void>.makeStream()
    flight.waiters[waiterID] = signal.continuation
    return Subscription(
      key: key, flight: flight, waiterID: waiterID, stream: signal.stream, joined: joined)
  }

  mutating func leave(_ subscription: Subscription) {
    subscription.flight.waiters.removeValue(forKey: subscription.waiterID)
    if subscription.flight.waiters.isEmpty, active[subscription.key] === subscription.flight {
      active.removeValue(forKey: subscription.key)
      subscription.flight.task?.cancel()
    }
  }

  mutating func finish(for key: Key, id: UUID, outcome: Outcome) {
    guard let flight = active[key], flight.id == id, flight.result == nil else { return }
    flight.finish(outcome)
    if flight.waiters.isEmpty {
      active.removeValue(forKey: key)
    }
  }

  mutating func invalidate(for key: Key) {
    guard let flight = active.removeValue(forKey: key) else { return }
    flight.task?.cancel()
    flight.invalidate()
  }

  mutating func invalidate(where shouldInvalidate: (Key) -> Bool) {
    let keys = active.keys.filter(shouldInvalidate)
    for key in keys {
      invalidate(for: key)
    }
  }

  mutating func invalidateAll() {
    let flights = active.values
    active.removeAll()
    for flight in flights {
      flight.task?.cancel()
      flight.invalidate()
    }
  }
}

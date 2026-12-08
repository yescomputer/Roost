public import Foundation

public struct CoalescerStatistics: Sendable, Equatable {
  public let flights: Int
  public let waiters: Int
}

/// Deduplicates concurrent idempotent reads that share an identical request fingerprint (including
/// account, credential revision, query generation and encoded parameters). Cancelling one waiter
/// only cancels that caller; the underlying flight is cancelled only when the last waiter leaves.
public actor ReadCoalescer<Key: Hashable & Sendable> {
  private struct Flight {
    let id: UUID
    let startedAt: ContinuousClock.Instant
    let task: Task<Void, Never>
    var waiters: [UUID: CheckedContinuation<NetworkResponse, any Error>]
  }
  private var flights: [Key: Flight] = [:]
  private var observers: [UUID: AsyncStream<CoalescerStatistics>.Continuation] = [:]
  public init() {}

  public func observations() -> AsyncStream<CoalescerStatistics> {
    let id = UUID()
    let pair = AsyncStream<CoalescerStatistics>.makeStream(bufferingPolicy: .bufferingNewest(1))
    observers[id] = pair.continuation
    pair.continuation.yield(statistics)
    pair.continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
    return pair.stream
  }
  private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
  public var statistics: CoalescerStatistics {
    CoalescerStatistics(
      flights: flights.count, waiters: flights.values.reduce(0) { $0 + $1.waiters.count })
  }
  private func publish() { for observer in observers.values { observer.yield(statistics) } }

  /// Ordinary reads share the existing flight. A freshness boundary may only share a flight
  /// created after that boundary; an older flight keeps its existing waiters and cancellation.
  public func perform(
    key: Key, notBefore: ContinuousClock.Instant? = nil,
    operation: @escaping @Sendable () async throws -> NetworkResponse
  ) async throws -> NetworkResponse {
    if let notBefore, let flight = flights[key], flight.startedAt < notBefore {
      try Task.checkCancellation()
      let response = try await operation()
      try Task.checkCancellation()
      return response
    }
    let waiter = UUID()
    let response: NetworkResponse = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if flights[key] != nil {
          flights[key]?.waiters[waiter] = continuation
        } else {
          let id = UUID()
          // Capture before the task can dispatch HTTP: this is a conservative lower bound.
          let startedAt = ContinuousClock.now
          let task = Task.detached { [weak self] in
            let result: Result<NetworkResponse, any Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            await self?.finish(key: key, id: id, result: result)
          }
          flights[key] = Flight(
            id: id, startedAt: startedAt, task: task, waiters: [waiter: continuation])
        }
        publish()
      }
    } onCancel: {
      Task { await self.cancel(key: key, waiter: waiter) }
    }
    try Task.checkCancellation()
    return response
  }

  private func finish(key: Key, id: UUID, result: Result<NetworkResponse, any Error>) {
    guard let flight = flights[key], flight.id == id else { return }
    flights.removeValue(forKey: key)
    for waiter in flight.waiters.values { waiter.resume(with: result) }
    publish()
  }

  private func cancel(key: Key, waiter: UUID) {
    guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter)
    else { return }
    continuation.resume(throwing: CancellationError())
    if flight.waiters.isEmpty {
      flights.removeValue(forKey: key)
      flight.task.cancel()
    } else {
      flights[key] = flight
    }
    publish()
  }
}

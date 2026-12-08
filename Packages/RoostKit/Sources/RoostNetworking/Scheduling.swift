public import Foundation
public import RoostIdentity

public enum SchedulingError: Error, Sendable, Equatable {
  case invalidPolicy
  case localThrottle(retryAfter: Duration)
  case serverBackoff(retryAfter: Duration)
}
public enum DeadlineError: Error, Sendable { case exceeded }

public struct TimeoutProfile: Sendable {
  public let name: String
  public let idleSeconds: TimeInterval
  public let overall: Duration?
  public init(name: String, idleSeconds: TimeInterval, overall: Duration?) throws {
    guard !name.isEmpty, idleSeconds.isFinite, idleSeconds > 0, overall.map({ $0 > .zero }) ?? true
    else { throw SchedulingError.invalidPolicy }
    self.name = name
    self.idleSeconds = idleSeconds
    self.overall = overall
  }
}

public enum Deadline {
  public static func run<Value: Sendable>(
    budget: Duration?, clock: any RequestClock,
    operation: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    guard let budget else { return try await operation() }
    return try await withThrowingTaskGroup(of: Value.self) { group in
      group.addTask { try await operation() }
      group.addTask {
        try await clock.sleep(for: budget)
        throw DeadlineError.exceeded
      }
      defer { group.cancelAll() }
      guard let value = try await group.next() else { throw DeadlineError.exceeded }
      return value
    }
  }
}

public struct SchedulerPermit: Hashable, Sendable {
  let id: UUID
  let origin: NetworkOrigin
}

/// Coordinates local request pacing, per-origin concurrency caps and shared 503 server backoff
/// separately. Local pacing is not server rate-limit management: a full local window or a busy
/// origin queues the caller in FIFO order instead of failing, and waiting for a shared origin
/// cooldown does not hold a concurrency permit or consume a retry attempt. Queued callers leave
/// immediately when their task is cancelled; the request's own overall deadline bounds the wait.
public actor RequestScheduler {
  private struct Waiter {
    let id: UUID
    let origin: NetworkOrigin
    let continuation: CheckedContinuation<SchedulerPermit, any Error>
  }
  private let clock: any RequestClock
  private let maximumRequests: Int
  private let window: Duration
  private let maximumPerOrigin: Int
  private var timestamps: [Duration] = []
  private var observedTime: Duration = .zero
  private var permits: [UUID: NetworkOrigin] = [:]
  private var serverNotBefore: [NetworkOrigin: Duration] = [:]
  private var waiters: [Waiter] = []
  private var windowTimer: (id: UUID, task: Task<Void, Never>)?

  public init(
    maximumRequests: Int = 60, window: Duration = .seconds(5), maximumPerOrigin: Int = 8,
    clock: any RequestClock = MonotonicRequestClock()
  ) throws {
    guard maximumRequests > 0, maximumPerOrigin > 0, window > .zero else {
      throw SchedulingError.invalidPolicy
    }
    self.maximumRequests = maximumRequests
    self.window = window
    self.maximumPerOrigin = maximumPerOrigin
    self.clock = clock
  }

  /// Extends the shared read cooldown for `origin` (for example after HTTP 503). Cooldowns are
  /// monotonic: a shorter delay never shortens an active backoff window.
  public func deferReads(origin: NetworkOrigin, for delay: Duration) async {
    let now = await clock.now()
    serverNotBefore = serverNotBefore.filter { $0.value > now }
    guard delay > .zero else { return }
    serverNotBefore[origin] = max(serverNotBefore[origin] ?? now, now + delay)
  }

  /// Admits a request without server gates (writes and tests). Waits in FIFO order for local
  /// capacity.
  public func acquire(origin: NetworkOrigin) async throws -> SchedulerPermit {
    try await acquire(origin: origin, serverWaitBudget: nil)
  }

  /// A read supplies its original remaining budget and revalidates ownership in that closure.
  /// A missing closure bypasses server gates (writes); a closure returning nil cannot wait for a
  /// server cooldown. Local capacity is always waited for in FIFO order.
  public func acquire(
    origin: NetworkOrigin, serverWaitBudget: (@Sendable () async throws -> Duration?)?
  ) async throws -> SchedulerPermit {
    while true {
      let budget = try await serverWaitBudget?()
      if serverWaitBudget != nil, let delay = await serverDelay(origin: origin) {
        guard let remaining = budget, delay < remaining else {
          throw SchedulingError.serverBackoff(retryAfter: delay)
        }
        try await clock.sleep(for: delay)
        try Task.checkCancellation()
        continue
      }
      let permit = try await enqueue(origin: origin)
      // Queueing can outlast a cooldown that began meanwhile; reads go back to wait it out
      // without holding the permit.
      if serverWaitBudget != nil, await serverDelay(origin: origin) != nil {
        release(permit)
        continue
      }
      return permit
    }
  }

  public func release(_ permit: SchedulerPermit) {
    guard permits.removeValue(forKey: permit.id) != nil else { return }
    admit(at: observedTime)
  }

  public var activeCount: Int { permits.count }
  public var queuedCount: Int { waiters.count }

  private func serverDelay(origin: NetworkOrigin) async -> Duration? {
    observedTime = max(observedTime, await clock.now())
    guard let until = serverNotBefore[origin], until > observedTime else { return nil }
    return until - observedTime
  }

  private func enqueue(origin: NetworkOrigin) async throws -> SchedulerPermit {
    try Task.checkCancellation()
    let now = await clock.now()
    let id = UUID()
    let permit = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<SchedulerPermit, any Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        waiters.append(Waiter(id: id, origin: origin, continuation: continuation))
        admit(at: now)
      }
    } onCancel: {
      Task { await self.cancelWaiter(id) }
    }
    if Task.isCancelled {
      release(permit)
      throw CancellationError()
    }
    return permit
  }

  private func cancelWaiter(_ id: UUID) {
    guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
    waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    if waiters.isEmpty {
      windowTimer?.task.cancel()
      windowTimer = nil
    }
  }

  /// Grants permits in arrival order. The local window is shared by every origin; a waiter whose
  /// origin is at its concurrency cap does not hold back waiters for other origins.
  private func admit(at now: Duration) {
    observedTime = max(observedTime, now)
    timestamps.removeAll { $0 <= observedTime - window }
    var active = Dictionary(permits.values.map { ($0, 1) }, uniquingKeysWith: +)
    var index = 0
    while index < waiters.count, timestamps.count < maximumRequests {
      let waiter = waiters[index]
      guard active[waiter.origin, default: 0] < maximumPerOrigin else {
        index += 1
        continue
      }
      waiters.remove(at: index)
      let permit = SchedulerPermit(id: waiter.id, origin: waiter.origin)
      timestamps.append(observedTime)
      permits[permit.id] = waiter.origin
      active[waiter.origin, default: 0] += 1
      waiter.continuation.resume(returning: permit)
    }
    scheduleWindowTimer()
  }

  private func scheduleWindowTimer() {
    guard !waiters.isEmpty, timestamps.count >= maximumRequests, windowTimer == nil,
      let oldest = timestamps.first
    else { return }
    let delay = max(.zero, oldest + window - observedTime)
    let id = UUID()
    windowTimer = (
      id,
      Task { [clock] in
        guard (try? await clock.sleep(for: delay)) != nil else { return }
        await self.windowTimerFired(id)
      }
    )
  }

  private func windowTimerFired(_ id: UUID) async {
    guard windowTimer?.id == id else { return }
    windowTimer = nil
    admit(at: await clock.now())
  }
}

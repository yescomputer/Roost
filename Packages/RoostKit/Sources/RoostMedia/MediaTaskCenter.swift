public import Foundation
public import RoostIdentity
import Synchronization

/// Background time granted by the host; ended when the task finishes.
public protocol BackgroundAssertion: Sendable {
  func end() async
}

/// The app's way of asking to keep running after it leaves the foreground (PLATFORM-02).
public protocol BackgroundExecutionHost: Sendable {
  /// nil when the host refuses; the task then runs in the foreground without extra time.
  /// `expired` runs if the granted time ends before `end()`.
  func begin(named name: String, expired: @escaping @Sendable () -> Void) async
    -> (any BackgroundAssertion)?
}

public enum MediaTaskInterruption: String, Sendable, Equatable {
  /// The granted time ran out; the task stopped and can be started again.
  case backgroundExpired
}

public enum MediaTaskExecutionError: Error, Sendable {
  case interrupted(MediaTaskInterruption)
}

public enum MediaTaskState: Sendable, Equatable {
  case running(UploadProgress?)
  case completed(UploadResult)
  case failed(UploadFailure)
  case cancelled
  case interrupted(MediaTaskInterruption)

  public var isFinal: Bool { if case .running = self { false } else { true } }
}

/// Media uploads that belong to the app rather than to a page. Closing the editor does not end
/// a task; its state stays queryable by identifier, and every change is published. Background
/// assertions only extend this process's lifetime; they are not background URLSession recovery.
public actor MediaTaskCenter {
  /// Expiry can be signalled synchronously before the host's `begin` returns. Record it before
  /// hopping back to the actor, so no work starts in the interval between those two events.
  private final class Attempt: Sendable {
    let id = UUID()
    private let storage = Mutex<MediaTaskState?>(nil)
    var interruption: MediaTaskState? { storage.withLock { $0 } }
    func interrupt(with state: MediaTaskState) {
      storage.withLock { if $0 == nil { $0 = state } }
    }
  }

  private struct Job {
    /// A task ID can be retried; callbacks belong to one particular attempt of that ID.
    let attempt: Attempt
    let owner: AccountRef
    var state: MediaTaskState
    var task: Task<Void, Never>?
    var listeners: [UUID: AsyncStream<MediaTaskState>.Continuation] = [:]
  }
  private let host: any BackgroundExecutionHost
  private var jobs: [UUID: Job] = [:]

  public init(host: any BackgroundExecutionHost) { self.host = host }

  public func state(of id: UUID) -> MediaTaskState? { jobs[id]?.state }

  public func tasks(owner: AccountRef) -> [UUID: MediaTaskState] {
    jobs.filter { $0.value.owner == owner }.mapValues(\.state)
  }

  /// Every state from the current one on; the stream ends with the final state.
  public func updates(for id: UUID) -> AsyncStream<MediaTaskState> {
    let (stream, continuation) = AsyncStream<MediaTaskState>.makeStream()
    guard let job = jobs[id] else {
      continuation.finish()
      return stream
    }
    continuation.yield(job.state)
    if job.state.isFinal {
      continuation.finish()
    } else {
      let listener = UUID()
      let attempt = job.attempt.id
      jobs[id]?.listeners[listener] = continuation
      continuation.onTermination = { [weak self] _ in
        Task { await self?.removeListener(listener, task: id, attempt: attempt) }
      }
    }
    return stream
  }

  /// Starts a task once the host grants background time; a refusal is reported, not ignored.
  /// Explicit cancellation and expiry also apply while the host is still acquiring that time.
  @discardableResult
  public func start(
    _ id: UUID, owner: AccountRef,
    work:
      @escaping @Sendable (@escaping @Sendable (UploadProgress) -> Void) async throws
      -> UploadResult
  ) async -> MediaTaskState {
    await start(id, owner: owner, attempt: Attempt(), work: work)
  }

  /// Await a single owned attempt. Cancellation waits for the actual upload to unwind before
  /// returning, so the caller can safely remove prepared files. A cancelled observer alone
  /// must never leave work using files that its caller has already deleted.
  public func perform(
    _ id: UUID, owner: AccountRef,
    work:
      @escaping @Sendable (@escaping @Sendable (UploadProgress) -> Void) async throws
      -> UploadResult
  ) async throws -> UploadResult {
    try Task.checkCancellation()
    guard jobs[id]?.state.isFinal != false else {
      throw UploadFailure(stage: .preparing, reason: .invalidRequest)
    }
    let attempt = Attempt()
    return try await withTaskCancellationHandler {
      let initial = await start(id, owner: owner, attempt: attempt, work: work)
      if Task.isCancelled {
        attempt.interrupt(with: .cancelled)
        interrupt(id, attempt: attempt.id, with: .cancelled)
      }
      if initial.isFinal {
        try Task.checkCancellation()
        return try Self.result(from: initial)
      }
      guard jobs[id]?.attempt.id == attempt.id else { throw CancellationError() }
      // Bind the stream while still on the actor. Looking up only the public task ID inside
      // the later waiter could accidentally subscribe to a retry that replaced this attempt.
      let stream = updates(for: id)
      // Unstructured observation intentionally survives cancellation of the awaiting caller.
      let waiter = Task {
        for await state in stream where state.isFinal {
          return try Self.result(from: state)
        }
        throw CancellationError()
      }
      return try await waiter.value
    } onCancel: {
      attempt.interrupt(with: .cancelled)
      Task { await self.interrupt(id, attempt: attempt.id, with: .cancelled) }
    }
  }

  private static func result(from state: MediaTaskState) throws -> UploadResult {
    switch state {
    case .completed(let result): return result
    case .failed(let failure): throw failure
    case .interrupted(let reason): throw MediaTaskExecutionError.interrupted(reason)
    case .cancelled, .running: throw CancellationError()
    }
  }

  private func start(
    _ id: UUID, owner: AccountRef, attempt: Attempt,
    work:
      @escaping @Sendable (@escaping @Sendable (UploadProgress) -> Void) async throws
      -> UploadResult
  ) async -> MediaTaskState {
    if let existing = jobs[id], !existing.state.isFinal {
      guard existing.owner == owner else {
        return .failed(UploadFailure(stage: .preparing, reason: .invalidRequest))
      }
      return existing.state
    }
    jobs[id] = Job(attempt: attempt, owner: owner, state: .running(nil))
    let assertion = await host.begin(
      named: "media-upload",
      expired: { [weak self] in
        attempt.interrupt(with: .interrupted(.backgroundExpired))
        Task { await self?.expire(id, attempt: attempt.id) }
      })
    // `begin` suspends. Cancellation, expiry, or a later attempt may have replaced this job.
    guard let job = jobs[id], job.attempt.id == attempt.id, !job.state.isFinal else {
      await assertion?.end()
      return attempt.interruption ?? .cancelled
    }
    if let interrupted = attempt.interruption {
      await assertion?.end()
      // The await can allow a newer attempt to start after an expiry callback finished this one.
      if jobs[id]?.attempt.id == attempt.id, jobs[id]?.state.isFinal == false {
        finish(id, interrupted)
      }
      return interrupted
    }
    // Background time is best effort: without it the upload still runs while the app is open.
    let task = Task { [weak self] in
      guard let self else {
        await assertion?.end()
        return
      }
      let outcome: MediaTaskState
      do {
        try Task.checkCancellation()
        guard attempt.interruption == nil else { throw CancellationError() }
        let result = try await work { progress in
          Task { await self.report(id, attempt: attempt.id, progress) }
        }
        guard result.task == id, result.owner == owner else {
          throw UploadFailure(stage: .preparing, reason: .invalidRequest)
        }
        outcome = .completed(result)
      } catch is CancellationError {
        outcome = .cancelled
      } catch let failure as UploadFailure {
        outcome = .failed(failure)
      } catch {
        outcome = .failed(UploadFailure(stage: .preparing, reason: .rejected))
      }
      // A running upload releases its assertion before publishing its final state.
      await assertion?.end()
      await self.completed(id, attempt: attempt.id, outcome)
    }
    jobs[id]?.task = task
    return .running(nil)
  }

  public func cancel(_ id: UUID) { interrupt(id, with: .cancelled) }

  private func expire(_ id: UUID, attempt: UUID) {
    guard jobs[id]?.attempt.id == attempt else { return }
    interrupt(id, with: .interrupted(.backgroundExpired))
  }

  private func interrupt(_ id: UUID, attempt: UUID, with state: MediaTaskState) {
    guard jobs[id]?.attempt.id == attempt else { return }
    interrupt(id, with: state)
  }

  private func interrupt(_ id: UUID, with state: MediaTaskState) {
    guard let job = jobs[id], !job.state.isFinal else { return }
    job.attempt.interrupt(with: state)
    if let task = job.task {
      // Keep an executing job occupied until it unwinds, even if its work ignores cancellation.
      task.cancel()
    } else {
      finish(id, job.attempt.interruption ?? state)
    }
  }

  /// Progress arrives through separate tasks. Neither a prior attempt nor a delayed stage may
  /// overwrite current progress; progress after an interruption is ignored altogether.
  private func report(_ id: UUID, attempt: UUID, _ progress: UploadProgress) {
    guard let job = jobs[id], job.attempt.id == attempt, job.attempt.interruption == nil,
      case .running(let current) = job.state, progress.follows(current)
    else { return }
    publish(id, .running(progress))
  }

  private func completed(_ id: UUID, attempt: UUID, _ outcome: MediaTaskState) {
    guard let job = jobs[id], job.attempt.id == attempt, !job.state.isFinal else { return }
    finish(id, job.attempt.interruption ?? outcome)
  }

  private func removeListener(_ listener: UUID, task id: UUID, attempt: UUID) {
    guard jobs[id]?.attempt.id == attempt else { return }
    jobs[id]?.listeners[listener] = nil
  }

  private func finish(_ id: UUID, _ state: MediaTaskState) {
    publish(id, state)
    for listener in jobs[id]?.listeners.values ?? [:].values { listener.finish() }
    jobs[id]?.listeners = [:]
    jobs[id]?.task = nil
  }

  private func publish(_ id: UUID, _ state: MediaTaskState) {
    jobs[id]?.state = state
    for listener in jobs[id]?.listeners.values ?? [:].values { listener.yield(state) }
  }
}

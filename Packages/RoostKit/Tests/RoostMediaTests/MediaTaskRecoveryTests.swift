import Foundation
import RoostIdentity
import Synchronization
import Testing

@testable import RoostMedia

/// Holds admission open so cancellation, expiry and retry can be ordered without sleeps.
private actor RecoveryHost: BackgroundExecutionHost {
  private struct Admission {
    let expired: @Sendable () -> Void
    var reply: CheckedContinuation<(any BackgroundAssertion)?, Never>?
  }
  private var admissions: [Admission] = []
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private(set) var ended: [Int] = []

  func begin(named name: String, expired: @escaping @Sendable () -> Void) async
    -> (any BackgroundAssertion)?
  {
    await withCheckedContinuation { reply in
      admissions.append(Admission(expired: expired, reply: reply))
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }

  func waitForAdmission(_ count: Int) async {
    while admissions.count < count {
      await withCheckedContinuation { arrivals.append($0) }
    }
  }

  func resolve(_ index: Int, grants: Bool = true, alreadyExpired: Bool = false) {
    if alreadyExpired { admissions[index].expired() }
    admissions[index].reply?.resume(
      returning: grants ? RecoveryAssertion(host: self, index: index) : nil)
    admissions[index].reply = nil
  }

  func expire(_ index: Int) { admissions[index].expired() }
  func recordEnd(_ index: Int) { ended.append(index) }
}

private struct RecoveryAssertion: BackgroundAssertion {
  let host: RecoveryHost
  let index: Int
  func end() async { await host.recordEnd(index) }
}

/// Deliberately ignores cancellation until released, like a late external completion.
private actor RecoveryWork {
  private var reply: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private var progress: (@Sendable (UploadProgress) -> Void)?
  private(set) var starts = 0

  func run(_ result: UploadResult, progress: @escaping @Sendable (UploadProgress) -> Void)
    async -> UploadResult
  {
    self.progress = progress
    starts += 1
    await withCheckedContinuation { reply in
      self.reply = reply
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
    return result
  }

  func waitForStart() async {
    while reply == nil {
      await withCheckedContinuation { arrivals.append($0) }
    }
  }

  func release() {
    reply?.resume()
    reply = nil
  }

  func report(_ value: UploadProgress) { progress?(value) }
}

struct MediaTaskRecoveryTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  private func result(_ task: UUID, owner: AccountRef? = nil) -> UploadResult {
    UploadResult(
      task: task, owner: owner ?? self.owner, purpose: .post, mediaID: "synthetic-media",
      byteCount: 100, sha256: String(repeating: "a", count: 64))
  }

  private func finalState(_ center: MediaTaskCenter, task: UUID) async -> MediaTaskState? {
    var last: MediaTaskState?
    for await value in await center.updates(for: task) { last = value }
    return last
  }

  @Test(.timeLimit(.minutes(1)))
  func cancellationDuringAdmissionNeverStartsWorkAndReleasesLateGrant() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let ran = Mutex(false)
    let start = Task {
      await center.start(id, owner: owner) { _ in
        ran.withLock { $0 = true }
        return result(id)
      }
    }
    await host.waitForAdmission(1)
    await center.cancel(id)
    #expect(await finalState(center, task: id) == .cancelled)
    await host.resolve(0)
    #expect(await start.value == .cancelled)
    #expect(!ran.withLock { $0 })
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1))) func alreadyExpiredGrantNeverStartsWork() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let ran = Mutex(false)
    let start = Task {
      await center.start(id, owner: owner) { _ in
        ran.withLock { $0 = true }
        return result(id)
      }
    }
    await host.waitForAdmission(1)
    // The callback fires before begin returns; no actor scheduling order is assumed.
    await host.resolve(0, alreadyExpired: true)
    #expect(await start.value == .interrupted(.backgroundExpired))
    #expect(await finalState(center, task: id) == .interrupted(.backgroundExpired))
    #expect(!ran.withLock { $0 })
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1))) func oldAdmissionCannotRefuseOrExpireANewerAttempt() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let old = Task { await center.start(id, owner: owner) { _ in result(id) } }
    await host.waitForAdmission(1)
    await center.cancel(id)
    let work = RecoveryWork()
    let retry = Task {
      await center.start(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(2)
    await host.resolve(0, grants: false, alreadyExpired: true)
    #expect(await old.value == .cancelled)
    #expect(await center.state(of: id) == .running(nil))
    await host.resolve(1)
    #expect(await retry.value == .running(nil))
    await work.waitForStart()
    await work.release()
    #expect(await finalState(center, task: id) == .completed(result(id)))
    #expect(await host.ended == [1])
  }

  @Test(.timeLimit(.minutes(1))) func cancelledWorkCannotReturnLateSuccessOrBeStartedTwice() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let work = RecoveryWork()
    let start = Task {
      await center.start(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(1)
    await host.resolve(0)
    _ = await start.value
    await work.waitForStart()
    await center.cancel(id)
    let ranAgain = Mutex(false)
    #expect(
      await center.start(id, owner: owner) { _ in
        ranAgain.withLock { $0 = true }
        return result(id)
      } == .running(nil))
    await work.release()
    #expect(await finalState(center, task: id) == .cancelled)
    #expect(!ranAgain.withLock { $0 })
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1))) func expiryWinsOverNonCooperativeCompletion() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let work = RecoveryWork()
    let start = Task {
      await center.start(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(1)
    await host.resolve(0)
    _ = await start.value
    await work.waitForStart()
    await host.expire(0)
    await work.release()
    #expect(await finalState(center, task: id) == .interrupted(.backgroundExpired))
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1)))
  func anotherSessionCannotJoinAnActiveUploadOrSupplyItsResult() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let later = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    let start = Task {
      await center.start(id, owner: owner) { _ in result(id, owner: later) }
    }
    await host.waitForAdmission(1)
    #expect(
      await center.start(id, owner: later) { _ in result(id, owner: later) }
        == .failed(UploadFailure(stage: .preparing, reason: .invalidRequest)))
    await host.resolve(0)
    _ = await start.value
    #expect(
      await finalState(center, task: id)
        == .failed(UploadFailure(stage: .preparing, reason: .invalidRequest)))
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1))) func aDifferentTaskResultIsRejected() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let start = Task { await center.start(id, owner: owner) { _ in result(UUID()) } }
    await host.waitForAdmission(1)
    await host.resolve(0)
    _ = await start.value
    #expect(
      await finalState(center, task: id)
        == .failed(UploadFailure(stage: .preparing, reason: .invalidRequest)))
  }

  @Test(.timeLimit(.minutes(1)))
  func retryIgnoresOldProgressAndCurrentProgressNeverRegresses() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let oldWork = RecoveryWork()
    let old = Task {
      await center.start(id, owner: owner) { progress in
        await oldWork.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(1)
    await host.resolve(0)
    _ = await old.value
    await oldWork.waitForStart()
    await oldWork.release()
    #expect(await finalState(center, task: id) == .completed(result(id)))

    let work = RecoveryWork()
    let retry = Task {
      await center.start(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(2)
    await host.resolve(1)
    _ = await retry.value
    await work.waitForStart()
    let stream = await center.updates(for: id)
    let observed = Task {
      var values: [UploadProgress] = []
      for await state in stream {
        if case .running(let progress?) = state { values.append(progress) }
      }
      return values
    }
    let finalizing = UploadProgress(
      stage: .finalizing, transferredBytes: 100, confirmedBytes: 100, totalBytes: 100)
    await work.report(finalizing)
    for await state in await center.updates(for: id) {
      if state == .running(finalizing) { break }
    }
    // Equal byte counts cannot move the phase backward; invalid byte totals are discarded.
    await work.report(
      UploadProgress(stage: .appending, transferredBytes: 100, confirmedBytes: 100, totalBytes: 100)
    )
    await work.report(
      UploadProgress(
        stage: .processing, transferredBytes: 101, confirmedBytes: 101, totalBytes: 100))
    await work.report(
      UploadProgress(
        stage: .processing, transferredBytes: 100, confirmedBytes: 100, totalBytes: 200))
    await oldWork.report(
      UploadProgress(
        stage: .processing, transferredBytes: 100, confirmedBytes: 100, totalBytes: 300))
    await host.expire(0)
    let processing = UploadProgress(
      stage: .processing, transferredBytes: 100, confirmedBytes: 100, totalBytes: 100)
    await work.report(processing)
    for await state in await center.updates(for: id) {
      if state == .running(processing) { break }
    }
    await work.release()
    #expect(await finalState(center, task: id) == .completed(result(id)))
    let values = await observed.value
    #expect(values.first == finalizing && values.last == processing)
    #expect(values.allSatisfy { $0 == finalizing || $0 == processing })
    #expect(await host.ended == [0, 1])
  }

  @Test(.timeLimit(.minutes(1)))
  func awaitedAttemptCancellationDuringAdmissionNeverStartsWork() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let ran = Mutex(false)
    let work = Task {
      try await center.perform(id, owner: owner) { _ in
        ran.withLock { $0 = true }
        return result(id)
      }
    }
    await host.waitForAdmission(1)
    work.cancel()
    await host.resolve(0)
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(!ran.withLock { $0 })
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1)))
  func awaitedCancellationDoesNotReturnUntilWorkReleasesItsFiles() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let work = RecoveryWork()
    let returned = Mutex(false)
    let waiting = Task {
      defer { returned.withLock { $0 = true } }
      return try await center.perform(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(1)
    await host.resolve(0)
    await work.waitForStart()
    waiting.cancel()
    await center.cancel(id)
    #expect(!returned.withLock { $0 })
    #expect(await host.ended.isEmpty)
    await work.release()
    await #expect(throws: CancellationError.self) { try await waiting.value }
    #expect(returned.withLock { $0 })
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondAwaitedAttemptCannotJoinOrCancelTheFirst() async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let work = RecoveryWork()
    let first = Task {
      try await center.perform(id, owner: owner) { progress in
        await work.run(result(id), progress: progress)
      }
    }
    await host.waitForAdmission(1)
    await host.resolve(0)
    await work.waitForStart()
    await #expect(throws: UploadFailure.self) {
      try await center.perform(id, owner: owner) { _ in result(id) }
    }
    #expect(await work.starts == 1)
    await work.release()
    let completed = try? await first.value
    #expect(completed == result(id))
    #expect(await host.ended == [0])
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func lateAdmissionCannotMakeAnOldPerformerObserveARetry(differentOwner: Bool) async {
    let host = RecoveryHost()
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let oldRan = Mutex(false)
    let old = Task {
      try await center.perform(id, owner: owner) { _ in
        oldRan.withLock { $0 = true }
        return result(id)
      }
    }
    await host.waitForAdmission(1)
    await center.cancel(id)
    let nextOwner =
      differentOwner
      ? AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1) : owner
    let retry = Task {
      try await center.perform(id, owner: nextOwner) { _ in result(id, owner: nextOwner) }
    }
    await host.waitForAdmission(2)
    await host.resolve(0)
    // The old call must finish without waiting for, or consuming, the retry's result.
    await #expect(throws: CancellationError.self) { try await old.value }
    #expect(!oldRan.withLock { $0 })
    await host.resolve(1)
    let completed = try? await retry.value
    #expect(completed == result(id, owner: nextOwner))
    #expect(await host.ended == [0, 1])
  }

}

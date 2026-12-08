import Foundation
import RoostIdentity
import RoostNetworking
import RoostTestSupport
import Synchronization
import Testing

@testable import RoostMedia

private actor Host: BackgroundExecutionHost {
  private let grants: Bool
  private(set) var ended = 0
  private var expire: (@Sendable () -> Void)?
  init(grants: Bool) { self.grants = grants }
  func begin(named name: String, expired: @escaping @Sendable () -> Void) -> (
    any BackgroundAssertion
  )? {
    guard grants else { return nil }
    expire = expired
    return Assertion(host: self)
  }
  func runOutOfTime() { expire?() }
  fileprivate func recordEnd() { ended += 1 }
}

private struct Assertion: BackgroundAssertion {
  let host: Host
  func end() async { await host.recordEnd() }
}

/// Accepts every segment and finishes processing immediately.
private actor Commands: MediaUploadCommands {
  nonisolated let entered = TestEvents<Int>()
  private var pending: [Int: TestSuspension] = [:]
  private var automatic = false
  func release(_ segment: Int) { pending[segment]?.release() }
  func releaseRemaining() {
    automatic = true
    for gate in pending.values { gate.release() }
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  { "synthetic-media" }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    guard !automatic else { return }
    let gate = TestSuspension()
    pending[segmentIndex] = gate
    defer { pending[segmentIndex] = nil }
    entered.send(segmentIndex)
    try await gate.wait()
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  { .succeeded }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState { .succeeded }
}

struct MediaTaskCenterTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  private func file(bytes: Int) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-task-\(UUID().uuidString).bin")
    try Data(repeating: 7, count: bytes).write(to: url)
    return url
  }

  @Test func test_PLATFORM_02_tasksOutliveTheirPageAndReportProgressUntilTheyFinish()
    async throws
  {
    let source = try file(bytes: 10_000)
    defer { try? FileManager.default.removeItem(at: source) }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let commands = Commands()
    defer { Task { await commands.releaseRemaining() } }
    let uploader = MediaUploader(
      commands: commands,
      policy: try ProcessingWaitPolicy(),
      scratch: scratch)
    let host = Host(grants: true)
    let center = MediaTaskCenter(host: host)
    let id = UUID()
    let request = UploadRequest(
      task: id, owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
      category: "tweet_image", segmentBytes: 2_500)
    #expect(
      await center.start(id, owner: owner) { progress in
        try await uploader.upload(request, progress: progress)
      } == .running(nil))
    #expect(try await commands.entered.next() == 0)
    // The editor closes after the first segment, while the next segment is held.
    var seen: [Int] = []
    for await state in await center.updates(for: id) {
      if case .running(let progress?) = state { seen.append(progress.transferredBytes) }
      if case .running(let progress?) = state {
        if progress.transferredBytes == 0 { await commands.release(0) }
        if progress.transferredBytes >= 2_500 { break }
      }
    }
    #expect(seen.count >= 2)
    #expect(await center.state(of: id)?.isFinal == false)
    await commands.releaseRemaining()
    for await state in await center.updates(for: id) { if state.isFinal { break } }
    guard case .completed(let result)? = await center.state(of: id) else {
      Issue.record("The task should complete after its page is gone")
      return
    }
    #expect(result.byteCount == 10_000 && result.mediaID == "synthetic-media")
    #expect(seen == seen.sorted())
    #expect(await center.tasks(owner: owner).keys.contains(id))
    #expect(await host.ended == 1)
    // A finished task's stream replays its final state and ends.
    var replay: [MediaTaskState] = []
    for await state in await center.updates(for: id) { replay.append(state) }
    #expect(replay.count == 1 && replay.first?.isFinal == true)
  }

  @Test func refusedBackgroundTimeStillRunsAndExpiredTimeGivesAnExplicitResult() async throws {
    let refusing = MediaTaskCenter(host: Host(grants: false))
    let ran = Mutex(false)
    let foreground = UUID()
    let started = await refusing.start(foreground, owner: owner) { _ in
      ran.withLock { $0 = true }
      throw CancellationError()
    }
    #expect(started == .running(nil))
    for await state in await refusing.updates(for: foreground) { if state.isFinal { break } }
    #expect(ran.withLock { $0 })

    let host = Host(grants: true)
    let center = MediaTaskCenter(host: host)
    let expiring = UUID()
    let expiringWork = TestSuspension()
    await center.start(expiring, owner: owner) { _ in
      try await expiringWork.wait()
      throw CancellationError()
    }
    await host.runOutOfTime()
    for await state in await center.updates(for: expiring) { if state.isFinal { break } }
    #expect(await center.state(of: expiring) == .interrupted(.backgroundExpired))
    // A person's cancellation is reported as such, not as an expiry.
    let cancelled = UUID()
    let cancelledWork = TestSuspension()
    await center.start(cancelled, owner: owner) { _ in
      try await cancelledWork.wait()
      throw CancellationError()
    }
    await center.cancel(cancelled)
    for await state in await center.updates(for: cancelled) { if state.isFinal { break } }
    #expect(await center.state(of: cancelled) == .cancelled)
    #expect(await host.ended == 2)
  }
}

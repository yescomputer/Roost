import CryptoKit
import Foundation
import RoostIdentity
import RoostMedia
import RoostNetworking
import Synchronization
import Testing

/// Virtual time: sleeping advances the clock instantly and records each wait.
actor VirtualClock: RequestClock {
  private var elapsed: Duration = .zero
  private(set) var sleeps: [Duration] = []
  private let beforeSleep: (@Sendable () -> Void)?
  init(beforeSleep: (@Sendable () -> Void)? = nil) { self.beforeSleep = beforeSleep }
  func now() -> Duration { elapsed }
  func sleep(for duration: Duration) async throws {
    try Task.checkCancellation()
    beforeSleep?()
    sleeps.append(duration)
    elapsed += duration
  }
}

actor ScriptedUpload: MediaUploadCommands {
  enum Call: Equatable {
    case initialize(Int)
    case append(Int, Int)
    case finalize, status
  }
  private(set) var calls: [Call] = []
  private(set) var md5: String?
  private var states: [ProcessingState]
  private let blockAppend: Int?
  private var blocked: CheckedContinuation<Void, any Error>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private let failAppend: Int?
  private let appendError: any Error
  private let mediaID: String
  private let emitsProgress: Bool
  private var initializeErrors: [any Error]
  private var lastProgress: (@Sendable (Int) -> Void)?

  init(
    states: [ProcessingState], blockAppend: Int? = nil, failAppend: Int? = nil,
    appendError: any Error = URLError(.badServerResponse), mediaID: String = "media-7",
    emitsProgress: Bool = false, initializeErrors: [any Error] = []
  ) {
    self.initializeErrors = initializeErrors
    self.states = states
    self.blockAppend = blockAppend
    self.failAppend = failAppend
    self.appendError = appendError
    self.mediaID = mediaID
    self.emitsProgress = emitsProgress
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    throws -> String
  {
    calls.append(.initialize(totalBytes))
    if !initializeErrors.isEmpty { throw initializeErrors.removeFirst() }
    return mediaID
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    let size = (try FileManager.default.attributesOfItem(atPath: segment.path)[.size] as? Int) ?? -1
    calls.append(.append(segmentIndex, size))
    lastProgress = progress
    if emitsProgress {
      for bytes in [size / 2, 0, size / 2, size + 100] { progress?(bytes) }
    }
    for arrival in arrivals { arrival.resume() }
    arrivals.removeAll()
    if segmentIndex == failAppend { throw appendError }
    if segmentIndex == blockAppend {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { blocked = $0 }
      } onCancel: {
        Task { await self.cancelBlocked() }
      }
    }
  }
  func replayProgress(_ bytes: Int) { lastProgress?(bytes) }
  private func cancelBlocked() {
    blocked?.resume(throwing: CancellationError())
    blocked = nil
  }
  func waitForAppend(_ index: Int) async {
    while !calls.contains(where: { if case .append(index, _) = $0 { true } else { false } }) {
      await withCheckedContinuation { arrivals.append($0) }
    }
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    calls.append(.finalize)
    md5 = originalMD5
    return states.isEmpty ? .succeeded : states.removeFirst()
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState {
    calls.append(.status)
    return states.isEmpty ? .succeeded : states.removeFirst()
  }
}

struct UploadTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  private func file(bytes: Int) throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("source.bin")
    try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: url)
    return (root, url)
  }

  @Test func transferAcknowledgementAndProcessingRemainSeparate() async throws {
    let (root, source) = try file(bytes: 10)
    defer { try? FileManager.default.removeItem(at: root) }
    let values = Mutex<[UploadProgress]>([])
    let beforeWait = Mutex<[UploadProgress?]>([])
    let clock = VirtualClock(beforeSleep: {
      beforeWait.withLock { $0.append(values.withLock { $0.last }) }
    })
    let commands = ScriptedUpload(
      states: [
        .pending(checkAfterSeconds: 1),
        .inProgress(checkAfterSeconds: 1, progressPercent: 50),
        .inProgress(checkAfterSeconds: 1, progressPercent: 100), .succeeded,
      ], emitsProgress: true)
    _ = try await MediaUploader(
      commands: commands, policy: ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"), clock: clock,
      recovery: .confirmedResultsWithPolling
    ).upload(
      UploadRequest(
        owner: owner, purpose: .post, file: source, mediaType: "video/mp4", category: "tweet_video"),
      progress: { value in values.withLock { $0.append(value) } })
    let transfer = values.withLock { $0.filter { $0.stage == .appending } }
    #expect(transfer.map(\.transferredBytes) == [5, 10, 10])
    #expect(transfer.map(\.confirmedBytes) == [0, 0, 10])
    #expect(
      beforeWait.withLock { $0.map { $0?.stage } } == [.processing, .processing, .processing])
    #expect(beforeWait.withLock { $0.map { $0?.processingPercent } } == [nil, 50, 100])
    #expect(await commands.calls.filter { $0 == .status }.count == 3)
    let count = values.withLock { $0.count }
    await commands.replayProgress(999)
    #expect(values.withLock { $0.count } == count)
  }

  @Test(.timeLimit(.minutes(1))) func cancelledAppendIgnoresLateBytesAndDoesNotConfirmThem()
    async throws
  {
    let (root, source) = try file(bytes: 10)
    defer { try? FileManager.default.removeItem(at: root) }
    let commands = ScriptedUpload(states: [], blockAppend: 0, emitsProgress: true)
    let values = Mutex<[UploadProgress]>([])
    let upload = Task {
      try await MediaUploader(
        commands: commands, policy: ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("scratch")
      )
      .upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "video/mp4",
          category: "tweet_video"),
        progress: { value in values.withLock { $0.append(value) } })
    }
    await commands.waitForAppend(0)
    upload.cancel()
    await #expect(throws: CancellationError.self) { try await upload.value }
    let count = values.withLock { $0.count }
    await commands.replayProgress(100)
    #expect(values.withLock { $0.count } == count)
    #expect(values.withLock { $0.allSatisfy { $0.confirmedBytes == 0 } })
    #expect(!(await commands.calls.contains(.finalize)))
  }

  @Test func test_MEDIA_07_segmentsStayBoundedOrderedAndAreReleased() async throws {
    let (root, source) = try file(bytes: 10 * 1024 + 7)
    defer { try? FileManager.default.removeItem(at: root) }
    let commands = ScriptedUpload(states: [])
    let scratch = root.appendingPathComponent("scratch")
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(), scratch: scratch,
      clock: VirtualClock())
    let result = try await uploader.upload(
      UploadRequest(
        owner: owner, purpose: .post, file: source, mediaType: "video/mp4",
        category: "tweet_video", segmentBytes: 4 * 1024))
    #expect(
      await commands.calls == [
        .initialize(10 * 1024 + 7), .append(0, 4096), .append(1, 4096), .append(2, 2055), .finalize,
      ])
    #expect(result.byteCount == 10 * 1024 + 7 && result.mediaID == "media-7")
    // FINALIZE names the whole source's MD5, as X's web client sends it.
    let bytes = try Data(contentsOf: source)
    #expect(
      await commands.md5
        == Insecure.MD5.hash(data: bytes).lowercaseHex)
    #expect(
      !FileManager.default.fileExists(
        atPath: scratch.appendingPathComponent(result.task.uuidString).path))

    // Cancelling during a segment stops before FINALIZE, is not a failure, and cleans up.
    let blocking = ScriptedUpload(states: [], blockAppend: 1)
    let task = UUID()
    let cancelled = Task {
      try await MediaUploader(
        commands: blocking, policy: try ProcessingWaitPolicy(), scratch: scratch,
        clock: VirtualClock()
      ).upload(
        UploadRequest(
          task: task, owner: owner, purpose: .post, file: source, mediaType: "video/mp4",
          category: "tweet_video", segmentBytes: 4 * 1024))
    }
    await blocking.waitForAppend(1)
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    #expect(!(await blocking.calls.contains(.finalize)))
    #expect(
      !FileManager.default.fileExists(atPath: scratch.appendingPathComponent(task.uuidString).path))
  }

  @Test func test_MEDIA_08_processingWaitsAreBoundedUnderAnAbsoluteDeadline() async throws {
    let policy = try ProcessingWaitPolicy(deadline: .seconds(100))
    #expect(policy.wait(hint: 0) == .seconds(3))
    #expect(policy.wait(hint: nil) == .seconds(3))
    #expect(policy.wait(hint: 10) == .seconds(10))
    #expect(policy.wait(hint: 100_000) == .seconds(60))
    let (root, source) = try file(bytes: 10)
    defer { try? FileManager.default.removeItem(at: root) }
    let clock = VirtualClock()
    let commands = ScriptedUpload(
      states: Array(repeating: .inProgress(checkAfterSeconds: 60), count: 5))
    let uploader = MediaUploader(
      commands: commands, policy: policy, scratch: root.appendingPathComponent("s"), clock: clock,
      recovery: .candidateConfirmedSteps)
    await #expect(throws: UploadFailure(stage: .processing, reason: .timedOut)) {
      try await uploader.upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
          category: "tweet_image"))
    }
    // 60 s, then only the 40 s left before the deadline, then one last check and stop.
    #expect(await clock.sleeps == [.seconds(60), .seconds(40)])
    #expect(await commands.calls.filter { $0 == .status }.count == 2)

    let quick = ScriptedUpload(states: [.pending(checkAfterSeconds: 0), .succeeded])
    let quickClock = VirtualClock()
    _ = try await MediaUploader(
      commands: quick, policy: policy, scratch: root.appendingPathComponent("q"), clock: quickClock,
      recovery: .candidateConfirmedSteps
    ).upload(
      UploadRequest(
        owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
        category: "tweet_image"))
    #expect(await quickClock.sleeps == [.seconds(3)])
    #expect(throws: SchedulingError.self) {
      try ProcessingWaitPolicy(minimum: .seconds(5), maximum: .seconds(1))
    }
  }

  @Test func test_MEDIA_09_resultsAreStructuredFailuresKeepTheirStageAndCancellationIsSeparate()
    async throws
  {
    let (root, source) = try file(bytes: 5000)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("s")
    let untouched = ScriptedUpload(states: [])
    let uploader = MediaUploader(
      commands: untouched, policy: try ProcessingWaitPolicy(), scratch: scratch,
      clock: VirtualClock())
    await #expect(throws: UploadFailure(stage: .preparing, reason: .invalidRequest)) {
      try await uploader.upload(
        UploadRequest(
          owner: owner, purpose: .message(conversationID: ""), file: source,
          mediaType: "image/jpeg", category: "dm_image"))
    }
    await #expect(throws: UploadFailure(stage: .preparing, reason: .unreadableSource)) {
      try await uploader.upload(
        UploadRequest(
          owner: owner, purpose: .post,
          file: root.appendingPathComponent("gone.jpg"), mediaType: "image/jpeg",
          category: "tweet_image"))
    }
    #expect(await untouched.calls.isEmpty)
    let result = try await uploader.upload(
      UploadRequest(
        owner: owner, purpose: .message(conversationID: "c-1"), file: source,
        mediaType: "image/jpeg", category: "dm_image", segmentBytes: 4096))
    #expect(result.owner == owner && result.purpose == .message(conversationID: "c-1"))
    #expect(result.byteCount == 5000 && result.sha256.count == 64)
    let failing = ScriptedUpload(states: [], failAppend: 1)
    await #expect(throws: UploadFailure(stage: .appending, reason: .rejected)) {
      try await MediaUploader(
        commands: failing, policy: try ProcessingWaitPolicy(), scratch: scratch,
        clock: VirtualClock()
      ).upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
          category: "tweet_image", segmentBytes: 4096))
    }
    let processingFailed = ScriptedUpload(states: [.failed])
    await #expect(throws: UploadFailure(stage: .processing, reason: .processingFailed)) {
      try await MediaUploader(
        commands: processingFailed, policy: try ProcessingWaitPolicy(), scratch: scratch,
        clock: VirtualClock()
      ).upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
          category: "tweet_image"))
    }
  }

  /// The peer closed the handshake (errSSLClosedNoNotify), so no request left the device.
  private static let handshakeClosed = URLError(
    .secureConnectionFailed,
    userInfo: ["_kCFStreamErrorDomainKey": 3, "_kCFStreamErrorCodeKey": -9816])

  @Test func onlyAClosedHandshakeRepeatsTheFirstStepOnce() async throws {
    let (root, source) = try file(bytes: 10)
    defer { try? FileManager.default.removeItem(at: root) }
    func upload(_ commands: ScriptedUpload) async throws {
      _ = try await MediaUploader(
        commands: commands, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("scratch"), clock: VirtualClock()
      ).upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
          category: "tweet_image"))
    }
    let closed = Self.handshakeClosed
    #expect(FailureCategory.isTLSHandshakeClosed(closed))
    let recovers = ScriptedUpload(states: [.succeeded], initializeErrors: [closed])
    try await upload(recovers)
    #expect(await recovers.calls.filter { $0 == .initialize(10) }.count == 2)

    let gone = ScriptedUpload(states: [], initializeErrors: [closed, closed, closed])
    await #expect(throws: UploadFailure(stage: .initializing, reason: .connection(.tlsClosed))) {
      try await upload(gone)
    }
    #expect(await gone.calls == [.initialize(10), .initialize(10)])

    // Offline is a network problem to report, not one to repeat; later steps never repeat.
    let offline = ScriptedUpload(
      states: [], initializeErrors: [URLError(.notConnectedToInternet)])
    await #expect(throws: UploadFailure(stage: .initializing, reason: .connection(.offline))) {
      try await upload(offline)
    }
    #expect(await offline.calls == [.initialize(10)])
    let appending = ScriptedUpload(states: [], failAppend: 0, appendError: closed)
    await #expect(throws: UploadFailure(stage: .appending, reason: .connection(.tlsClosed))) {
      try await upload(appending)
    }
    #expect(await appending.calls.count == 2)
  }

  @Test func anEmptyInitializeMediaIDNeverReachesAppendOrFinalize() async throws {
    let (root, source) = try file(bytes: 10)
    defer { try? FileManager.default.removeItem(at: root) }
    let commands = ScriptedUpload(states: [], mediaID: "")
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"))
    await #expect(throws: UploadFailure(stage: .initializing, reason: .rejected)) {
      try await uploader.upload(
        UploadRequest(
          owner: owner, purpose: .post, file: source, mediaType: "image/jpeg",
          category: "tweet_image"))
    }
    #expect(await commands.calls == [.initialize(10)])
  }
}

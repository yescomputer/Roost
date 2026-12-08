import Foundation
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostMedia

private actor ReceiptManifests: UploadManifestStoring {
  private var rows: [AccountID: [UUID: UploadManifest]] = [:]
  private let failSuccess: Bool
  init(failSuccess: Bool = false) { self.failSuccess = failSuccess }
  func manifest(task: UUID, owner: AccountRef) -> UploadManifest? { rows[owner.id]?[task] }
  func save(_ manifest: UploadManifest) throws {
    if failSuccess && manifest.confirmedProcessingState == .succeeded {
      throw CocoaError(.fileWriteUnknown)
    }
    rows[manifest.owner.id, default: [:]][manifest.task] = manifest
  }
  func remove(task: UUID, owner: AccountRef) { rows[owner.id]?[task] = nil }
  func acknowledge(_ result: UploadResult) {
    if rows[result.owner.id]?[result.task]?.confirms(result) == true {
      rows[result.owner.id]?[result.task] = nil
    }
  }
  func manifests(owner: AccountRef) -> [UploadManifest] {
    Array(rows[owner.id, default: [:]].values)
  }
}

private actor ReceiptCommands: MediaUploadCommands {
  private(set) var calls: [String] = []
  private let failure: UploadStage?
  private let state: ProcessingState
  private let mediaID: String
  init(
    failure: UploadStage? = nil, state: ProcessingState = .succeeded, mediaID: String = "fresh"
  ) {
    self.failure = failure
    self.state = state
    self.mediaID = mediaID
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    calls.append("INIT")
    return mediaID
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    calls.append("APPEND:\(mediaID):\(segmentIndex)")
    if failure == .appending { throw URLError(.networkConnectionLost) }
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) throws -> ProcessingState {
    calls.append("FINALIZE:\(mediaID)")
    if failure == .finalizing { throw URLError(.networkConnectionLost) }
    return state
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState {
    calls.append("STATUS")
    return .succeeded
  }
}

private actor ReceiptClock: RequestClock {
  var elapsed: Duration = .zero
  func now() -> Duration { elapsed }
  func sleep(for duration: Duration) throws {
    try Task.checkCancellation()
    elapsed += duration
  }
}

private enum ReceiptMismatch: CaseIterable, Sendable, Equatable {
  case source, session, purpose, category, mediaType, segmentSize, duration
}

struct UploadReceiptTests {
  @Test func maximumOrdinaryVideoUsesBoundedPartsAndRestoresOnlyConfirmedSuccess() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("synthetic-source.bin")
    #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 512_000_000)
    try handle.close()
    let store = ReceiptManifests()
    let commands = ScriptedUpload(states: [.pending(checkAfterSeconds: 1), .succeeded])
    let scratch = root.appendingPathComponent("segments")
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(), scratch: scratch,
      clock: ReceiptClock(), manifests: store, recovery: .confirmedResultsWithPolling)
    let request = UploadRequest(
      owner: owner, purpose: .post, file: file, mediaType: "video/mp4",
      category: "amplify_video", segmentBytes: 8 * 1024 * 1024,
      durationMilliseconds: 140_000)
    let result = try await uploader.upload(request)
    let saved = try #require(await store.manifest(task: request.task, owner: owner))
    #expect(saved.segmentCount == 62 && saved.length(ofSegment: 61) == 294_912)
    #expect(saved.completedSegments == Set(0..<62) && saved.confirms(result))
    let calls = await commands.calls
    #expect(calls.count == 65 && calls.first == .initialize(512_000_000))
    #expect(Array(calls.suffix(3)) == [.append(61, 294_912), .finalize, .status])
    for call in calls {
      if case .append(_, let bytes) = call { #expect(bytes > 0 && bytes <= 8 * 1024 * 1024) }
    }
    #expect(
      !FileManager.default.fileExists(
        atPath: scratch.appendingPathComponent(request.task.uuidString).path))
    #expect(try await uploader.upload(request) == result)
    #expect(await commands.calls == calls)
    try await uploader.acknowledge(result)
    #expect(await store.manifest(task: request.task, owner: owner) == nil)
  }

  @Test func aLaterVideoPartFailureStopsBeforeFinalizeAndKeepsTheOriginal() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("synthetic-source.bin")
    #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: 4 * 8 * 1024 * 1024 + 17)
    try handle.close()
    let commands = ScriptedUpload(
      states: [], failAppend: 3, appendError: URLError(.networkConnectionLost))
    let scratch = root.appendingPathComponent("segments")
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(), scratch: scratch,
      recovery: .confirmedResultsWithPolling)
    let request = UploadRequest(
      owner: owner, purpose: .post, file: file, mediaType: "video/mp4",
      category: "amplify_video", segmentBytes: 8 * 1024 * 1024, durationMilliseconds: 30_000)
    await #expect(throws: (any Error).self) { try await uploader.upload(request) }
    #expect(
      await commands.calls == [
        .initialize(33_554_449), .append(0, 8_388_608),
        .append(1, 8_388_608), .append(2, 8_388_608), .append(3, 8_388_608),
      ])
    #expect(FileManager.default.fileExists(atPath: file.path))
    #expect(
      !FileManager.default.fileExists(
        atPath: scratch.appendingPathComponent(request.task.uuidString).path))
  }

  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)

  private func source() throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("source.jpg")
    try Data([1, 2, 3, 4, 5]).write(to: file)
    return (root, file)
  }

  private func request(_ file: URL, task: UUID) -> UploadRequest {
    UploadRequest(
      task: task, owner: owner, purpose: .post, file: file, mediaType: "image/jpeg",
      category: "tweet_image", segmentBytes: 3)
  }

  private func uploader(_ commands: ReceiptCommands, _ store: ReceiptManifests, root: URL)
    throws -> MediaUploader
  {
    MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("segments"), manifests: store)
  }

  @Test func processingPollingRetainsSuccessButNeverResumesAPendingReceipt() async throws {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReceiptManifests()
    let task = UUID()
    let commands = ReceiptCommands(state: .pending(checkAfterSeconds: 1))
    func make(_ commands: ReceiptCommands) throws -> MediaUploader {
      MediaUploader(
        commands: commands, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"), clock: ReceiptClock(),
        manifests: store, recovery: .confirmedResultsWithPolling)
    }
    let first = try await make(commands).upload(request(file, task: task))
    #expect(
      await commands.calls == [
        "INIT", "APPEND:fresh:0", "APPEND:fresh:1", "FINALIZE:fresh", "STATUS",
      ])
    #expect(await store.manifest(task: task, owner: owner)?.confirmedProcessingState == .succeeded)
    let reused = ReceiptCommands()
    #expect(try await make(reused).upload(request(file, task: task)) == first)
    #expect(await reused.calls.isEmpty)
    var saved = try #require(await store.manifest(task: task, owner: owner))
    saved.confirmedProcessingState = .pending(checkAfterSeconds: 1)
    try await store.save(saved)
    let fresh = ReceiptCommands(mediaID: "replacement")
    _ = try await make(fresh).upload(request(file, task: task))
    #expect(
      await fresh.calls == [
        "INIT", "APPEND:replacement:0", "APPEND:replacement:1", "FINALIZE:replacement",
      ])
  }

  @Test func successStaysUntilAcknowledgedAndRecreatedSourcePathsStillRecover() async throws {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReceiptManifests()
    let task = UUID()
    let first = try await uploader(ReceiptCommands(), store, root: root).upload(
      request(file, task: task))
    #expect(await store.manifest(task: task, owner: owner)?.confirmedProcessingState == .succeeded)
    let copy = root.appendingPathComponent("recreated.jpg")
    try FileManager.default.copyItem(at: file, to: copy)
    try FileManager.default.removeItem(at: file)
    let commands = ReceiptCommands()
    let resumed = try uploader(commands, store, root: root)
    #expect(try await resumed.upload(request(copy, task: task)) == first)
    #expect(await commands.calls.isEmpty)
    try await resumed.acknowledge(first)
    #expect(await store.manifest(task: task, owner: owner) == nil)
  }

  @Test(arguments: [UploadStage.appending, .finalizing])
  func unconfirmedStepsStartANewMediaResourceWithoutReplayingTheOldOne(stage: UploadStage)
    async throws
  {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReceiptManifests()
    let task = UUID()
    await #expect(throws: UploadFailure(stage: stage, reason: .rejected)) {
      try await uploader(ReceiptCommands(failure: stage, mediaID: "old"), store, root: root)
        .upload(request(file, task: task))
    }
    let commands = ReceiptCommands()
    _ = try await uploader(commands, store, root: root).upload(request(file, task: task))
    #expect(
      await commands.calls == ["INIT", "APPEND:fresh:0", "APPEND:fresh:1", "FINALIZE:fresh"])
  }

  @Test(arguments: [false, true])
  func legacyOrPendingFinalizationDoesNotActivateStatus(pending: Bool) async throws {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReceiptManifests()
    let task = UUID()
    _ = try await uploader(ReceiptCommands(mediaID: "old"), store, root: root).upload(
      request(file, task: task))
    var saved = try #require(await store.manifest(task: task, owner: owner))
    saved.confirmedProcessingState = pending ? .pending(checkAfterSeconds: 3) : nil
    try await store.save(saved)
    let commands = ReceiptCommands()
    _ = try await uploader(commands, store, root: root).upload(request(file, task: task))
    #expect(await commands.calls.first == "INIT")
    #expect(!(await commands.calls.contains("STATUS")))
    #expect(!(await commands.calls.contains("FINALIZE:old")))
  }

  @Test func pendingResponseStopsWithoutStatusAndSuccessMustBeDurablySaved() async throws {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let pending = ReceiptCommands(state: .pending(checkAfterSeconds: 0))
    await #expect(throws: UploadFailure(stage: .processing, reason: .processingUnavailable)) {
      try await uploader(pending, ReceiptManifests(), root: root).upload(
        request(file, task: UUID()))
    }
    #expect(!(await pending.calls.contains("STATUS")))
    let success = ReceiptCommands()
    let store = ReceiptManifests(failSuccess: true)
    let task = UUID()
    await #expect(throws: UploadFailure(stage: .finalizing, reason: .localStorage)) {
      try await uploader(success, store, root: root).upload(request(file, task: task))
    }
    #expect(await store.manifest(task: task, owner: owner)?.confirmedProcessingState == nil)
  }

  @Test(arguments: ReceiptMismatch.allCases)
  fileprivate func aReceiptIsNeverReusedAcrossDifferentInputs(mismatch: ReceiptMismatch)
    async throws
  {
    let (root, file) = try source()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ReceiptManifests()
    let task = UUID()
    _ = try await uploader(ReceiptCommands(mediaID: "old"), store, root: root).upload(
      request(file, task: task))
    if mismatch == .source { try Data([5, 4, 3, 2, 1]).write(to: file) }
    let changed = UploadRequest(
      task: task,
      owner: mismatch == .session ? AccountRef(id: owner.id, sessionGeneration: 2) : owner,
      purpose: mismatch == .purpose ? .message(conversationID: "synthetic") : .post,
      file: file, mediaType: mismatch == .mediaType ? "image/png" : "image/jpeg",
      category: mismatch == .category ? "other" : "tweet_image",
      segmentBytes: mismatch == .segmentSize ? 4 : 3,
      durationMilliseconds: mismatch == .duration ? 1000 : nil)
    let commands = ReceiptCommands()
    let result = try await uploader(commands, store, root: root).upload(changed)
    #expect(result.mediaID == "fresh")
    #expect(await commands.calls.first == "INIT")
    #expect(!(await commands.calls.contains("STATUS")))
  }
}

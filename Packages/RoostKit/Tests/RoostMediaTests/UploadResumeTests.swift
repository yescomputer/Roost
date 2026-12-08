import CryptoKit
import Foundation
import RoostIdentity
import Synchronization
import Testing

@testable import RoostMedia
@testable import RoostNetworking

/// Durable records in memory, keyed by account and task like the SwiftData store. A save can be
/// made to fail after a number of successful saves.
private actor MemoryManifests: UploadManifestStoring {
  private struct Key: Hashable {
    let account: AccountID
    let task: UUID
  }
  private var rows: [Key: UploadManifest] = [:]
  private var savesBeforeFailure: Int?
  private let failRemovals: Bool
  init(savesBeforeFailure: Int? = nil, failRemovals: Bool = false) {
    self.savesBeforeFailure = savesBeforeFailure
    self.failRemovals = failRemovals
  }

  func manifest(task: UUID, owner: AccountRef) -> UploadManifest? {
    rows[Key(account: owner.id, task: task)]
  }
  func save(_ manifest: UploadManifest) throws {
    if let remaining = savesBeforeFailure {
      guard remaining > 0 else { throw CocoaError(.fileWriteUnknown) }
      savesBeforeFailure = remaining - 1
    }
    rows[Key(account: manifest.owner.id, task: manifest.task)] = manifest
  }
  func remove(task: UUID, owner: AccountRef) throws {
    if failRemovals { throw CocoaError(.fileWriteUnknown) }
    rows[Key(account: owner.id, task: task)] = nil
  }
  func acknowledge(_ result: UploadResult) throws {
    guard rows[Key(account: result.owner.id, task: result.task)]?.confirms(result) == true else {
      return
    }
    try remove(task: result.task, owner: result.owner)
  }
  func manifests(owner: AccountRef) -> [UploadManifest] {
    rows.values.filter { $0.owner.id == owner.id }.sorted { $0.createdAt < $1.createdAt }
  }
}

/// Lets cancellation land during the store suspension immediately before the first command.
private actor SuspendedUploadManifests: UploadManifestStoring {
  private var read: CheckedContinuation<UploadManifest?, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func manifest(task: UUID, owner: AccountRef) async -> UploadManifest? {
    await withCheckedContinuation { reply in
      read = reply
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }
  func save(_ manifest: UploadManifest) {}
  func remove(task: UUID, owner: AccountRef) {}
  func manifests(owner: AccountRef) -> [UploadManifest] { [] }
  func acknowledge(_ result: UploadResult) {}
  func waitForRead() async {
    while read == nil {
      await withCheckedContinuation { arrivals.append($0) }
    }
  }
  func releaseRead() {
    read?.resume(returning: nil)
    read = nil
  }
}

private final class ProgressLog: Sendable {
  private let storage = Mutex<[UploadProgress]>([])
  func record(_ progress: UploadProgress) { storage.withLock { $0.append(progress) } }
  var values: [UploadProgress] { storage.withLock { $0 } }
}

struct UploadResumeTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let size = 10 * 1024 + 7

  private func file(bytes: Int) throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("source.bin")
    try Data((0..<bytes).map { UInt8($0 % 251) }).write(to: url)
    return (root, url)
  }

  private func request(_ task: UUID, _ source: URL, owner: AccountRef? = nil) -> UploadRequest {
    UploadRequest(
      task: task, owner: owner ?? self.owner, purpose: .post, file: source,
      mediaType: "video/mp4", category: "tweet_video", segmentBytes: 4096)
  }

  private func uploader(
    _ commands: ScriptedUpload, _ store: MemoryManifests, scratch: URL,
    policy: ProcessingWaitPolicy? = nil
  ) throws -> MediaUploader {
    MediaUploader(
      commands: commands, policy: try policy ?? ProcessingWaitPolicy(), scratch: scratch,
      clock: VirtualClock(), manifests: store, recovery: .candidateConfirmedSteps)
  }

  @Test func test_MEDIA_07_anInterruptedUploadResumesFromItsConfirmedSegments() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()
    let task = UUID()
    // The second APPEND fails: INIT and the first segment are confirmed and saved.
    let first = ScriptedUpload(states: [], failAppend: 1)
    await #expect(throws: UploadFailure(stage: .appending, reason: .rejected)) {
      try await uploader(first, store, scratch: scratch).upload(request(task, source))
    }
    let saved = try #require(await store.manifest(task: task, owner: owner))
    #expect(saved.mediaID == "media-7" && saved.completedSegments == [0] && !saved.finalized)
    #expect(saved.segmentCount == 3 && saved.confirmedBytes == 4096)
    #expect(
      !FileManager.default.fileExists(atPath: scratch.appendingPathComponent(task.uuidString).path))

    // A later upload of the same task continues: no second INIT and no resent first segment.
    let second = ScriptedUpload(states: [])
    let log = ProgressLog()
    let result = try await uploader(second, store, scratch: scratch).upload(
      request(task, source), progress: { log.record($0) })
    #expect(await second.calls == [.append(1, 4096), .append(2, 2055), .finalize])
    #expect(result.mediaID == "media-7" && result.byteCount == size)
    let expected = SHA256.hash(data: try Data(contentsOf: source)).lowercaseHex
    #expect(result.sha256 == expected)
    // Progress starts from the confirmed bytes and never moves backwards.
    #expect(
      log.values.first
        == UploadProgress(
          stage: .appending, transferredBytes: 4096, confirmedBytes: 4096, totalBytes: size))
    #expect(log.values.map(\.transferredBytes) == log.values.map(\.transferredBytes).sorted())
    // A finished upload leaves no record behind.
    #expect(await store.manifest(task: task, owner: owner) == nil)
  }

  @Test func aConfirmedFinalizeResumesWithStatusInsteadOfFinalizingAgain() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()
    let task = UUID()
    // Processing outlasts the deadline after FINALIZE returned.
    let first = ScriptedUpload(
      states: Array(repeating: .inProgress(checkAfterSeconds: 60), count: 4))
    await #expect(throws: UploadFailure(stage: .processing, reason: .timedOut)) {
      try await uploader(
        first, store, scratch: scratch, policy: try ProcessingWaitPolicy(deadline: .seconds(100))
      ).upload(request(task, source))
    }
    let saved = try #require(await store.manifest(task: task, owner: owner))
    #expect(saved.finalized && saved.completedSegments == [0, 1, 2] && saved.stage == .processing)
    let second = ScriptedUpload(states: [.succeeded])
    let result = try await uploader(second, store, scratch: scratch).upload(request(task, source))
    #expect(await second.calls == [.status])
    #expect(result.mediaID == "media-7")
  }

  @Test func aRecordNeverContinuesAnotherSessionOrAChangedSource() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()
    let task = UUID()
    await #expect(throws: UploadFailure.self) {
      try await uploader(ScriptedUpload(states: [], failAppend: 1), store, scratch: scratch)
        .upload(request(task, source))
    }
    // After signing in again, the earlier session's media ID is not reused.
    let later = AccountRef(id: owner.id, sessionGeneration: 2)
    let fresh = ScriptedUpload(states: [], failAppend: 1)
    await #expect(throws: UploadFailure.self) {
      try await uploader(fresh, store, scratch: scratch).upload(request(task, source, owner: later))
    }
    #expect(await fresh.calls.first == .initialize(size))
    #expect(await store.manifest(task: task, owner: later)?.owner == later)

    // The same size but different bytes starts over rather than mixing two files.
    var bytes = try Data(contentsOf: source)
    bytes[0] ^= 0xff
    try bytes.write(to: source)
    let changed = ScriptedUpload(states: [])
    _ = try await uploader(changed, store, scratch: scratch).upload(
      request(task, source, owner: later))
    #expect(
      await changed.calls == [
        .initialize(size), .append(0, 4096), .append(1, 4096), .append(2, 2055), .finalize,
      ])
  }

  @Test func onlyRecordsThatCanResumeAreKept() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()

    // Cancelling keeps the record: an expired background task can be started again.
    let cancelledTask = UUID()
    let blocking = ScriptedUpload(states: [], blockAppend: 1)
    let running = Task {
      try await uploader(blocking, store, scratch: scratch).upload(request(cancelledTask, source))
    }
    await blocking.waitForAppend(1)
    running.cancel()
    await #expect(throws: CancellationError.self) { try await running.value }
    #expect(await store.manifest(task: cancelledTask, owner: owner)?.completedSegments == [0])

    // The server failing the media, or the source going away, ends the record.
    let failedTask = UUID()
    await #expect(throws: UploadFailure(stage: .processing, reason: .processingFailed)) {
      try await uploader(ScriptedUpload(states: [.failed]), store, scratch: scratch)
        .upload(request(failedTask, source))
    }
    #expect(await store.manifest(task: failedTask, owner: owner) == nil)
    try FileManager.default.removeItem(at: source)
    await #expect(throws: UploadFailure(stage: .preparing, reason: .unreadableSource)) {
      try await uploader(ScriptedUpload(states: []), store, scratch: scratch)
        .upload(request(cancelledTask, source))
    }
    #expect(await store.manifests(owner: owner).isEmpty)
  }

  private func response(status: Int?, failure: TransportFailure? = nil) -> ErrorEnvelope {
    ErrorEnvelope(
      transportStatus: status, transportFailure: failure, serviceErrors: [], decodeIssues: [],
      authMode: .anonymous, credentialRevision: nil, partialData: false)
  }

  @Test func test_MEDIA_07_aRefusedMediaIDStartsOverWhileTransientFailuresResume() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()
    let task = UUID()
    // Being offline, a server error and a rate limit keep the record: each later attempt
    // continues with the same media ID.
    let transient: [any Error] = [
      RequestFailure.envelope(response(status: nil, failure: .offline)),
      RequestFailure.envelope(response(status: 503)),
      RequestFailure.envelope(response(status: 429)),
    ]
    for (attempt, error) in transient.enumerated() {
      let commands = ScriptedUpload(states: [], failAppend: 1, appendError: error)
      await #expect(throws: UploadFailure(stage: .appending, reason: .rejected)) {
        try await uploader(commands, store, scratch: scratch).upload(request(task, source))
      }
      #expect(await commands.calls.first == (attempt == 0 ? .initialize(size) : .append(1, 4096)))
      #expect(await store.manifest(task: task, owner: owner)?.completedSegments == [0])
    }
    // X refusing a step for the saved media ID ends the record instead of retrying it forever.
    let refused = ScriptedUpload(
      states: [], failAppend: 1, appendError: RequestFailure.envelope(response(status: 400)))
    await #expect(throws: UploadFailure(stage: .appending, reason: .rejected)) {
      try await uploader(refused, store, scratch: scratch).upload(request(task, source))
    }
    #expect(await refused.calls == [.append(1, 4096)])
    #expect(await store.manifest(task: task, owner: owner) == nil)
    // The next attempt starts again from INIT.
    let again = ScriptedUpload(states: [])
    _ = try await uploader(again, store, scratch: scratch).upload(request(task, source))
    #expect(await again.calls.first == .initialize(size))

    #expect(MediaUploader.refuses(response(status: 404)))
    #expect(MediaUploader.refuses(response(status: 403)))
    for status in [401, 408, 429, 500, 200] {
      #expect(!MediaUploader.refuses(response(status: status)))
    }
    #expect(!MediaUploader.refuses(response(status: 400, failure: .connection)))
  }

  @Test func aStepThatCannotBeSavedStopsTheUploadAtThatStage() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    // The first save (the new record) succeeds; saving the confirmed INIT fails.
    let commands = ScriptedUpload(states: [])
    await #expect(throws: UploadFailure(stage: .initializing, reason: .localStorage)) {
      try await uploader(commands, MemoryManifests(savesBeforeFailure: 1), scratch: scratch)
        .upload(request(UUID(), source))
    }
    #expect(await commands.calls == [.initialize(size)])
    // No record can be created at all: nothing is sent.
    let untouched = ScriptedUpload(states: [])
    await #expect(throws: UploadFailure(stage: .preparing, reason: .localStorage)) {
      try await uploader(untouched, MemoryManifests(savesBeforeFailure: 0), scratch: scratch)
        .upload(request(UUID(), source))
    }
    #expect(await untouched.calls.isEmpty)
  }

  @Test func aDiscardedUploadForgetsItsRecord() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests()
    let task = UUID()
    let uploader = try uploader(
      ScriptedUpload(states: [], failAppend: 2), store, scratch: scratch)
    await #expect(throws: UploadFailure.self) { try await uploader.upload(request(task, source)) }
    #expect(await store.manifests(owner: owner).map(\.task) == [task])
    try await uploader.discard(task: task, owner: owner)
    #expect(await store.manifests(owner: owner).isEmpty)
  }

  @Test func manifestsDescribeTheirSegments() {
    let manifest = UploadManifest(
      task: UUID(), owner: owner, purpose: .post, mediaType: "video/mp4", category: "tweet_video",
      segmentBytes: 4096, totalBytes: size, sourceSHA256: "abc", mediaID: "m",
      completedSegments: [0, 2], createdAt: Date(timeIntervalSince1970: 0))
    #expect(manifest.segmentCount == 3)
    #expect(manifest.length(ofSegment: 2) == 2055 && manifest.length(ofSegment: 3) == 0)
    #expect(manifest.confirmedBytes == 4096 + 2055)
    // A record that claims FINALIZE with a segment missing is not trusted.
    var inconsistent = manifest
    inconsistent.finalized = true
    let request = UploadRequest(
      task: manifest.task, owner: owner, purpose: .post, file: URL(filePath: "/tmp/x"),
      mediaType: "video/mp4", category: "tweet_video", segmentBytes: 4096)
    #expect(manifest.continues(request, totalBytes: size, sourceSHA256: "abc"))
    #expect(!inconsistent.continues(request, totalBytes: size, sourceSHA256: "abc"))
    #expect(!manifest.continues(request, totalBytes: size, sourceSHA256: "abd"))
  }

  @Test func aConfirmedPhotoSuccessResumesWithoutStatusWhenCleanupWasInterrupted() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests(failRemovals: true)
    let task = UUID()
    let first = ScriptedUpload(states: [.succeeded])
    let result = try await uploader(first, store, scratch: scratch).upload(request(task, source))
    let saved = try #require(await store.manifest(task: task, owner: owner))
    #expect(saved.finalized && saved.confirmedProcessingState == .succeeded)
    // Reload through Codable, as a process restart does, before the next attempt.
    let restored = try JSONDecoder().decode(
      UploadManifest.self, from: JSONEncoder().encode(saved))
    try await store.save(restored)
    let resumed = ScriptedUpload(states: [])
    let recovered = try await uploader(resumed, store, scratch: scratch).upload(
      request(task, source))
    #expect(recovered == result)
    #expect(await resumed.calls.isEmpty)
  }

  @Test func aSuccessLearnedFromStatusIsSavedBeforeRemovingTheRecord() async throws {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let scratch = root.appendingPathComponent("scratch")
    let store = MemoryManifests(failRemovals: true)
    let task = UUID()
    let first = ScriptedUpload(states: [.pending(checkAfterSeconds: 3), .succeeded])
    _ = try await uploader(first, store, scratch: scratch).upload(request(task, source))
    #expect(await first.calls.last == .status)
    #expect(await store.manifest(task: task, owner: owner)?.confirmedProcessingState == .succeeded)
    let resumed = ScriptedUpload(states: [])
    _ = try await uploader(resumed, store, scratch: scratch).upload(request(task, source))
    #expect(await resumed.calls.isEmpty)
  }

  @Test func aLegacyFinalizeRecordDoesNotInventASuccess() throws {
    let manifest = UploadManifest(
      task: UUID(), owner: owner, purpose: .post, mediaType: "image/jpeg", category: "tweet_image",
      segmentBytes: 4096, totalBytes: size, sourceSHA256: "abc", mediaID: "m",
      completedSegments: [0, 1, 2], finalized: true, confirmedProcessingState: .succeeded,
      createdAt: Date(timeIntervalSince1970: 0))
    let data = try JSONEncoder().encode(manifest)
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object.removeValue(forKey: "confirmedProcessingState")
    let legacy = try JSONDecoder().decode(
      UploadManifest.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(legacy.finalized && legacy.confirmedProcessingState == nil)
    let request = UploadRequest(
      task: manifest.task, owner: owner, purpose: .post, file: URL(filePath: "/tmp/x"),
      mediaType: "image/jpeg", category: "tweet_image", segmentBytes: 4096)
    #expect(legacy.continues(request, totalBytes: size, sourceSHA256: "abc"))
    var inconsistent = manifest
    inconsistent.finalized = false
    #expect(!inconsistent.continues(request, totalBytes: size, sourceSHA256: "abc"))
  }

  @Test func segmentArithmeticRejectsInvalidLengthsAndDoesNotOverflow() {
    func manifest(total: Int, segment: Int) -> UploadManifest {
      UploadManifest(
        task: UUID(), owner: owner, purpose: .post, mediaType: "image/jpeg",
        category: "tweet_image",
        segmentBytes: segment, totalBytes: total, sourceSHA256: "abc",
        createdAt: Date(timeIntervalSince1970: 0))
    }
    let maximum = manifest(total: Int.max, segment: 4096)
    #expect(maximum.segmentCount == Int.max / 4096 + 1)
    #expect(maximum.length(ofSegment: maximum.segmentCount - 1) == Int.max % 4096)
    #expect(manifest(total: Int.max, segment: Int.max).segmentCount == 1)
    for invalid in [
      manifest(total: 0, segment: 1), manifest(total: -1, segment: 1),
      manifest(total: 10, segment: 0), manifest(total: 10, segment: -1),
    ] {
      #expect(invalid.segmentCount == 0 && invalid.length(ofSegment: 0) == 0)
    }
  }

  @Test(.timeLimit(.minutes(1))) func cancellationDuringManifestRestoreStopsBeforeInitialize()
    async throws
  {
    let (root, source) = try file(bytes: size)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = SuspendedUploadManifests()
    let commands = ScriptedUpload(states: [])
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"), manifests: store)
    let running = Task { try await uploader.upload(request(UUID(), source)) }
    await store.waitForRead()
    running.cancel()
    await store.releaseRead()
    await #expect(throws: CancellationError.self) { try await running.value }
    #expect(await commands.calls.isEmpty)
  }
}

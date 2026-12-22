import CryptoKit
public import Foundation
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import Synchronization

extension PostUploadAvailability {
  public func category(_ attachment: DraftAttachment, _ purpose: UploadPurpose) -> String? {
    guard purpose == .post else { return nil }
    switch attachment.contentType {
    case "image/png", "image/jpeg", "image/heic", "image/heif": return "tweet_image"
    case "image/gif": return gif ? "tweet_gif" : nil
    case "video/mp4", "video/quicktime": return video ? "amplify_video" : nil
    default: return nil
    }
  }
}

public enum UploadStage: String, Sendable, Codable {
  case preparing, initializing, appending, finalizing, processing
}

/// What an uploaded media item is for. A message upload cannot start without its conversation.
public enum UploadPurpose: Sendable, Equatable, Codable {
  case post
  case message(conversationID: String)
}

public struct UploadRequest: Sendable {
  public let task: UUID
  public let owner: AccountRef
  public let purpose: UploadPurpose
  /// A copy in the app's own storage; a picker's temporary URL is not a durable source.
  public let file: URL
  public let mediaType: String
  public let category: String
  public let segmentBytes: Int
  public let durationMilliseconds: Int?
  public init(
    task: UUID = UUID(), owner: AccountRef, purpose: UploadPurpose, file: URL, mediaType: String,
    category: String, segmentBytes: Int = 4 * 1024 * 1024, durationMilliseconds: Int? = nil
  ) {
    self.task = task
    self.owner = owner
    self.purpose = purpose
    self.file = file
    self.mediaType = mediaType
    self.category = category
    self.segmentBytes = segmentBytes
    self.durationMilliseconds = durationMilliseconds
  }
}

/// Facts about the exact prepared file, computed before any upload request. Animated video
/// uses its measured duration and whole-file digest; photos and GIFs need neither on INIT.
public struct MediaUploadSource: Sendable {
  public let totalBytes: Int
  public let mediaType: String
  public let category: String
  public let segmentBytes: Int
  public let originalMD5: String
  public let durationMilliseconds: Int?
  public init(
    totalBytes: Int, mediaType: String, category: String, segmentBytes: Int,
    originalMD5: String, durationMilliseconds: Int? = nil
  ) {
    self.totalBytes = totalBytes
    self.mediaType = mediaType
    self.category = category
    self.segmentBytes = segmentBytes
    self.originalMD5 = originalMD5
    self.durationMilliseconds = durationMilliseconds
  }
}

/// Monotonic upload progress snapshot. `transferredBytes` tracks transient bytes sent in the
/// current attempt (excluding multipart framing overhead) and is never persisted; `confirmedBytes`
/// advances only after the server acknowledges an APPEND chunk and is the sole basis for resume.
/// Reaching 100% during `.processing` never substitutes for an explicit server success state.
public struct UploadProgress: Sendable, Equatable {
  public let stage: UploadStage
  public let transferredBytes: Int
  public let confirmedBytes: Int
  public let totalBytes: Int
  public let processingPercent: Int?
  public init(
    stage: UploadStage, transferredBytes: Int, confirmedBytes: Int, totalBytes: Int,
    processingPercent: Int? = nil
  ) {
    self.stage = stage
    self.transferredBytes = transferredBytes
    self.confirmedBytes = confirmedBytes
    self.totalBytes = totalBytes
    self.processingPercent = processingPercent
  }

  /// Async observers can receive late callbacks. A later stage/ACK must never move backward.
  public func follows(_ previous: Self?) -> Bool {
    guard totalBytes > 0, (0...totalBytes).contains(transferredBytes),
      (0...transferredBytes).contains(confirmedBytes),
      processingPercent.map({ stage == .processing && (0...100).contains($0) }) ?? true
    else { return false }
    guard let previous else { return true }
    guard totalBytes == previous.totalBytes, transferredBytes >= previous.transferredBytes,
      confirmedBytes >= previous.confirmedBytes, order >= previous.order
    else { return false }
    if let percent = processingPercent, let old = previous.processingPercent {
      return percent >= old
    }
    return true
  }
  private var order: Int {
    switch stage {
    case .preparing: 0
    case .initializing: 1
    case .appending: 2
    case .finalizing: 3
    case .processing: 4
    }
  }
}

/// Each callback belongs to one APPEND, and is closed before advancing its durable receipt.
private final class AppendProgress: Sendable {
  private struct State {
    var active = true
    var bytes = 0
  }
  private let state = Mutex(State())
  private let confirmed: Int
  private let length: Int
  private let total: Int
  private let callback: (@Sendable (UploadProgress) -> Void)?
  init(confirmed: Int, length: Int, total: Int, callback: (@Sendable (UploadProgress) -> Void)?) {
    self.confirmed = confirmed
    self.length = length
    self.total = total
    self.callback = callback
  }
  func report(_ bytes: Int) {
    let value = state.withLock { state -> Int? in
      guard state.active else { return nil }
      let next = min(length, max(0, bytes))
      guard next > state.bytes else { return nil }
      state.bytes = next
      return next
    }
    if let value {
      callback?(
        UploadProgress(
          stage: .appending, transferredBytes: confirmed + value,
          confirmedBytes: confirmed, totalBytes: total))
    }
  }
  func finish() { state.withLock { $0.active = false } }
}

public struct UploadResult: Sendable, Equatable {
  public let task: UUID
  public let owner: AccountRef
  public let purpose: UploadPurpose
  public let mediaID: String
  public let byteCount: Int
  public let sha256: String
  public let category: String?

  public init(
    task: UUID, owner: AccountRef, purpose: UploadPurpose, mediaID: String,
    byteCount: Int, sha256: String, category: String? = nil
  ) {
    self.task = task
    self.owner = owner
    self.purpose = purpose
    self.mediaID = mediaID
    self.byteCount = byteCount
    self.sha256 = sha256
    self.category = category
  }
}

/// A failed upload keeps the stage it reached. Cancellation is never an `UploadFailure`.
public struct UploadFailure: Error, Sendable, Equatable {
  public enum Reason: Sendable, Equatable {
    case invalidRequest, unreadableSource, localStorage, rejected, processingFailed, timedOut
    case processingUnavailable
    /// The step got no answer from X: the network category that stopped it.
    case connection(FailureCategory)
  }
  public let stage: UploadStage
  public let reason: Reason
  public init(stage: UploadStage, reason: Reason) {
    self.stage = stage
    self.reason = reason
  }
}

public enum ProcessingState: Sendable, Equatable, Codable {
  case succeeded
  case pending(checkAfterSeconds: Int?, progressPercent: Int? = nil)
  case inProgress(checkAfterSeconds: Int?, progressPercent: Int? = nil)
  case failed
}

/// The X-MEDIA-01 steps for one owner. INIT, APPEND, FINALIZE and STATUS are protocol stages of
/// one resource, not retriable reads; none of them publishes a post.
public protocol MediaUploadCommands: Sendable {
  func initialize(source: MediaUploadSource, owner: AccountRef) async throws -> String
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, source: MediaUploadSource,
    owner: AccountRef, progress: (@Sendable (Int) -> Void)?) async throws
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)?) async throws
  /// `originalMD5` is the whole source's MD5 in lowercase hex, as X's web client sends it.
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState
}

extension MediaUploadCommands {
  public func initialize(source: MediaUploadSource, owner: AccountRef) async throws -> String {
    try await initialize(
      totalBytes: source.totalBytes, mediaType: source.mediaType,
      category: source.category, owner: owner)
  }
  public func append(
    mediaID: String, segmentIndex: Int, segment: URL, source: MediaUploadSource,
    owner: AccountRef, progress: (@Sendable (Int) -> Void)? = nil
  ) async throws {
    try await append(
      mediaID: mediaID, segmentIndex: segmentIndex, segment: segment, owner: owner,
      progress: progress)
  }
}

/// Candidate processing wait: the server hint bounded to 3...60 seconds under an absolute
/// deadline. A wait never sleeps past the deadline; when the next wait would cross it, the
/// poller waits only until the deadline and checks once more, and after that it stops.
public struct ProcessingWaitPolicy: Sendable {
  public let minimum: Duration
  public let maximum: Duration
  public let deadline: Duration
  public init(
    minimum: Duration = .seconds(3), maximum: Duration = .seconds(60),
    deadline: Duration = .seconds(600)
  ) throws(SchedulingError) {
    guard minimum > .zero, maximum >= minimum, deadline > .zero else { throw .invalidPolicy }
    self.minimum = minimum
    self.maximum = maximum
    self.deadline = deadline
  }
  public func wait(hint seconds: Int?) -> Duration {
    let hinted = Duration.seconds(max(0, min(seconds ?? 0, 86_400)))
    return min(maximum, max(minimum, hinted))
  }
}

/// Recovery capability is separate from the polling deadline or a saved record's existence.
public enum UploadRecoveryPolicy: Sendable, Equatable {
  /// Production photos: reuse only a saved success, otherwise start a new media resource. Never
  /// call STATUS. Keep a success until the caller durably stores it and calls `acknowledge`.
  case confirmedResultsOnly
  /// Poll processing during this attempt, but reuse only a saved success after interruption.
  /// An unfinished upload starts a new INIT; no APPEND or FINALIZE is replayed.
  case confirmedResultsWithPolling
  /// Candidate/offline capability: reuse confirmed segments and poll after FINALIZE. The
  /// contract has not established replay safety for an unconfirmed APPEND or FINALIZE.
  case candidateConfirmedSteps
}

public struct MediaUploader: Sendable {
  private let commands: any MediaUploadCommands
  private let policy: ProcessingWaitPolicy
  private let clock: any RequestClock
  private let scratch: URL
  private let manifests: (any UploadManifestStoring)?
  private let recovery: UploadRecoveryPolicy

  /// `scratch` holds one segment file at a time per task and is removed in every terminal state.
  /// With `manifests`, every confirmed step is saved. By default only a complete success may
  /// resume; incomplete attempts start a fresh INIT and no STATUS is sent. Without a store,
  /// there is no durable result to acknowledge or recover.
  public init(
    commands: any MediaUploadCommands, policy: ProcessingWaitPolicy, scratch: URL,
    clock: any RequestClock = MonotonicRequestClock(),
    manifests: (any UploadManifestStoring)? = nil,
    recovery: UploadRecoveryPolicy = .confirmedResultsOnly
  ) {
    self.commands = commands
    self.policy = policy
    self.scratch = scratch
    self.clock = clock
    self.manifests = manifests
    self.recovery = recovery
  }

  /// The source, parameters and exact session must match a saved record before reuse. The
  /// default policy reuses only confirmed success; candidate step recovery requires opt-in.
  public func upload(
    _ request: UploadRequest, progress: (@Sendable (UploadProgress) -> Void)? = nil
  ) async throws -> UploadResult {
    if case .message(let conversation) = request.purpose, conversation.isEmpty {
      throw UploadFailure(stage: .preparing, reason: .invalidRequest)
    }
    guard request.segmentBytes > 0, !request.mediaType.isEmpty, request.file.isFileURL,
      request.durationMilliseconds.map({ $0 > 0 }) ?? true
    else {
      throw UploadFailure(stage: .preparing, reason: .invalidRequest)
    }
    do {
      return try await run(request, progress: progress)
    } catch let failure as UploadFailure {
      // Resuming cannot help once the source is gone or the server failed the media.
      if failure.reason == .unreadableSource || failure.reason == .processingFailed {
        try? await manifests?.remove(task: request.task, owner: request.owner)
      }
      throw failure
    } catch let refused as RefusedMediaID {
      try? await manifests?.remove(task: request.task, owner: request.owner)
      throw refused.failure
    }
  }

  /// Called only after the result has reached durable downstream storage. A stale result
  /// cannot remove a newer upload's receipt, even when the attachment task ID was reused.
  public func acknowledge(_ result: UploadResult) async throws {
    try await manifests?.acknowledge(result)
  }

  /// Forgets a saved upload, for an attachment or draft the user discarded.
  public func discard(task: UUID, owner: AccountRef) async throws {
    try await manifests?.remove(task: task, owner: owner)
  }

  private func run(
    _ request: UploadRequest, progress: (@Sendable (UploadProgress) -> Void)?
  ) async throws -> UploadResult {
    let source: FileHandle
    let totalBytes: Int
    do {
      source = try FileHandle(forReadingFrom: request.file)
      let size = try FileManager.default.attributesOfItem(atPath: request.file.path)[.size]
      guard let size = (size as? NSNumber)?.intValue, size > 0 else {
        try? source.close()
        throw UploadFailure(stage: .preparing, reason: .unreadableSource)
      }
      totalBytes = size
    } catch let failure as UploadFailure { throw failure } catch {
      throw UploadFailure(stage: .preparing, reason: .unreadableSource)
    }
    let directory = scratch.appendingPathComponent(request.task.uuidString, isDirectory: true)
    defer {
      try? source.close()
      try? FileManager.default.removeItem(at: directory)
    }
    let (digest, md5) = try fingerprint(source, chunk: request.segmentBytes)
    let facts = MediaUploadSource(
      totalBytes: totalBytes, mediaType: request.mediaType,
      category: request.category, segmentBytes: request.segmentBytes, originalMD5: md5,
      durationMilliseconds: request.durationMilliseconds)
    var manifest = try await prepare(request, totalBytes: totalBytes, digest: digest)
    if manifest.mediaID == nil {
      progress?(
        UploadProgress(
          stage: .initializing, transferredBytes: 0, confirmedBytes: 0, totalBytes: totalBytes))
      let mediaID = try await initialized(facts, owner: request.owner)
      guard !mediaID.isEmpty else {
        throw UploadFailure(stage: .initializing, reason: .rejected)
      }
      manifest.mediaID = mediaID
      manifest.stage = .appending
      try await journal(&manifest, stage: .initializing)
    }
    guard let mediaID = manifest.mediaID else {
      throw UploadFailure(stage: .initializing, reason: .rejected)
    }
    var sent = manifest.confirmedBytes
    if sent > 0 {
      progress?(
        UploadProgress(
          stage: .appending, transferredBytes: sent, confirmedBytes: sent, totalBytes: totalBytes))
    }
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch { throw UploadFailure(stage: .appending, reason: .localStorage) }
    for index in 0..<manifest.segmentCount where !manifest.completedSegments.contains(index) {
      try Task.checkCancellation()
      let length = manifest.length(ofSegment: index)
      // Only one segment is ever held in memory; it is written out and released before the next.
      let segment: Data
      do {
        try source.seek(toOffset: UInt64(index * request.segmentBytes))
        guard let data = try source.read(upToCount: length), data.count == length else {
          throw UploadFailure(stage: .appending, reason: .unreadableSource)
        }
        segment = data
      } catch let failure as UploadFailure { throw failure } catch {
        throw UploadFailure(stage: .appending, reason: .unreadableSource)
      }
      let part = directory.appendingPathComponent("\(index).part")
      // A disposable scratch segment, rewritten on any retry: no atomic rename needed.
      do { try segment.write(to: part) } catch {
        throw UploadFailure(stage: .appending, reason: .localStorage)
      }
      let transfer = AppendProgress(
        confirmed: sent, length: length, total: totalBytes, callback: progress)
      do {
        try await withTaskCancellationHandler {
          try await step(.appending) {
            try await commands.append(
              mediaID: mediaID, segmentIndex: index, segment: part, source: facts,
              owner: request.owner, progress: { transfer.report($0) })
          }
        } onCancel: {
          transfer.finish()
        }
      } catch {
        transfer.finish()
        throw error
      }
      transfer.finish()
      try? FileManager.default.removeItem(at: part)
      manifest.completedSegments.insert(index)
      try await journal(&manifest, stage: .appending)
      sent += length
      progress?(
        UploadProgress(
          stage: .appending, transferredBytes: sent, confirmedBytes: sent, totalBytes: totalBytes))
    }
    progress?(
      UploadProgress(
        stage: .finalizing, transferredBytes: sent, confirmedBytes: sent, totalBytes: totalBytes))
    let started = await clock.now()
    var state: ProcessingState
    if manifest.finalized {
      switch manifest.confirmedProcessingState {
      case .succeeded?: state = .succeeded
      case .failed?: state = .failed
      default:
        guard recovery != .confirmedResultsOnly else {
          throw UploadFailure(stage: .processing, reason: .processingUnavailable)
        }
        state = try await step(.processing) {
          try await commands.status(mediaID: mediaID, owner: request.owner)
        }
      }
    } else {
      manifest.stage = .finalizing
      state = try await step(.finalizing) {
        try await commands.finalize(mediaID: mediaID, originalMD5: md5, owner: request.owner)
      }
      manifest.finalized = true
      manifest.confirmedProcessingState = state
      manifest.stage = .processing
      try await journal(&manifest, stage: .finalizing)
    }
    while true {
      switch state {
      case .succeeded:
        if manifest.confirmedProcessingState != .succeeded {
          manifest.confirmedProcessingState = .succeeded
          try await journal(&manifest, stage: .processing)
        }
        // Production keeps the receipt until the result reaches the draft. Candidate recovery
        // keeps its previous automatic cleanup behavior; a failed cleanup can still resume.
        if recovery == .candidateConfirmedSteps {
          try? await manifests?.remove(task: request.task, owner: request.owner)
        }
        return UploadResult(
          task: request.task, owner: request.owner, purpose: request.purpose, mediaID: mediaID,
          byteCount: totalBytes, sha256: digest, category: request.category)
      case .failed: throw UploadFailure(stage: .processing, reason: .processingFailed)
      case .pending(let hint, let percent), .inProgress(let hint, let percent):
        progress?(
          UploadProgress(
            stage: .processing, transferredBytes: sent, confirmedBytes: sent,
            totalBytes: totalBytes, processingPercent: percent))
        guard recovery != .confirmedResultsOnly else {
          throw UploadFailure(stage: .processing, reason: .processingUnavailable)
        }
        let remaining = policy.deadline - (await clock.now() - started)
        guard remaining > .zero else { throw UploadFailure(stage: .processing, reason: .timedOut) }
        let wait = policy.wait(hint: hint)
        let final = wait >= remaining
        try await clock.sleep(for: final ? remaining : wait)
        state = try await step(.processing) {
          try await commands.status(mediaID: mediaID, owner: request.owner)
        }
        if final, state != .succeeded, state != .failed {
          throw UploadFailure(stage: .processing, reason: .timedOut)
        }
      }
    }
  }

  /// SHA-256 and MD5 of the whole source, read one bounded chunk at a time; the handle ends at
  /// the start.
  private func fingerprint(_ source: FileHandle, chunk: Int) throws -> (sha256: String, md5: String)
  {
    var hash = SHA256()
    var md5 = Insecure.MD5()
    do {
      try source.seek(toOffset: 0)
      while true {
        try Task.checkCancellation()
        guard let data = try source.read(upToCount: chunk), !data.isEmpty else { break }
        hash.update(data: data)
        md5.update(data: data)
      }
      try source.seek(toOffset: 0)
    } catch is CancellationError { throw CancellationError() } catch {
      throw UploadFailure(stage: .preparing, reason: .unreadableSource)
    }
    return (
      hash.finalize().lowercaseHex,
      md5.finalize().lowercaseHex
    )
  }

  /// The saved record this upload continues, or a new one. A record that cannot continue this
  /// request (another session, source, or parameters) is replaced rather than trusted.
  private func prepare(_ request: UploadRequest, totalBytes: Int, digest: String) async throws
    -> UploadManifest
  {
    let now = Date()
    let fresh = UploadManifest(
      task: request.task, owner: request.owner, purpose: request.purpose,
      mediaType: request.mediaType, category: request.category,
      segmentBytes: request.segmentBytes, totalBytes: totalBytes, sourceSHA256: digest,
      durationMilliseconds: request.durationMilliseconds, createdAt: now)
    guard let manifests else { return fresh }
    do {
      if let saved = try await manifests.manifest(task: request.task, owner: request.owner),
        saved.continues(request, totalBytes: totalBytes, sourceSHA256: digest),
        recovery == .candidateConfirmedSteps || saved.confirmedProcessingState == .succeeded
      {
        return saved
      }
      try await manifests.save(fresh)
    } catch is CancellationError { throw CancellationError() } catch {
      throw UploadFailure(stage: .preparing, reason: .localStorage)
    }
    return fresh
  }

  /// Saves a step the server confirmed. Continuing without the record would break the promise
  /// that an interruption resumes, so a failed save stops the upload at that stage.
  private func journal(_ manifest: inout UploadManifest, stage: UploadStage) async throws {
    guard let manifests else { return }
    manifest.updatedAt = Date()
    do { try await manifests.save(manifest) } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw UploadFailure(stage: stage, reason: .localStorage)
    }
  }

  /// INIT, once more when the peer closed the TLS handshake: the first request then never left
  /// this device, and a media ID nothing refers to has no effect. No later step is repeated.
  private func initialized(_ source: MediaUploadSource, owner: AccountRef) async throws -> String {
    do {
      return try await step(.initializing) {
        try await commands.initialize(source: source, owner: owner)
      }
    } catch let failure as UploadFailure where failure.reason == .connection(.tlsClosed) {
      try await clock.sleep(for: .milliseconds(500))
      return try await step(.initializing) {
        try await commands.initialize(source: source, owner: owner)
      }
    }
  }

  /// Keeps cancellation separate from failures and records the stage an error happened in.
  private func step<Value>(_ stage: UploadStage, _ work: () async throws -> Value) async throws
    -> Value
  {
    do {
      try Task.checkCancellation()
      return try await work()
    } catch is CancellationError {
      throw CancellationError()
    } catch let failure as UploadFailure {
      throw failure
    } catch RequestFailure.cancelled {
      throw CancellationError()
    } catch RequestFailure.envelope(let envelope) where Self.refuses(envelope) {
      // INIT has no media ID yet; only the later steps can have theirs refused.
      guard stage != .initializing else { throw UploadFailure(stage: stage, reason: .rejected) }
      throw RefusedMediaID(failure: UploadFailure(stage: stage, reason: .rejected))
    } catch {
      let category = RequestFailure.category(for: error)
      guard category.isConnection else { throw UploadFailure(stage: stage, reason: .rejected) }
      throw UploadFailure(stage: stage, reason: .connection(category))
    }
  }

  /// A client error response to a step for the media ID. The contract gives no lifetime or
  /// error codes for a media ID, so this relies on HTTP alone: the same request sent again
  /// cannot succeed (RFC 9110, section 15.5). Authentication (401), request timeouts (408) and
  /// rate limits (429) can pass, and transport failures and server errors never refuse.
  static func refuses(_ envelope: ErrorEnvelope) -> Bool {
    guard envelope.transportFailure == nil, let status = envelope.transportStatus else {
      return false
    }
    return (400..<500).contains(status) && ![401, 408, 429].contains(status)
  }
}

/// The server refused a step for the saved media ID. The record is dropped so the next upload
/// of the task starts again from INIT instead of retrying the refused media ID forever.
private struct RefusedMediaID: Error {
  let failure: UploadFailure
}

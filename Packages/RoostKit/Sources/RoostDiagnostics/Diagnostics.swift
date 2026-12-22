public import Foundation
import OSLog
public import RoostIdentity
import Synchronization

public enum DiagnosticCategory: String, Sendable, Codable {
  case persistence, ui, networking
}

/// Only controlled events enter OSLog. No API accepting arbitrary messages or credentials.
public enum DiagnosticEvent: String, Sendable, Codable {
  case metricArchived, metricArchiveFailed, applicationStarted
  case cacheCleaned, cacheCleanupFailed
  case mediaCacheAccessFlushFailed
  case historyRetentionFailed, customTimelineRetentionFailed, pageRetentionFailed
  case mediaRetentionFailed, seenRetentionFailed, draftRetentionFailed, attachmentRetentionFailed
  case pollVoteJournalSynchronizationFailed, listCreationJournalSynchronizationFailed
  case listDeletionJournalSynchronizationFailed, listBannerJournalSynchronizationFailed
  case mutedKeywordJournalSynchronizationFailed, profileEditJournalSynchronizationFailed
  case chatOutboxJournalSynchronizationFailed
  case diagnosticCopyFailed, runtimeEvidenceFailed
  case publicationFailed, threadPublicationFailed
  case publicationCleanupFailed, publicationReceiptReadFailed, uploadReceiptCleanupFailed
  case publicationRestoreFailed, threadRecoveryReadFailed, sessionRestoreFailed
  case sessionRecoveryStarted, sessionRecoverySucceeded, sessionRecoveryFailed
  case requestFailed, requestChallenged, cookieRotationConflict, cookieCommitFailed
  case cacheReadFailed, cacheWriteFailed, cacheOverlayCommitFailed
  case mediaCacheStoreFailed, mediaCacheReadFailed, mediaLayoutLockFailed
  case persistenceCommitFailed, persistenceTransactionFailed
  case chatKeyringFailed, chatSignatureInvalid, chatPINClearFailed
  case videoPlaybackAccessSampled
  case pinnedTimelineLeft, openedPostLeft
}

/// Structured OSLog and signpost recorder restricted to closed-enum events, failure categories,
/// stages and HTTP status buckets. Never accepts arbitrary strings, URLs, account/post IDs,
/// cookies, header values, response bodies or raw error descriptions so logs and exports stay
/// secret-free.
public struct Diagnostics: Sendable {
  private let category: DiagnosticCategory
  private let logger: Logger
  private let buffer: DiagnosticEventBuffer
  private let observe: (@Sendable (DiagnosticObservation) -> Void)?

  public init(
    category: DiagnosticCategory,
    buffer: DiagnosticEventBuffer = .shared,
    observe: (@Sendable (DiagnosticObservation) -> Void)? = nil
  ) {
    self.category = category
    logger = Logger(subsystem: RoostAppIdentity.namespace, category: category.rawValue)
    self.buffer = buffer
    self.observe = observe
  }

  public func record(
    _ event: DiagnosticEvent, cause: FailureCategory? = nil, stage: DiagnosticStage? = nil,
    status: DiagnosticHTTPStatus? = nil, now: Date = Date()
  ) {
    let record = DiagnosticRecord(event: event, cause: cause, stage: stage, status: status)
    buffer.append(record, category: category, date: now)
    observe?(.event(record))
    logger.info("\(record.message, privacy: .public)")
  }

  @MainActor public func beginPlayback(
    _ interval: PlaybackInterval, surface: PlaybackSurface, kind: PlaybackMediaKind
  ) -> PlaybackSpan {
    PlaybackSpan(logger: logger, observe: observe, interval: interval, surface: surface, kind: kind)
  }

  /// Records a sanitized numeric access-log sample (no URLs or media IDs).
  public func recordPlaybackAccess(_ sample: VideoPlaybackAccessSample, now: Date = Date()) {
    let record = DiagnosticRecord(event: .videoPlaybackAccessSampled)
    buffer.append(record, category: category, date: now)
    observe?(.playbackAccess(sample))
    logger.info(
      "event=videoPlaybackAccessSampled surface=\(sample.surface.rawValue, privacy: .public) kind=\(sample.kind.rawValue, privacy: .public) bytes=\(sample.transferredBytes, privacy: .public) stalls=\(sample.stallCount, privacy: .public)"
    )
  }

  /// Unique IDs keep concurrent actors' intervals independent. Every exit closes its interval;
  /// logging never changes the operation's result or the thrown error.
  public func measure<Value>(
    _ interval: DiagnosticInterval, failure: DiagnosticEvent, stage: DiagnosticStage,
    classify: (any Error) -> FailureCategory = FailureCategory.classify,
    operation: () throws -> Value
  ) rethrows -> Value {
    let signposter = OSSignposter(logger: logger)
    let state = signposter.beginInterval(interval.name, id: signposter.makeSignpostID())
    observe?(.intervalBegan(interval))
    defer {
      signposter.endInterval(interval.name, state)
      observe?(.intervalEnded(interval))
    }
    do { return try operation() } catch {
      record(failure, cause: classify(error), stage: stage)
      throw error
    }
  }

  /// Async counterpart of `measure`, closing the signpost interval on every exit.
  package func measureAsync<Value: Sendable>(
    _ interval: DiagnosticInterval, failure: DiagnosticEvent, stage: DiagnosticStage,
    classify: @Sendable (any Error) -> FailureCategory = FailureCategory.classify,
    operation: @Sendable () async throws -> Value
  ) async rethrows -> Value {
    let signposter = OSSignposter(logger: logger)
    let state = signposter.beginInterval(interval.name, id: signposter.makeSignpostID())
    observe?(.intervalBegan(interval))
    defer {
      signposter.endInterval(interval.name, state)
      observe?(.intervalEnded(interval))
    }
    do { return try await operation() } catch {
      record(failure, cause: classify(error), stage: stage)
      throw error
    }
  }
}

/// A main-actor playback session explicitly closes each span on readiness, pause or termination.
@MainActor public final class PlaybackSpan {
  private let signposter: OSSignposter
  private var state: OSSignpostIntervalState?
  private let began = ContinuousClock.now
  private let interval: PlaybackInterval
  private let surface: PlaybackSurface
  private let kind: PlaybackMediaKind
  private let observe: (@Sendable (DiagnosticObservation) -> Void)?
  fileprivate init(
    logger: Logger, observe: (@Sendable (DiagnosticObservation) -> Void)?,
    interval: PlaybackInterval, surface: PlaybackSurface, kind: PlaybackMediaKind
  ) {
    signposter = OSSignposter(logger: logger)
    self.observe = observe
    self.interval = interval
    self.surface = surface
    self.kind = kind
    state = signposter.beginInterval(
      interval.name, id: signposter.makeSignpostID(),
      "\(surface.rawValue, privacy: .public) \(kind.rawValue, privacy: .public)")
  }
  public func end(_ outcome: PlaybackOutcome) {
    guard let state else { return }
    self.state = nil
    signposter.endInterval(interval.name, state, "\(outcome.rawValue, privacy: .public)")
    let elapsed = began.duration(to: .now).components
    observe?(
      .playback(
        PlaybackMeasurement(
          interval: interval, surface: surface, kind: kind,
          outcome: outcome, seconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)))
  }
}

/// One interval per process, from the app starting to the first timeline rows on screen. It is
/// the signpost `FirstTimelineRows` in category `launch`, which Instruments and
/// `XCTOSSignpostMetric` read; nothing else about the content is recorded.
public enum LaunchMilestone {
  private enum Phase {
    case idle
    case running(OSSignpostIntervalState)
    case ended
  }
  private static let signposter = OSSignposter(
    subsystem: RoostAppIdentity.namespace, category: "launch")
  private static let phase = Mutex(Phase.idle)

  public static func start() {
    phase.withLock {
      guard case .idle = $0 else { return }
      $0 = .running(signposter.beginInterval("FirstTimelineRows", id: .exclusive))
    }
  }

  public static func firstTimelineRows() {
    phase.withLock {
      guard case .running(let state) = $0 else { return }
      signposter.endInterval("FirstTimelineRows", state)
      $0 = .ended
    }
  }
}

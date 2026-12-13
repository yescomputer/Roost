import Foundation
public import RoostIdentity

/// Closed metadata: no URLs, IDs, headers, error descriptions or payloads.
public enum DiagnosticStage: String, Sendable, Codable {
  case preflight, transport, responseEffects, decoding, committing
  case preparing, uploading, metadata, publishing, verifying
  case cacheRead, cacheWrite, cacheOverlay, mediaStore, databaseCommit
  /// The step at which a saved session stopped restoring at launch.
  case vaultMissing, vaultCorrupt, vaultVersionMismatch, payloadUnreadable, payloadMismatch
  case authTokenExpired, csrfTokenExpired, signInCookiesMissing, keychainUnavailable
  /// Runtime session recovery reasons and outcomes (value-free).
  case missingCSRF, csrfMismatch, invalidCredentials, expiredToken, unconfirmedUnauthorized
}

public enum DiagnosticHTTPStatus: String, Sendable, Codable {
  case informational, success, redirect, clientError, serverError, other
  public init(_ status: Int) {
    self =
      switch status {
      case 100...199: .informational
      case 200...299: .success
      case 300...399: .redirect
      case 400...499: .clientError
      case 500...599: .serverError
      default: .other
      }
  }
}

public struct DiagnosticRecord: Sendable, Equatable {
  public let event: DiagnosticEvent
  public let cause: FailureCategory?
  public let stage: DiagnosticStage?
  public let status: DiagnosticHTTPStatus?

  public init(
    event: DiagnosticEvent, cause: FailureCategory? = nil, stage: DiagnosticStage? = nil,
    status: DiagnosticHTTPStatus? = nil
  ) {
    self.event = event
    self.cause = cause
    self.stage = stage
    self.status = status
  }

  // Only this vocabulary constructs log text. The reader accepts its exact canonical form.
  var message: String {
    var value = "event=\(event.rawValue)"
    if let cause { value += " cause=\(cause.rawValue)" }
    if let stage { value += " stage=\(stage.rawValue)" }
    if let status { value += " status=\(status.rawValue)" }
    return value
  }

  init?(message: String) {
    let fields = message.components(separatedBy: " ")
    guard (1...4).contains(fields.count), fields[0].hasPrefix("event="),
      let event = DiagnosticEvent(rawValue: String(fields[0].dropFirst(6)))
    else { return nil }
    var cause: FailureCategory?
    var stage: DiagnosticStage?
    var status: DiagnosticHTTPStatus?
    for field in fields.dropFirst() {
      let parts = field.components(separatedBy: "=")
      guard parts.count == 2 else { return nil }
      switch parts[0] {
      case "cause":
        guard cause == nil, let value = FailureCategory(rawValue: parts[1]) else { return nil }
        cause = value
      case "stage":
        guard stage == nil, let value = DiagnosticStage(rawValue: parts[1]) else { return nil }
        stage = value
      case "status":
        guard status == nil, let value = DiagnosticHTTPStatus(rawValue: parts[1]) else {
          return nil
        }
        status = value
      default: return nil
      }
    }
    self.init(event: event, cause: cause, stage: stage, status: status)
    guard self.message == message else { return nil }
  }
}

public enum DiagnosticInterval: String, Sendable {
  case cachePageWrite, cacheOverlayCommit, mediaCacheStore
  var name: StaticString {
    switch self {
    case .cachePageWrite: "CachePageWrite"
    case .cacheOverlayCommit: "CacheOverlayCommit"
    case .mediaCacheStore: "MediaCacheStore"
    }
  }
}

public enum DiagnosticObservation: Sendable, Equatable {
  case event(DiagnosticRecord)
  case intervalBegan(DiagnosticInterval)
  case intervalEnded(DiagnosticInterval)
  case playback(PlaybackMeasurement)
  case playbackAccess(VideoPlaybackAccessSample)
}

/// Sanitized numeric playback transport counters from `AVPlayerItemAccessLogEvent`.
/// Carries no URLs, media IDs, IP addresses, or free-form strings.
public struct VideoPlaybackAccessSample: Sendable, Equatable {
  public let surface: PlaybackSurface
  public let kind: PlaybackMediaKind
  public let transferredBytes: Int64
  public let stallCount: Int
  public let observedBitrate: Double
  public let indicatedBitrate: Double
  public let segmentsDownloadedDuration: Double

  public init(
    surface: PlaybackSurface, kind: PlaybackMediaKind, transferredBytes: Int64, stallCount: Int,
    observedBitrate: Double, indicatedBitrate: Double, segmentsDownloadedDuration: Double
  ) {
    self.surface = surface
    self.kind = kind
    self.transferredBytes = max(0, transferredBytes)
    self.stallCount = max(0, stallCount)
    self.observedBitrate = max(0, observedBitrate)
    self.indicatedBitrate = max(0, indicatedBitrate)
    self.segmentsDownloadedDuration = max(0, segmentsDownloadedDuration)
  }
}

public enum PlaybackInterval: String, Sendable {
  case firstFrame, stall
  var name: StaticString {
    switch self {
    case .firstFrame: "VideoFirstFrameReady"
    case .stall: "VideoStall"
    }
  }
}
public enum PlaybackSurface: String, Sendable { case inline, gallery, space }
public enum PlaybackMediaKind: String, Sendable { case video, animatedGIF, audioStream }
public enum PlaybackOutcome: String, Sendable {
  case ready, resumed, paused, ended, cancelled, failed
}
public struct PlaybackMeasurement: Sendable, Equatable {
  public let interval: PlaybackInterval
  public let surface: PlaybackSurface
  public let kind: PlaybackMediaKind
  public let outcome: PlaybackOutcome
  public let seconds: Double
}

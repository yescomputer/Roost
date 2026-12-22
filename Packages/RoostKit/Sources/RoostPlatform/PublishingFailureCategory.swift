public import Foundation
public import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence

extension PublishStage {
  public nonisolated var diagnosticStage: DiagnosticStage {
    switch self {
    case .preparing: .preparing
    case .uploading: .uploading
    case .metadata: .metadata
    case .publishing: .publishing
    case .verifying: .verifying
    }
  }
}

/// What a failed write provably did, read from the transport and from X's own answer rather
/// than from the error type.
public nonisolated struct PublicationOutcome: Sendable, Equatable {
  /// The request was handed to the transport and the process saw it leave.
  public let dispatched: Bool
  /// A complete write answer carried these service error codes. Empty means no such answer.
  public let refusalCodes: [Int]
  public init(dispatched: Bool, refusalCodes: [Int] = []) {
    self.dispatched = dispatched
    self.refusalCodes = refusalCodes
  }

  /// X's refusal codes, only from an answer that is provably complete: a status, no transport
  /// failure, no partial data, no decode issues, and at least one well-formed code. A response
  /// that also carried a decodable acknowledgement, or an error list with a malformed entry,
  /// is not a refusal but an unknown outcome.
  public static func serviceCodes(_ error: any Error) -> [Int] {
    guard let failure = error as? RequestFailure,
      case .envelope(let envelope) = failure,
      envelope.transportStatus != nil, envelope.transportFailure == nil,
      !envelope.partialData, envelope.decodeIssues.isEmpty, !envelope.serviceErrors.isEmpty
    else { return [] }
    let codes = envelope.serviceErrors.map(\.code)
    guard codes.allSatisfy({ $0 != nil }) else { return [] }
    return codes.compactMap { $0 }
  }

  /// CreateTweet can report a posting limit inside a successful HTTP response.
  /// The limit describes the cause only. It cannot establish whether the post was created.
  public static func isPostingLimit(_ error: any Error) -> Bool {
    guard let failure = error as? RequestFailure, case .envelope(let envelope) = failure,
      envelope.transportFailure == nil, envelope.transportStatus != nil
    else { return false }
    return envelope.serviceErrors.contains { $0.code == 344 }
  }

  /// A response that may still hold a post: it was answered, carried data, or could not be
  /// decoded. Such an attempt stays unknown even when it also lists errors.
  public static func answerMayHoldAPost(_ error: any Error) -> Bool {
    guard let failure = error as? RequestFailure,
      case .envelope(let envelope) = failure
    else { return false }
    return envelope.partialData || !envelope.decodeIssues.isEmpty
      || envelope.serviceErrors.contains { $0.code == nil }
  }
}

/// Retry state and a value-free cause. A publishing failure can still have created a post.
public nonisolated struct PublishFailure: Error, Sendable, Equatable {
  public let stage: PublishStage
  public let draft: Draft
  public let cause: FailureCategory
  /// X's complete refusal codes, kept whenever the write was answered with a service error.
  public let refusalCodes: [Int]
  /// Whether the request provably reached the transport. The interface reads this instead of
  /// guessing from an error category.
  public let dispatched: Bool
  /// The specific attachment that failed during preparation, upload or metadata write, if any.
  public let attachmentID: UUID?

  public init(
    stage: PublishStage, draft: Draft, cause: FailureCategory = .invalidState,
    refusalCodes: [Int] = [], dispatched: Bool = false, attachmentID: UUID? = nil
  ) {
    self.stage = stage
    self.draft = draft
    self.cause = cause
    self.refusalCodes = refusalCodes
    self.dispatched = dispatched
    self.attachmentID = attachmentID
  }

  /// A failure that happened before the write reached the transport: a network problem keeps
  /// its network category, everything else (a material read, a challenge, an answer to some
  /// other request) is simply unavailable.
  public static func classifyBeforeDispatch(_ error: any Error) -> FailureCategory {
    let category = classify(error)
    return switch category {
    case .timeout, .tls, .tlsClosed, .offline, .nameResolution, .connection, .cancelled,
      .superseded,
      .storage, .preparation, .invalidInput:
      category
    default:
      .unavailable
    }
  }

  public static func classify(_ error: any Error) -> FailureCategory {
    if let error = error as? Self { return error.cause }
    if let error = error as? PublishingError {
      return switch error {
      case .unavailable: .unavailable
      case .rejected: .serviceRejection
      }
    }
    if let error = error as? CommunityPostingError {
      return switch error {
      case .unavailable: .unavailable
      case .membershipChanged: .changed
      case .unconfirmed: .unconfirmed
      }
    }
    if let error = error as? UploadFailure {
      return switch error.reason {
      case .invalidRequest: .invalidInput
      case .unreadableSource, .localStorage: .storage
      case .rejected: .serviceRejection
      case .processingFailed: .invalidResponse
      case .timedOut: .timeout
      case .processingUnavailable: .unavailable
      case .connection(let category): category
      }
    }
    if let error = error as? DraftError {
      return switch error {
      case .superseded, .wrongOwner: .superseded
      case .changed: .changed
      case .unsupportedTarget: .unavailable
      case .notFound: .invalidState
      }
    }
    if let error = error as? DraftPublicationError {
      return switch error {
      case .uncertain: .uncertain
      case .unconfirmed: .unconfirmed
      }
    }
    if let error = error as? PhotoPreparationError {
      return switch error {
      case .unreadableImage: .invalidInput
      case .storageFailed: .storage
      }
    }
    if let error = error as? VideoPreparationError {
      return switch error {
      case .unreadableSource, .storageFailed: .storage
      case .sourceTooLarge, .outputTooLarge: .tooLarge
      case .exportFailed: .preparation
      case .invalidPolicy, .unsupportedMedia, .unsupportedDuration, .unsupportedDimensions:
        .invalidInput
      }
    }
    if let error = error as? GIFPreparationError {
      return switch error {
      case .unreadableSource, .storageFailed: .storage
      case .invalidPolicy, .notAnimatedGIF: .invalidInput
      case .resourceLimit: .tooLarge
      }
    }
    return RequestFailure.category(for: error)
  }
}

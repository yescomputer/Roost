import Foundation
public import RoostDomain
public import RoostIdentity
import RoostNetworking

/// Presentation- and application-facing error helpers so upper layers do not import
/// `RoostNetworking`.
public nonisolated enum ApplicationErrors {
  public static func awaitsNetworkPath(_ error: any Error) -> Bool {
    error is URLError && ResponseDecoder.transportFailure(error).awaitsNetworkPath
  }

  public static func category(for error: any Error) -> FailureCategory {
    RequestFailure.category(for: error)
  }

  public static func localRetryAfter(for error: any Error) -> Duration? {
    RequestFailure.localRetryAfter(for: error)
  }

  public static func timelineFailure(of error: any Error) -> TimelineFailure {
    if RequestFailure.localRetryAfter(for: error) != nil { return .localThrottle }
    if case RequestFailure.envelope(let envelope) = error {
      let codes = Set(envelope.serviceErrors.compactMap(\.code))
      if envelope.transportStatus == 429 || codes.contains(88) { return .rateLimited }
      if envelope.transportStatus == 401 || !codes.isDisjoint(with: [32, 64, 89, 215, 326]) {
        return .accountAccess
      }
    }
    if case RequestFailure.missingCSRF = error { return .accountAccess }
    if (error as? AccountServiceError) == .notReady || (error as? SessionError) == .notReady {
      return .accountAccess
    }
    if let material = error as? WebClientMaterialError,
      material == .accountMismatch || material == .sessionExpired
    {
      return .accountAccess
    }
    if error is CancellationError { return .cancelled }
    if case RequestFailure.cancelled = error { return .cancelled }
    if case RequestFailure.superseded = error { return .superseded }
    if case RequestFailure.envelope(let envelope) = error,
      envelope.transportFailure?.awaitsNetworkPath == true
    {
      return .offline
    }
    if error is URLError, ResponseDecoder.transportFailure(error).awaitsNetworkPath {
      return .offline
    }
    if error is OwnershipError || (error as? SessionError) == .superseded { return .superseded }
    if error is TimelineReadError || error is any TimelineUnavailableError { return .unavailable }
    if case RequestFailure.unavailable = error { return .unavailable }
    if (error as? WebClientMaterialError) == .unavailable { return .unavailable }
    if error is ChallengeFailure { return .verification }
    if case RequestFailure.challenged = error { return .verification }
    if error is any TimelineDecodingError || error is DecodingError { return .decoding }
    return .transport
  }
}

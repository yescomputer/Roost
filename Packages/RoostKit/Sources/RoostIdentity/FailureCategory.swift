import Foundation

/// A bounded diagnostic vocabulary. It never retains an error, URL, path, message or userInfo.
public enum FailureCategory: String, Sendable, Codable, Equatable {
  case cancelled, superseded, changed, invalidInput, invalidState, unavailable
  case timeout, tls, offline, nameResolution, connection, invalidResponse, tooLarge
  case storage, decoding, preparation, authentication, challenged, rateLimited, busy
  case responseEffects, commit, serviceRejection, uncertain, unconfirmed, unknown

  public static func classify(_ error: any Error) -> Self {
    if error is CancellationError { return .cancelled }
    if error is OwnershipError { return .superseded }
    if error is DecodingError { return .decoding }
    if let error = error as? URLError {
      return switch error.code {
      case .cancelled: .cancelled
      case .badURL, .unsupportedURL: .invalidInput
      case .timedOut: .timeout
      case .notConnectedToInternet, .dataNotAllowed: .offline
      case .cannotFindHost, .dnsLookupFailed: .nameResolution
      case .secureConnectionFailed, .serverCertificateHasBadDate,
        .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid, .clientCertificateRejected,
        .clientCertificateRequired:
        .tls
      case .badServerResponse, .cannotParseResponse: .invalidResponse
      default: .connection
      }
    }
    let bridged = error as NSError
    if bridged.domain == NSCocoaErrorDomain {
      return bridged.code == CocoaError.userCancelled.rawValue ? .cancelled : .storage
    }
    return .unknown
  }
}

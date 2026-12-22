public import Foundation

/// A bounded diagnostic vocabulary. It never retains an error, URL, path, message or userInfo.
public enum FailureCategory: String, Sendable, Codable, Equatable {
  case cancelled, superseded, changed, invalidInput, invalidState, unavailable
  case timeout, tls, tlsClosed, offline, nameResolution, connection, invalidResponse, tooLarge
  case storage, decoding, preparation, authentication, challenged, rateLimited, busy
  case responseEffects, commit, serviceRejection, uncertain, unconfirmed, unknown

  /// X was not reached or did not answer, as opposed to an answer that refuses.
  public var isConnection: Bool {
    switch self {
    case .timeout, .tls, .tlsClosed, .offline, .nameResolution, .connection: true
    default: false
    }
  }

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
      case .secureConnectionFailed:
        isTLSHandshakeClosed(error) ? .tlsClosed : .tls
      case .serverCertificateHasBadDate,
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

  /// Returns `true` only when `error` is `URLError.secureConnectionFailed` (-1200) and its
  /// underlying stream error explicitly reports that the peer closed the connection during the
  /// TLS handshake (`errSSLClosedGraceful` -9805, `errSSLClosedAbort` -9806, or
  /// `errSSLClosedNoNotify` -9816). Certificate, trust, protocol, and unknown errors stay `.tls`.
  public static func isTLSHandshakeClosed(_ error: URLError) -> Bool {
    guard error.code == .secureConnectionFailed else { return false }
    // Verified against MacOSX27.3.sdk and iPhoneOS27.3.sdk:
    // CoreFoundation/CFStream.h: kCFStreamErrorDomainSSL = 3
    // Security/SecBase.h: errSSLClosedGraceful (-9805), errSSLClosedAbort (-9806),
    //   errSSLClosedNoNotify (-9816)
    let sslDomain = 3
    let closedCodes: Set<Int> = [-9805, -9806, -9816]
    func matchesSSLStreamClose(_ userInfo: [String: Any]) -> Bool {
      guard let domain = (userInfo["_kCFStreamErrorDomainKey"] as? NSNumber)?.intValue,
        domain == sslDomain,
        let code = (userInfo["_kCFStreamErrorCodeKey"] as? NSNumber)?.intValue
      else { return false }
      return closedCodes.contains(code)
    }
    var current: NSError? = error as NSError
    for _ in 0..<4 {
      guard let nsError = current else { break }
      if matchesSSLStreamClose(nsError.userInfo) { return true }
      if nsError.domain == NSOSStatusErrorDomain, closedCodes.contains(nsError.code) {
        return true
      }
      current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    return false
  }
}

import RoostDiagnostics

/// Controlled classification of an authentication failure so recoverable CSRF issues are separated
/// from confirmed invalid or expired sessions.
public enum SessionAuthReason: String, Sendable, Equatable {
  case missingCSRF
  case csrfMismatch
  case unconfirmedUnauthorized
  case invalidCredentials
  case expiredToken

  public var isRecoverable: Bool {
    switch self {
    case .missingCSRF, .csrfMismatch, .unconfirmedUnauthorized: true
    case .invalidCredentials, .expiredToken: false
    }
  }

  var diagnosticStage: DiagnosticStage {
    switch self {
    case .missingCSRF: .missingCSRF
    case .csrfMismatch: .csrfMismatch
    case .unconfirmedUnauthorized: .unconfirmedUnauthorized
    case .invalidCredentials: .invalidCredentials
    case .expiredToken: .expiredToken
    }
  }
}

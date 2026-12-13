public nonisolated enum WebClientMaterialError: Error, Sendable, Equatable {
  /// The home document request is not reviewed or enabled for this build.
  case unavailable
  case missingScript, ambiguousScript, missingBearer, ambiguousBearer
  /// The page was served for another user than the account's own identity.
  case accountMismatch
  /// The home document redirected to sign-in or rejected the saved session.
  case sessionExpired
  case scriptFailed(status: Int)
  case superseded
}

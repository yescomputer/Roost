import RoostIdentity

/// Cache errors keep their bounded meaning; paths and underlying descriptions never enter logs.
func classifyPersistenceFailure(_ error: any Error) -> FailureCategory {
  if let error = error as? TimelineCacheError {
    return switch error {
    case .invalidPolicy, .unsafePath: .invalidInput
    case .wrongOwner, .superseded: .superseded
    case .oversized: .tooLarge
    case .rootAlreadyOpen: .invalidState
    }
  }
  if let error = error as? MediaCacheError {
    return switch error {
    case .invalidData, .invalidPolicy, .unsafePath: .invalidInput
    case .wrongOwner, .superseded: .superseded
    case .oversized, .sequenceExhausted: .tooLarge
    case .corruptIndex: .invalidState
    }
  }
  return FailureCategory.classify(error)
}

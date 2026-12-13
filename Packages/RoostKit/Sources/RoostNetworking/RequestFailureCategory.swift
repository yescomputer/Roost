import RoostContracts
public import RoostIdentity

extension RequestFailure {
  public var category: FailureCategory {
    switch self {
    case .unavailable: .unavailable
    case .invalidRequest: .invalidInput
    case .missingCSRF: .authentication
    case .cancelled: .cancelled
    case .superseded: .superseded
    case .responseEffectsUnavailable: .responseEffects
    case .commitFailed(let category): category
    case .processing(let category): category
    case .challenged: .challenged
    case .scheduling(let error): Self.schedulingCategory(error)
    case .envelope(let envelope):
      if let transport = envelope.transportFailure {
        FailureCategory(rawValue: transport.rawValue) ?? .unknown
      } else if envelope.transportStatus == 401 || envelope.transportStatus == 403 {
        .authentication
      } else if envelope.transportStatus == 429 {
        .rateLimited
      } else {
        .serviceRejection
      }
    }
  }

  public static func category(for error: any Error) -> FailureCategory {
    if let error = error as? Self { return error.category }
    if error is ContractError { return .unavailable }
    if error is DeadlineError { return .timeout }
    if let error = error as? SchedulingError { return schedulingCategory(error) }
    return FailureCategory.classify(error)
  }

  /// The local scheduler provides a delay before dispatch. Remote 429s are a different state.
  public static func localRetryAfter(for error: any Error) -> Duration? {
    if case SchedulingError.localThrottle(let delay) = error { return delay }
    if case RequestFailure.scheduling(.localThrottle(let delay)) = error { return delay }
    return nil
  }

  private static func schedulingCategory(_ error: SchedulingError) -> FailureCategory {
    switch error {
    case .invalidPolicy: .invalidInput
    case .localThrottle: .rateLimited
    case .serverBackoff: .serviceRejection
    }
  }
}

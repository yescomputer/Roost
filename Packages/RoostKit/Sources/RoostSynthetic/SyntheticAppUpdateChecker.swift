#if DEBUG
  public import RoostDomain
  import RoostLive

  /// Offline update checker for local synthetic sessions and UI tests.
  public nonisolated struct SyntheticAppUpdateChecker: AppUpdateChecking {
    private let outcome: (@Sendable (String) -> AppUpdateCheckOutcome)?

    public init(outcome: (@Sendable (String) -> AppUpdateCheckOutcome)? = nil) {
      self.outcome = outcome
    }

    public func checkForUpdate(currentVersion: String) async -> AppUpdateCheckOutcome {
      if let outcome { return outcome(currentVersion) }
      return .upToDate(currentVersion: currentVersion)
    }
  }
#endif

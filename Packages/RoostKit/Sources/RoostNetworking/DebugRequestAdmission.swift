#if DEBUG
  /// An optional development caller's admission, before the unchanged production scheduler.
  /// A permit covers exactly one HTTP attempt, including redirects and recovered reads.
  public protocol DebugRequestAdmission: Sendable {
    func acquire() async throws
    func release() async
  }
#endif

public import RoostPersistence

#if DEBUG
  public import RoostIdentity
  public import RoostPlatform
#endif

/// Immutable assembly configuration bound to one pure `ServiceBackend` implementation.
/// Production has no fixtures, argument parsing, or per-adapter override bags.
@MainActor public struct ReadingConfiguration {
  public let backend: any ServiceBackend
  public let cachePolicy: TimelineCachePolicy
  #if DEBUG
    public let observations: ReadingRequestObservations

    public init(
      backend: any ServiceBackend = LiveServiceBackend(),
      cachePolicy: TimelineCachePolicy = .standard,
      observations: ReadingRequestObservations = ReadingRequestObservations()
    ) {
      self.backend = backend
      self.cachePolicy = cachePolicy
      self.observations = observations
    }
  #else
    public init(
      backend: any ServiceBackend = LiveServiceBackend(),
      cachePolicy: TimelineCachePolicy = .standard
    ) {
      self.backend = backend
      self.cachePolicy = cachePolicy
    }
  #endif

  public static var production: Self { Self(backend: LiveServiceBackend()) }
  public static var local: Self { Self(backend: LocalServiceBackend()) }
}

#if DEBUG
  /// Optional request observations. Absent in Release builds.
  public nonisolated struct ReadingRequestObservations: Sendable {
    public let responses: (@Sendable (String, JSONValue) -> Void)?
    public let report: ProbeReporter?
    public init(
      responses: (@Sendable (String, JSONValue) -> Void)? = nil,
      report: ProbeReporter? = nil
    ) {
      self.responses = responses
      self.report = report
    }
  }
#endif

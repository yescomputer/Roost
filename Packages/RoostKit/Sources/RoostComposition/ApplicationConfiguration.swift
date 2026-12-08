#if canImport(UIKit)
  import RoostApplication
  public import Foundation
  public import RoostDiagnostics
  public import RoostPlatform
  public import RoostShare
  #if DEBUG
    public import RoostAppleBridges
    public import RoostCredentials
    public import RoostUI

    /// Debug-only login hooks injected explicitly via `ApplicationConfiguration`.
    @MainActor public struct CompositionDebugLoginConfiguration {
      public var localLoginAccountIDs: [String] = []
      public var localLoginCandidate: ((String) throws -> WebLoginCandidate)?
      public var localLoginController: ((UUID) -> WebLoginController?)?
      public init() {}
    }
  #else
    import RoostUI
  #endif

  /// Explicit application-host inputs. The production value performs no test-file reads,
  /// argument parsing, synthetic seeding, or account probes.
  @MainActor public struct ApplicationConfiguration {
    public var namespaceID: UUID?
    public var usesSyntheticLogin = false
    public var pendingRoute: URL?
    public var nativeShareID: UUID?
    public var diagnosticAuthorization: (any DiagnosticExportAuthorizing)?
    public var beforeOpeningStore: (() async -> Void)?
    public var prepareShareInbox: ((ShareInbox) -> Void)?
    public var reading: ((AccountService, URL, URL?) throws -> ReadingConfiguration)?
    public var afterReading: ((MetricArchive) async throws -> Void)?
    public var afterReady: ((ReadingEnvironment, AccountService) async -> Void)?
    #if DEBUG
      public var debugLogin = CompositionDebugLoginConfiguration()
      public var debugProbeSink = DebugProbeSink()
    #endif
    public init() {}
    public static var production: Self { Self() }
  }
#endif

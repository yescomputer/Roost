#if DEBUG
  import Foundation
  import LocalAuthentication
  public import RoostDiagnostics
  import Security
  import RoostPlatform
  /// Injected only for synthetic UI test namespaces, never for production or live-account tests.
  public struct SyntheticDiagnosticAuthorization: DiagnosticExportAuthorizing {
    public init() {}
    public func authorize() async throws { try Task.checkCancellation() }
  }
#endif

#if DEBUG
  import RoostDomain
  import RoostIdentity

  /// A value-free record of one live step for Debug probes; `name` labels its file. No identities,
  /// bodies or credentials.
  public protocol ProbeReport: Encodable, Sendable {
    var name: String { get }
  }
  public typealias ProbeReporter = @Sendable (any ProbeReport) -> Void

  /// How the saved sessions restored at launch: statuses and the step a failed restore stopped at.
  public nonisolated struct SessionRestoreReport: ProbeReport, Codable, Equatable {
    public var name: String { "session" }
    public struct Account: Sendable, Codable, Equatable {
      public let active: Bool
      public let status: String
      public let diagnostic: String?
      public let failure: String?
    }
    public let accounts: [Account]
  }

  extension AccountService {
    public func restoreReport() -> SessionRestoreReport {
      SessionRestoreReport(
        accounts: (current?.accounts ?? []).map {
          SessionRestoreReport.Account(
            active: $0.id == current?.activeAccount, status: $0.status.rawValue,
            diagnostic: $0.diagnostic?.rawValue, failure: restoreFailures[$0.id]?.rawValue)
        })
    }
  }
#endif

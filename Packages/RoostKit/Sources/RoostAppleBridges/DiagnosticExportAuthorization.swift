import Foundation
import LocalAuthentication
public import RoostDiagnostics

/// Device-owner authentication (biometrics or passcode) gates diagnostic export, independent of
/// X credentials. Without an enrolled passcode the evaluation fails and the export stays
/// unavailable.
@MainActor public final class DiagnosticExportAuthorization: DiagnosticExportAuthorizing {
  private var contexts: [UUID: LAContext] = [:]
  public init() {}

  @MainActor public func authorize() async throws {
    try Task.checkCancellation()
    for context in contexts.values { context.invalidate() }
    contexts.removeAll()
    let id = UUID()
    let context = LAContext()
    context.touchIDAuthenticationAllowableReuseDuration = 0
    let reason = String(localized: "Authenticate to export diagnostic reports.")
    contexts[id] = context
    defer {
      contexts.removeValue(forKey: id)
      context.invalidate()
    }
    do {
      let accepted = try await withTaskCancellationHandler {
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
      } onCancel: {
        Task { @MainActor [weak self] in self?.contexts[id]?.invalidate() }
      }
      try Task.checkCancellation()
      guard accepted else { throw DiagnosticExportFailure.failed }
    } catch is CancellationError { throw DiagnosticExportFailure.cancelled } catch {
      let failure = error as NSError
      if failure.domain == LAError.errorDomain,
        [.userCancel, .appCancel, .systemCancel].contains(LAError.Code(rawValue: failure.code))
      {
        throw DiagnosticExportFailure.cancelled
      }
      if let failure = error as? DiagnosticExportFailure { throw failure }
      throw DiagnosticExportFailure.authenticationUnavailable
    }
  }
}

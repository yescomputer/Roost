public import Foundation
public import RoostPlatform
import WebKit

/// Manages per-account isolated `WKWebsiteDataStore` containers so adding, verifying or removing
/// an account never mixes WebKit cookies or session storage across accounts.
@MainActor
public final class WebKitContextStore: WebContextStore {
  private static let removalAttemptLimit = 5
  private static let removalRetryDelayStep: Duration = .milliseconds(200)
  public init() {}

  public func identifiers() async -> [UUID] {
    await WKWebsiteDataStore.allDataStoreIdentifiers
  }

  /// A completed `remove(forIdentifier:)` is trusted. WebKit refuses while a store is still in
  /// use, for example by a web view being released; such a failure is retried with a growing
  /// pause, and a store that has already disappeared counts as removed. After five attempts the
  /// error is reported and account removal resumes on the next launch.
  public func remove(_ contextID: UUID) async throws {
    var lastError: any Error = WebContextError.stillPresent
    for attempt in 1...Self.removalAttemptLimit {
      do {
        try await WKWebsiteDataStore.remove(forIdentifier: contextID)
        return
      } catch { lastError = error }
      if await !identifiers().contains(contextID) { return }
      if attempt < Self.removalAttemptLimit {
        try await Task.sleep(for: Self.removalRetryDelayStep * attempt)
      }
    }
    throw lastError
  }
}

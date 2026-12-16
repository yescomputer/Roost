public import Foundation
public import RoostPlatform
import WebKit

/// Manages per-account isolated `WKWebsiteDataStore` containers so adding, verifying or removing
/// an account never mixes WebKit cookies or session storage across accounts.
@MainActor
public final class WebKitContextStore: WebContextStore {
  private static let removalAttemptLimit = 5
  private static let removalRetryDelayStep: Duration = .milliseconds(200)
  private static let postRemovalSettleDelay: Duration = .milliseconds(100)
  // WebKit on iOS 26/27 still crashes in WebsiteDataStore::removeDataStoreWithIdentifierImpl
  // (SIGSEGV at 0x48 in WTF::RunLoop::dispatch) when remove(forIdentifier:) runs before any
  // WKWebsiteDataStore has initialized WebKit's main run loop. Retaining an isolated in-memory
  // store also keeps WebKit bootstrapped when a named store is created and released without
  // sharing persistent storage or appearing in allDataStoreIdentifiers.
  private let bootstrapStore: WKWebsiteDataStore

  public init() { bootstrapStore = .nonPersistent() }

  public func identifiers() async -> [UUID] {
    await WKWebsiteDataStore.allDataStoreIdentifiers
  }

  /// Removes the named store and verifies it stays absent from `allDataStoreIdentifiers`.
  /// WebKit can refuse while a store is still in use (for example by a web view being released),
  /// or its network process can finish initializing `ResourceLoadStatistics/observations.db` on
  /// disk milliseconds after an immediate `remove(forIdentifier:)` returns. Both cases are
  /// retried with a growing pause; after five attempts the error is reported and account removal
  /// resumes on the next launch.
  public func remove(_ contextID: UUID) async throws {
    var lastError: any Error = WebContextError.stillPresent
    for attempt in 1...Self.removalAttemptLimit {
      do {
        try await WKWebsiteDataStore.remove(forIdentifier: contextID)
        lastError = WebContextError.stillPresent
        if await !identifiers().contains(contextID) {
          try await Task.sleep(for: Self.postRemovalSettleDelay)
          if await !identifiers().contains(contextID) { return }
        }
      } catch {
        lastError = error
        if await !identifiers().contains(contextID) { return }
      }
      if attempt < Self.removalAttemptLimit {
        try await Task.sleep(for: Self.removalRetryDelayStep * attempt)
      }
    }
    throw lastError
  }
}

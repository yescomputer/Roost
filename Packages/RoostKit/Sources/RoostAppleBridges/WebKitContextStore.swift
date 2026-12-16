public import Foundation
public import RoostPlatform
import WebKit

/// Manages per-account isolated `WKWebsiteDataStore` containers so adding, verifying or removing
/// an account never mixes WebKit cookies or session storage across accounts.
@MainActor
public final class WebKitContextStore: WebContextStore {
  private static let removalAttemptLimit = 5
  private static let removalRetryDelayStep: Duration = .milliseconds(200)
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

  /// Erases the named store's data, then deletes its directory.
  ///
  /// WebKit's network process keeps a named store's session, cookies included, in memory after
  /// `remove(forIdentifier:)` deletes the directory, so the data is erased through the store
  /// first: nothing of the account is left in that session or on disk. The network process may
  /// still write an empty `ResourceLoadStatistics` database into the directory afterwards; it
  /// holds no account data and the launch sweep deletes it.
  ///
  /// WebKit refuses the deletion while a store is still in use, for example by a web view being
  /// released; that is retried with a growing pause, and a store that has already disappeared
  /// counts as removed. After five attempts the error is reported and account removal resumes
  /// on the next launch.
  public func remove(_ contextID: UUID) async throws {
    if await identifiers().contains(contextID) { await erase(contextID) }
    var lastError: any Error = WebContextError.stillPresent
    for attempt in 1...Self.removalAttemptLimit {
      do {
        try await WKWebsiteDataStore.remove(forIdentifier: contextID)
        lastError = WebContextError.stillPresent
      } catch { lastError = error }
      if await !identifiers().contains(contextID) { return }
      if attempt < Self.removalAttemptLimit {
        try await Task.sleep(for: Self.removalRetryDelayStep * attempt)
      }
    }
    throw lastError
  }

  /// The handle is released on return, before the directory is deleted.
  private func erase(_ contextID: UUID) async {
    await WKWebsiteDataStore(forIdentifier: contextID).removeData(
      ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
  }
}

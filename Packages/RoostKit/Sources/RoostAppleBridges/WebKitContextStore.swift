public import Foundation
public import RoostPlatform
import WebKit

/// Manages per-account isolated `WKWebsiteDataStore` containers so adding, verifying or removing
/// an account never mixes WebKit cookies or session storage across accounts.
@MainActor
public final class WebKitContextStore: WebContextStore {
  private static let removalAttemptLimit = 5
  private static let removalRetryDelayStep: Duration = .milliseconds(200)
  // iOS 18.6 can crash in WebsiteDataStoreIO when enumeration is the process's first
  // WebKit operation. Creating an isolated in-memory store lazily before the first enumeration
  // or removal initializes WebKit safely without touching WebKit during cold launch.
  private var bootstrapStore: WKWebsiteDataStore?
  private let makeBootstrapStore: @MainActor () -> WKWebsiteDataStore

  public init() {
    makeBootstrapStore = { .nonPersistent() }
  }

  init(makeBootstrapStore: @escaping @MainActor () -> WKWebsiteDataStore) {
    self.makeBootstrapStore = makeBootstrapStore
  }

  var hasBootstrapped: Bool { bootstrapStore != nil }

  private func ensureBootstrapped() {
    guard bootstrapStore == nil else { return }
    bootstrapStore = makeBootstrapStore()
  }

  public func identifiers() async -> [UUID] {
    ensureBootstrapped()
    return await WKWebsiteDataStore.allDataStoreIdentifiers
  }

  /// A completed `remove(forIdentifier:)` is trusted. WebKit refuses while a store is still in
  /// use, for example by a web view being released; such a failure is retried with a growing
  /// pause, and a store that has already disappeared counts as removed. After five attempts the
  /// error is reported and account removal resumes on the next launch.
  public func remove(_ contextID: UUID) async throws {
    ensureBootstrapped()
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

public import Foundation
public import RoostCredentials
public import RoostIdentity
public import RoostPlatform

#if canImport(WebKit)
  import WebKit
#endif

/// Synchronizes an account's active native session cookies (including rotated `ct0` and clearance
/// cookies persisted in Keychain) into that account's isolated `WKWebsiteDataStore` before an
/// in-app web flow loads, preventing stale or evicted WebKit storage from kicking healthy accounts
/// back to login.
public enum WebSessionCookieBridge {
  private nonisolated static let allowedDomains: Set<String> = ["x.com", "twitter.com"]

  /// Filters and converts active X/Twitter session cookies to `HTTPCookie` values suitable for
  /// `WKHTTPCookieStore.setCookie(_:)`.
  public nonisolated static func cookiesToSync(
    _ cookies: [CookieRecord], now: Date = Date()
  ) -> [HTTPCookie] {
    cookies.compactMap { record in
      guard
        allowedDomains.contains(where: {
          record.domain == $0 || record.domain.hasSuffix("." + $0)
        })
      else { return nil }
      return record.httpCookie(now: now)
    }
  }

  /// Writes the owner's current active session cookies into its isolated `WKWebsiteDataStore`.
  /// Re-checks ownership (`service.webContext(for: owner) == contextID`) before installing so a
  /// cancelled or superseded session can never write into another context.
  public static func sync(
    owner: AccountRef, contextID: UUID, service: AccountService
  ) async {
    #if canImport(WebKit)
      let records = await service.webSessionCookies(for: owner)
      guard !Task.isCancelled, service.webContext(for: owner) == contextID else { return }
      let cookies = cookiesToSync(records)
      guard !cookies.isEmpty else { return }
      let store = WKWebsiteDataStore(forIdentifier: contextID).httpCookieStore
      for cookie in cookies {
        guard !Task.isCancelled, service.webContext(for: owner) == contextID else { return }
        await store.setCookie(cookie)
      }
    #endif
  }
}

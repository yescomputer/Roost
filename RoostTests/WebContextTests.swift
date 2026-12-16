import Foundation
import RoostAppleBridges
import RoostCredentials
import RoostPlatform
import Testing
import WebKit

@testable import RoostPersistence

/// WebKit's named data stores are shared by the whole process, so these tests run one at a time.
@Suite(.serialized) struct WebContextTests {
  /// Calling `WebKitContextStore.remove(_:)` in a fresh process before any `WKWebsiteDataStore`
  /// has been constructed must not crash inside WebKit's `WebsiteDataStoreIO` completion dispatch,
  /// and must not add any persistent identifier to `allDataStoreIdentifiers`.
  @Test @MainActor
  func removeBeforeAnyOtherWebDataStoreDoesNotCrashAndLeavesNoPersistentStore() async throws {
    let contextID = UUID()
    let contexts = WebKitContextStore()
    try await contexts.remove(contextID)
    let remaining = await contexts.identifiers()
    #expect(!remaining.contains(contextID))
  }

  /// Only this test's identifier can ever be removed, including when testing the old policy.
  @MainActor private final class ContextSlice: WebContextStore {
    let allowed: UUID
    let base = WebKitContextStore()
    var enumerations = 0
    init(_ allowed: UUID) { self.allowed = allowed }
    func identifiers() async -> [UUID] {
      enumerations += 1
      return await base.identifiers().filter { $0 == allowed }
    }
    func remove(_ contextID: UUID) async throws {
      guard contextID == allowed else { throw WebContextError.stillPresent }
      try await base.remove(contextID)
    }
  }

  @Test @MainActor
  func debugDefaultStartupPreservesAnotherNamespacesNamedWebCookies() async throws {
    let contextID = UUID()
    let contexts = ContextSlice(contextID)
    let serviceName = "yes.computer.roost.web-context-cleanup.\(UUID().uuidString)"
    var store: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: contextID)
    do {
      let origin = try #require(URL(string: "https://example.invalid/"))
      let cookie = try #require(
        HTTPCookie.cookies(
          withResponseHeaderFields: [
            "Set-Cookie": "namespace_probe=SYNTHETIC; Max-Age=3600; Path=/; Secure; HttpOnly"
          ], for: origin
        ).first)
      await store?.httpCookieStore.setCookie(cookie)
      store = nil
      let testRootDir = FileManager.default.temporaryDirectory.appendingPathComponent(
        "Roost-webcontext-\(UUID())", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: testRootDir) }
      let dataRoot = try ApplicationSupportRoot.temporaryForTesting(testRootDir)
      let service = AccountService(
        persistence: try await PersistenceActor.open(inMemory: true),
        vault: CredentialVault(store: KeychainStore(service: serviceName)),
        pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
        ownsAllWebContexts: WebContextCleanupPolicy.ownsAllStores(hasIsolatedNamespace: false),
        attachments: AttachmentStore(root: testRootDir, gated: true),
        durableReceipts: DurableAccountReceipts(root: dataRoot))
      try await service.start()
      store = WKWebsiteDataStore(forIdentifier: contextID)
      let cookies = await store?.httpCookieStore.allCookies() ?? []
      #expect(cookies.contains { $0.name == "namespace_probe" && $0.value == "SYNTHETIC" })
      #expect(contexts.enumerations == 0)
    } catch {
      store = nil
      try? await contexts.remove(contextID)
      throw error
    }
    store = nil
    try await contexts.remove(contextID)
  }

  @Test @MainActor
  func test_SESSION_04_httpOnlyCookiesStayInTheirNamedWebContext() async throws {
    let firstID = UUID()
    let secondID = UUID()
    var first: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: firstID)
    var second: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: secondID)
    let contexts = WebKitContextStore()
    do {
      let origin = try #require(URL(string: "https://x.com/"))
      let cookie = try #require(
        HTTPCookie.cookies(
          withResponseHeaderFields: [
            "Set-Cookie": "auth_token=SYNTHETIC; Path=/; Secure; HttpOnly"
          ],
          for: origin
        ).first)
      #expect(cookie.isHTTPOnly)
      await first?.httpCookieStore.setCookie(cookie)
      let firstCookies = await first?.httpCookieStore.allCookies() ?? []
      let secondCookies = await second?.httpCookieStore.allCookies() ?? []
      #expect(firstCookies.contains { $0.name == "auth_token" && $0.isHTTPOnly })
      #expect(!secondCookies.contains { $0.name == "auth_token" })
      first = nil
      second = nil
      try await contexts.remove(firstID)
      #expect(await !contexts.identifiers().contains(firstID))
      try await contexts.remove(secondID)
      #expect(await !contexts.identifiers().contains(secondID))
      // WebKit's network process keeps a named store's session after its directory is deleted
      // and may later write an empty statistics database there, so the identifier list is only
      // checked right after each removal. What must hold is that the account's cookies are gone
      // from that session too: reopening the same identifier finds none.
      var reopened: WKWebsiteDataStore? = WKWebsiteDataStore(forIdentifier: firstID)
      let leftover = await reopened?.httpCookieStore.allCookies() ?? []
      #expect(!leftover.contains { $0.name == "auth_token" })
      reopened = nil
      try await contexts.remove(firstID)
    } catch {
      first = nil
      second = nil
      try? await contexts.remove(firstID)
      try? await contexts.remove(secondID)
      throw error
    }
  }

  /// X redirects an embedded-browser sign-in to Safari unless the agent carries Safari's tokens;
  /// the login WebView's own runtime agent must already include them.
  @Test @MainActor
  func loginWebViewPresentsSafarisMobileAgent() async throws {
    let contextID = UUID()
    var webView: WKWebView? = WKWebView(
      frame: .zero, configuration: WebLoginController.configuration(contextID: contextID))
    do {
      let agent = try await webView?.evaluateJavaScript("navigator.userAgent") as? String
      let value = try #require(agent)
      #expect(value.contains(" Version/"), "\(value)")
      #expect(value.hasSuffix(" Mobile/15E148 Safari/604.1"), "\(value)")
    } catch {
      webView = nil
      try? await WebKitContextStore().remove(contextID)
      throw error
    }
    webView = nil
    try await WebKitContextStore().remove(contextID)
  }

  @Test func hostUsesIsolatedApplicationStorage() {
    #expect(ProcessInfo.processInfo.environment["ROOST_TEST_MODE"] == "1")
  }
}

import Foundation
import RoostCredentials
import RoostIdentity
import RoostNetworking
import Testing

struct AuthenticationTests {
  @Test func cookieHeadersAndCSRFUseOneSnapshotAndCannotMoveToAnotherTarget() async throws {
    let url = try #require(URL(string: "https://x.com/test"))
    let jar = CookieJar(
      account: AccountRef(id: AccountID(userID: "synthetic"), sessionGeneration: 1))
    let ref = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: "x.com"),
        CookieRecord(name: "ct0", value: "csrf-a", domain: "x.com"),
      ], from: url, expected: jar.currentReference())
    let first = try await jar.authentication(for: url)
    let profile = try HeaderProfile.browser(
      BrowserProfile(userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime),
      origins: [NetworkOrigin(url)])
    let material = AuthenticationMaterial(
      reference: ref, target: url, payload: .cookie(first, bearer: "SYNTHETIC", transactionID: nil))
    let signed = try RequestAuthenticator.apply(
      to: URLRequest(url: url), profile: profile, expected: ref, material: material)
    #expect(signed.value(forHTTPHeaderField: "Cookie")?.contains("ct0=csrf-a") == true)
    #expect(signed.value(forHTTPHeaderField: "x-csrf-token") == "csrf-a")
    try await jar.advanceSession(to: ref.account.sessionGeneration + 1)
    let newer = await jar.currentReference()
    #expect(throws: AuthenticationError.self) {
      try RequestAuthenticator.apply(
        to: URLRequest(url: url), profile: profile, expected: newer, material: material)
    }
    let other = URLRequest(url: try #require(URL(string: "https://x.com/another-path")))
    #expect(throws: AuthenticationError.self) {
      try RequestAuthenticator.apply(to: other, profile: profile, expected: ref, material: material)
    }
  }

  @Test func test_NET_06_headerProfilesDoNotMergeBrowserAndNativeFields() throws {
    let url = try #require(URL(string: "https://api.x.com/test"))
    let origin = try NetworkOrigin(url)
    #expect(throws: AuthenticationError.self) {
      try HeaderProfile(
        name: "mixed", version: 1, origins: [origin],
        headers: ["x-twitter-client-version": "fake"])
    }
    // The web client's own language header is part of the browser profile it observed.
    let language = try HeaderProfile(
      name: "web", version: 1, origins: [origin],
      headers: ["x-twitter-client-language": "en"])
    #expect(language.headers["x-twitter-client-language"] == "en")
    // The captured "en" follows the interface language; a record without the header gains none.
    let synthetic = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let chinese = try HeaderProfile.browser(
      synthetic, origins: [origin], extras: ["x-twitter-client-language": "en"],
      clientLanguage: HeaderProfile.xClientLanguage("zh-Hans"))
    #expect(chinese.headers["x-twitter-client-language"] == "zh-cn")
    #expect(HeaderProfile.xClientLanguage("en") == "en")
    #expect(HeaderProfile.xClientLanguage(nil) == "en")
    #expect(
      try HeaderProfile.browser(synthetic, origins: [origin], clientLanguage: "zh-cn")
        .headers["x-twitter-client-language"] == nil)
    let browser = try HeaderProfile.browser(
      BrowserProfile(userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime),
      origins: [origin])
    var wrong = URLRequest(url: url)
    wrong.setValue("fake", forHTTPHeaderField: "x-twitter-client-version")
    #expect(throws: AuthenticationError.self) {
      try RequestAuthenticator.apply(
        to: wrong, profile: browser, expected: nil,
        material: AuthenticationMaterial(reference: nil, target: url, payload: .anonymous))
    }
    #expect(throws: AuthenticationError.self) {
      try HeaderProfile(
        name: "injected", version: 1, origins: [origin],
        headers: ["User-Agent": "ok\r\nInjected: true"])
    }
  }
}

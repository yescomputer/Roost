import Foundation
import RoostCredentials
import RoostIdentity
import Testing

private actor MemorySecrets: SecretStore {
  private var values: [SecretKey: Data] = [:]
  func read(_ key: SecretKey) -> Data? { values[key] }
  func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
    guard values[key] == expected else { throw SecretStoreError.changed }
    values[key] = value
  }
}

struct CredentialsTests {
  private let account = AccountID(userID: "synthetic-a")

  @Test func webIdentityRequiresMatchingSecureCookiesAndPreservesOpaqueUserID() throws {
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let cookies = try [
      CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
      CookieRecord(name: "ct0", value: "SYNTHETIC", domain: ".x.com"),
      CookieRecord(name: "twid", value: "u%3D0009007199254740993", domain: ".x.com"),
    ]
    let url = try #require(URL(string: "https://x.com/home"))
    let candidate = try WebIdentity.candidate(cookies: cookies, profile: profile, at: url)
    #expect(candidate.account.userID == "0009007199254740993")
    #expect(throws: WebIdentityError.self) {
      try WebIdentity.candidate(cookies: Array(cookies.prefix(2)), profile: profile, at: url)
    }
    for value in [
      "https://x.com.evil.test/home", "http://x.com/home", "https://x.com/i/flow/login",
    ] {
      let wrong = try #require(URL(string: value))
      #expect(throws: WebIdentityError.self) {
        try WebIdentity.candidate(cookies: cookies, profile: profile, at: wrong)
      }
    }
    let ambiguous = cookies + [try CookieRecord(name: "twid", value: "u=100002", domain: ".x.com")]
    #expect(throws: WebIdentityError.self) {
      try WebIdentity.candidate(cookies: ambiguous, profile: profile, at: url)
    }
    #expect(throws: BrowserProfileError.self) {
      try BrowserProfile(
        userAgent: "agent\r\nInjected: true", acceptLanguage: "en", source: .runtime)
    }
  }

  @Test func loginSlotsPreserveThePreviousCredentialUntilCommit() async throws {
    let store = MemorySecrets()
    let vault = CredentialVault(store: store)
    let previous = SecretKey(account: account, audience: .xWeb, mode: .cookie, contextID: UUID())
    let candidate = SecretKey(account: account, audience: .xWeb, mode: .cookie, contextID: UUID())
    let original = try await vault.save(Data("previous".utf8), for: previous, expectedVersion: nil)
    _ = try await vault.save(Data("candidate".utf8), for: candidate, expectedVersion: nil)
    try await vault.discardLoginSlot(candidate)
    #expect(try await vault.load(previous) == .available(original))
    #expect(try await vault.load(candidate) == .missing)
    let legacy = SecretKey(account: account, audience: .xWeb, mode: .cookie)
    await #expect(throws: SecretStoreError.self) { try await vault.discardLoginSlot(legacy) }
  }

  @Test func test_NET_02_csrfAndCookieShareRevision() async throws {
    let jar = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    let source = try #require(URL(string: "https://x.com/"))
    let initial = await jar.currentReference()
    let first = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "csrf-a", domain: ".x.com"),
      ], from: source, expected: initial)
    let headerA = try await jar.authentication(for: source)
    #expect(headerA.csrf == "csrf-a")
    #expect(headerA.credential == first)
    let second = try await jar.merge(
      [CookieRecord(name: "ct0", value: "csrf-b", domain: "x.com")], from: source, expected: first)
    let headerB = try await jar.authentication(for: source)
    #expect(headerB.csrf == "csrf-b")
    #expect(headerB.cookie.contains("ct0=csrf-b"))
    #expect(!headerB.cookie.contains("csrf-a"))
    // A rotation keeps the session's credential; only another session generation is refused.
    #expect(headerB.credential == second && second == first)
    #expect(await jar.snapshot().revision == 2)
    await #expect(throws: CookieError.self) {
      try await jar.merge(
        [], from: source,
        expected: CredentialRef(
          account: AccountRef(id: account, sessionGeneration: 2), audience: .xWeb, mode: .cookie,
          revision: first.revision))
    }
    #expect(String(describing: headerB) == "CookieHeaderSnapshot([redacted])")
    let snapshot = await jar.snapshot()
    let encoded = try JSONEncoder().encode(snapshot)
    let restored = try CookieJar(
      restoring: JSONDecoder().decode(CookieJarSnapshot.self, from: encoded))
    let recovered = try await restored.authentication(for: source)
    #expect(recovered.cookie == headerB.cookie)
    // A restored session is granted at the stored revision.
    #expect(recovered.credential.revision == snapshot.revision)
  }

  @Test func requireCSRFControlsWhetherExpiredOrMissingCT0IsPermitted() async throws {
    let source = try #require(URL(string: "https://x.com/home"))
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let past = now.addingTimeInterval(-60)
    let future = now.addingTimeInterval(3600)

    let expiredCSRF = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    _ = try await expiredCSRF.merge(
      [
        CookieRecord(
          name: "auth_token", value: "SYNTHETIC-AUTH", domain: ".x.com", expires: future),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com", expires: past),
      ], from: source, expected: expiredCSRF.currentReference(), now: .distantPast)
    let authOnly = try await expiredCSRF.authentication(for: source, requireCSRF: false, now: now)
    #expect(authOnly.csrf == nil)
    #expect(authOnly.cookie.contains("auth_token=SYNTHETIC-AUTH"))
    #expect(!authOnly.cookie.contains("ct0="))
    await #expect(throws: CookieError.missingCSRF) {
      _ = try await expiredCSRF.authentication(for: source, requireCSRF: true, now: now)
    }

    let expiredAuth = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    _ = try await expiredAuth.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC-AUTH", domain: ".x.com", expires: past),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com", expires: future),
      ], from: source, expected: expiredAuth.currentReference(), now: .distantPast)
    await #expect(throws: CookieError.missingAuthentication) {
      _ = try await expiredAuth.authentication(for: source, requireCSRF: false, now: now)
    }
    await #expect(throws: CookieError.missingAuthentication) {
      _ = try await expiredAuth.authentication(for: source, requireCSRF: true, now: now)
    }
  }

  @Test func loginCandidateAcceptsWWWAndMobileXLandingHostsOnly() throws {
    let profile = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let cookies = try [
      CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
      CookieRecord(name: "ct0", value: "SYNTHETIC", domain: ".x.com"),
      CookieRecord(name: "twid", value: "u%3D100001", domain: ".x.com"),
    ]
    for allowed in ["https://x.com/home", "https://www.x.com/home", "https://mobile.x.com/home"] {
      let url = try #require(URL(string: allowed))
      let candidate = try WebIdentity.candidate(cookies: cookies, profile: profile, at: url)
      #expect(candidate.account.userID == "100001")
    }
    for rejected in [
      "https://api.x.com/home", "https://evil.x.com/home", "https://x.com/i/flow/login",
    ] {
      let url = try #require(URL(string: rejected))
      #expect(throws: WebIdentityError.untrustedPage) {
        try WebIdentity.candidate(cookies: cookies, profile: profile, at: url)
      }
    }
  }

  @Test func cookieJarExportsActiveCookiesAndTWIDUserID() async throws {
    let origin = try #require(URL(string: "https://x.com/home"))
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let jar = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    _ = try await jar.merge(
      [
        CookieRecord(
          name: "auth_token", value: "SYNTHETIC", domain: ".x.com",
          expires: now.addingTimeInterval(3600)),
        CookieRecord(
          name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com",
          expires: now.addingTimeInterval(-60)),
        CookieRecord(
          name: "twid", value: "u%3D100001", domain: ".x.com",
          expires: now.addingTimeInterval(3600)),
      ], from: origin, expected: jar.currentReference(), now: .distantPast)
    let active = await jar.activeCookies(now: now)
    #expect(active.map(\.name) == ["auth_token", "twid"])
    #expect(await jar.twidUserID(for: origin, now: now) == "100001")
  }

  @Test func proposalsStayInvisibleUntilInstalledAndStaleProposalsCannotInstall() async throws {
    let jar = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    let source = try #require(URL(string: "https://x.com/"))
    let base = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "csrf-a", domain: ".x.com"),
      ], from: source, expected: jar.currentReference())
    let b = try #require(
      try await jar.proposeMerge(
        [CookieRecord(name: "ct0", value: "csrf-b", domain: ".x.com")], from: source,
        expected: base))
    let c = try #require(
      try await jar.proposeMerge(
        [CookieRecord(name: "ct0", value: "csrf-c", domain: ".x.com")], from: source,
        expected: base))
    #expect(try await jar.authentication(for: source).csrf == "csrf-a")
    #expect(
      try await jar.proposeMerge(
        [CookieRecord(name: "ct0", value: "csrf-a", domain: ".x.com")], from: source,
        expected: base) == nil)
    try await jar.advanceSession(to: 2)
    let installed = try await jar.install(b)
    #expect(installed.revision == base.revision && installed.account.sessionGeneration == 2)
    #expect(await jar.snapshot().revision == b.revision)
    await #expect(throws: CookieError.self) { try await jar.install(c) }
    #expect(try await jar.authentication(for: source).csrf == "csrf-b")
  }

  @Test func cookieScopeExpirationAndSessionOwnershipAreEnforced() async throws {
    let jar = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    let source = try #require(URL(string: "https://x.com/api"))
    let now = Date(timeIntervalSince1970: 100)
    let initial = await jar.currentReference()
    let current = try await jar.merge(
      [
        CookieRecord(
          name: "auth_token", value: "SYNTHETIC", domain: "x.com", path: "/api", hostOnly: true),
        CookieRecord(
          name: "ct0", value: "csrf", domain: "x.com", expires: now.addingTimeInterval(10)),
      ], from: source, expected: initial, now: now)
    _ = try await jar.authentication(for: source, now: now)
    for string in [
      "https://x.com/apix", "https://api.x.com/api", "https://evilx.com/api",
      "https://x.com.evil.test/api", "http://x.com/api",
    ] {
      let url = try #require(URL(string: string))
      await #expect(throws: CookieError.self) { try await jar.authentication(for: url, now: now) }
    }
    await #expect(throws: CookieError.self) {
      try await jar.authentication(for: source, now: now.addingTimeInterval(11))
    }
    try await jar.advanceSession(to: 2)
    await #expect(throws: CookieError.self) {
      try await jar.merge([], from: source, expected: current)
    }
    let next = await jar.currentReference()
    let before = await jar.snapshot()
    // A cookie the origin may not set is dropped on its own; the response is not refused.
    #expect(
      try await jar.merge(
        [CookieRecord(name: "ct0", value: "other", domain: "com")], from: source, expected: next)
        == next)
    #expect(await jar.snapshot() == before)
  }

  @Test func routineCookiesAreAbsorbedInPlaceAndOnlyAuthenticationChangesNeedPersisting()
    async throws
  {
    let jar = CookieJar(account: AccountRef(id: account, sessionGeneration: 1))
    let source = try #require(URL(string: "https://x.com/home"))
    let credential = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "csrf-a", domain: ".x.com"),
        CookieRecord(name: "twid", value: "u%3D1", domain: ".x.com"),
      ], from: source, expected: jar.currentReference())
    let stored = await jar.snapshot()
    #expect(
      try await jar.proposeMerge(
        [
          CookieRecord(name: "__cf_bm", value: "SYNTHETIC-BM", domain: ".x.com"),
          CookieRecord(name: "guest_id", value: "SYNTHETIC-GUEST", domain: ".x.com"),
          CookieRecord(name: "ct0", value: "csrf-a", domain: ".x.com"),
          CookieRecord(name: "foreign", value: "SYNTHETIC", domain: "other.fixture.invalid"),
        ], from: source, expected: credential) == nil)
    let header = try await jar.authentication(for: source)
    #expect(header.cookie.contains("__cf_bm=SYNTHETIC-BM"))
    #expect(header.cookie.contains("guest_id=SYNTHETIC-GUEST"))
    #expect(!header.cookie.contains("foreign="))
    #expect(header.credential == credential)
    #expect(await jar.snapshot().revision == stored.revision)
    for name in ["twid", "auth_token", "ct0", "cf_clearance"] {
      let proposal = try #require(
        try await jar.proposeMerge(
          [CookieRecord(name: name, value: "SYNTHETIC-NEXT", domain: ".x.com")], from: source,
          expected: credential))
      #expect(proposal.revision == stored.revision + 1)
      #expect(try await jar.authentication(for: source).cookie.contains("SYNTHETIC-NEXT") == false)
    }
  }

  @Test func decodedCookiesCannotBypassHeaderValidation() {
    let data = Data(
      #"{"name":"ct0","value":"secret\r\nX: injected","domain":"x.com","path":"/","hostOnly":true,"secure":true,"httpOnly":true}"#
        .utf8)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(CookieRecord.self, from: data) }
  }

  @Test func quotedCookieValuesFollowRFC6265AndStillRejectUnbalancedOrInteriorQuotes() throws {
    let quoted = try CookieRecord(name: "kdt", value: "\"SYNTHETIC-value\"", domain: ".x.com")
    #expect(quoted.value == "\"SYNTHETIC-value\"")
    let emptyQuoted = try CookieRecord(name: "empty", value: "\"\"", domain: ".x.com")
    #expect(emptyQuoted.value == "\"\"")
    let url = try #require(URL(string: "https://x.com/"))
    let parsed = CookieRecord.responseCookies(
      "kdt=\"SYNTHETIC-value\"; Path=/; Secure; HttpOnly", for: url)
    #expect(parsed.first?.value == "\"SYNTHETIC-value\"")
    for bad in ["\"", "\"unclosed", "unopened\"", "\"a\"b\"", "a\"b", "\"bad\\val\"", "\"a\r\nb\""]
    {
      #expect(throws: CookieError.malformed) {
        try CookieRecord(name: "kdt", value: bad, domain: ".x.com")
      }
    }
  }

  @Test func revisionsPreventLateDeletionAndIsolateAudiencesAndAccounts() async throws {
    let store = MemorySecrets()
    let vault = CredentialVault(store: store)
    let web = SecretKey(account: account, audience: .xWeb, mode: .cookie)
    let chat = SecretKey(account: account, audience: .xchat, mode: .bearerToken)
    let other = SecretKey(account: AccountID(userID: "synthetic-b"), audience: .xWeb, mode: .cookie)
    let first = try await vault.save(Data("first".utf8), for: web, expectedVersion: nil)
    let second = try await vault.save(Data("second".utf8), for: web, expectedVersion: first.version)
    _ = try await vault.save(Data("chat".utf8), for: chat, expectedVersion: nil)
    _ = try await vault.save(Data("other".utf8), for: other, expectedVersion: nil)
    await #expect(throws: SecretStoreError.self) {
      try await vault.remove(web, expectedVersion: first.version)
    }
    try await vault.remove(web, expectedVersion: second.version)
    #expect(try await vault.load(web) == .missing)
    guard case .available = try await vault.load(chat),
      case .available = try await vault.load(other)
    else {
      Issue.record("Unrelated credential deleted")
      return
    }
  }

  @Test func test_SESSION_02_corruptCredentialRemainsRecoverable() async throws {
    let store = MemorySecrets()
    let key = SecretKey(account: account, audience: .xWeb, mode: .cookie)
    let invalid = Data("invalid-json".utf8)
    try await store.replace(key, expected: nil, value: invalid)
    let vault = CredentialVault(store: store)
    #expect(try await vault.load(key) == .corrupt)
    await #expect(throws: SecretStoreError.self) {
      try await vault.save(Data(), for: key, expectedVersion: nil)
    }
    #expect(await store.read(key) == invalid)
  }

  @Test func concurrentReplacementHasExactlyOneWinner() async throws {
    let vault = CredentialVault(store: MemorySecrets())
    let key = SecretKey(account: account, audience: .xWeb, mode: .cookie)
    let first = try await vault.save(Data(), for: key, expectedVersion: nil)
    let wins = await withTaskGroup(of: Bool.self) { group in
      for index in 0..<10 {
        group.addTask {
          do {
            _ = try await vault.save(
              Data("\(index)".utf8), for: key, expectedVersion: first.version)
            return true
          } catch { return false }
        }
      }
      var count = 0
      for await succeeded in group where succeeded { count += 1 }
      return count
    }
    #expect(wins == 1)
    guard case .available(let record) = try await vault.load(key) else {
      Issue.record("Credential disappeared")
      return
    }
    #expect(record.revision == 2)
  }

  @Test func removedAndRecreatedCredentialRejectsOldCallbacks() async throws {
    let vault = CredentialVault(store: MemorySecrets())
    let key = SecretKey(account: account, audience: .xWeb, mode: .cookie)
    let old = try await vault.save(Data("old".utf8), for: key, expectedVersion: nil)
    try await vault.remove(key, expectedVersion: old.version)
    let new = try await vault.save(Data("new".utf8), for: key, expectedVersion: nil)
    #expect(old.revision == new.revision)
    #expect(old.version != new.version)
    await #expect(throws: SecretStoreError.self) {
      try await vault.remove(key, expectedVersion: old.version)
    }
    #expect(try await vault.load(key) == .available(new))
  }

}

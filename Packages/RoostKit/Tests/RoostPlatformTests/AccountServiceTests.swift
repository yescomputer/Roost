import CryptoKit
import Foundation
import ImageIO
import RoostContracts
import RoostCredentials
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostTestSupport
import RoostText
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform
@testable import RoostSynthetic

@MainActor struct AccountServiceTests {
  #if DEBUG
    @Test(arguments: [false, true])
    func defaultDebugStartupPreservesAnotherNamespacesWebSession(applicationPolicy: Bool)
      async throws
    {
      let f = try await Fixture.make()
      let first = try await f.signIn("100001")
      let owner = try #require(f.service.current?.accounts.first?.reference)
      let database = try await PersistenceActor.open(inMemory: true)
      let vault = CredentialVault(store: TestSecrets())
      let pointer = ActiveAccountPointer.inMemory()
      let other =
        if applicationPolicy {
          AccountService(
            persistence: database, vault: vault, pointer: pointer, webContexts: f.contexts,
            ownsAllWebContexts: WebContextCleanupPolicy.ownsAllStores(hasIsolatedNamespace: false))
        } else {
          AccountService(
            persistence: database, vault: vault, pointer: pointer, webContexts: f.contexts)
        }
      try await other.start()
      // Native session readiness can survive even when another namespace erased its WebKit data.
      let request = try await f.service.beginRequest(owner: owner)
      #expect(request.lease.credential.account == owner)
      await f.service.finishRequest(request)
      #expect(f.service.webContext(for: owner) == first.contextID)
      #expect(f.contexts.contexts.contains(first.contextID))
      #expect(f.contexts.removed.isEmpty)
    }
  #endif

  @Test func exclusiveOwnerDefersOrphanWebContextSweepUntilPostReadyAndProtectsInFlightLogins()
    async throws
  {
    let f = try await Fixture.make()
    let first = try await f.signIn("100001")
    let orphan = UUID()
    f.contexts.contexts.insert(orphan)
    let restarted = AccountService(
      persistence: f.store, vault: f.vault, pointer: f.pointer, webContexts: f.contexts,
      ownsAllWebContexts: true)
    // F7: `start()` reaches ready without enumerating or deleting global orphan WebKit stores.
    try await restarted.start()
    #expect(f.contexts.removed.isEmpty)
    #expect(f.contexts.contexts.contains(orphan))

    // A login started after ready must be protected when the deferred sweep runs.
    let inFlight = try await restarted.beginLogin(target: nil)
    f.contexts.contexts.insert(inFlight.contextID)
    await restarted.sweepOrphanWebContextsIfNeeded()
    #expect(f.contexts.contexts == [first.contextID, inFlight.contextID])
    #expect(f.contexts.removed == [orphan])
  }

  /// Guards F7: a slow or blocked `WebContextStore` enumeration/removal must never stall `start()`.
  @Test func startupCompletesImmediatelyEvenWhenWebContextCleanupWouldPause() async throws {
    @MainActor final class PausableWebContexts: WebContextStore {
      var identifierCalls = 0
      var removeCalls = 0
      func identifiers() async -> [UUID] {
        identifierCalls += 1
        try? await Task.sleep(for: .seconds(60))
        return []
      }
      func remove(_ contextID: UUID) async throws {
        removeCalls += 1
        try? await Task.sleep(for: .seconds(60))
      }
    }
    let f = try await Fixture.make()
    let pausable = PausableWebContexts()
    let service = AccountService(
      persistence: f.store, vault: f.vault, pointer: f.pointer, webContexts: pausable,
      ownsAllWebContexts: true)
    try await service.start()
    #expect(pausable.identifierCalls == 0)
    #expect(pausable.removeCalls == 0)
  }

  @Test func lateLoginAfterSelectionCannotChangeEitherSavedCredential() async throws {
    let f = try await Fixture.make()
    let first = try await f.signIn("100001")
    let second = try await f.signIn("100002")
    let firstKey = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: first.contextID)
    let secondKey = SecretKey(
      account: AccountID(userID: "100002"), audience: .xWeb, mode: .cookie,
      contextID: second.contextID)
    let firstBefore = try await f.vault.load(firstKey)
    let secondBefore = try await f.vault.load(secondKey)
    let late = try await f.service.beginLogin(target: AccountID(userID: "100001"))
    try await f.service.select(AccountID(userID: "100001"))
    try await f.service.select(AccountID(userID: "100002"))
    await #expect(throws: (any Error).self) {
      try await f.service.completeLogin(f.candidate("100001"), lease: late)
    }
    #expect(try await f.vault.load(firstKey) == firstBefore)
    #expect(try await f.vault.load(secondKey) == secondBefore)
    #expect(f.service.current?.activeAccount == AccountID(userID: "100002"))
    #expect(try await f.store.pendingLogins().isEmpty)
  }

  @Test func test_SESSION_03_twoAccountsRestoreAndSwitchWithoutLosingCredentials() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    try await f.signIn("100002")
    try await f.service.select(AccountID(userID: "100001"))
    let restored = try await f.restart()
    #expect(restored.current?.accounts.count == 2)
    #expect(restored.current?.accounts.allSatisfy { $0.status == .ready } == true)
    #expect(restored.current?.activeAccount == AccountID(userID: "100001"))
    #expect(try await f.store.loadAccounts().accounts.count == 2)
  }

  @Test func test_SESSION_01_cancelledLoginNeverWritesToKeychainOrDatabase() async throws {
    let f = try await Fixture.make()
    let lease = try await f.service.beginLogin()
    f.contexts.contexts.insert(lease.contextID)
    await f.service.endLogin(lease)
    await #expect(throws: (any Error).self) {
      try await f.service.completeLogin(f.candidate("100001"), lease: lease)
    }
    #expect(try await f.store.loadAccounts().accounts.isEmpty)
    #expect(try await f.store.pendingLogins().isEmpty)
    #expect(f.contexts.removed == [lease.contextID])
  }

  @Test func failedCredentialSavePreservesExistingAccountAndCleansJournal() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let old = try #require(try await f.store.loadAccounts().accounts.first)
    let lease = try await f.service.beginLogin(target: old.registration.id)
    await f.secrets.failNextWrite()
    await #expect(throws: (any Error).self) {
      try await f.service.completeLogin(f.candidate("100001"), lease: lease)
    }
    #expect(try await f.store.loadAccounts().accounts == [old])
    #expect(try await f.store.pendingLogins().isEmpty)
    let restored = try await f.restart()
    #expect(restored.current?.accounts.first?.status == .ready)
  }

  @Test func savingExcludesSelectionAndSceneTeardownDoesNotAbandonTheCommit() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let lease = try await f.service.beginLogin()
    let gate = SaveGate()
    await f.secrets.pauseNextWrite(gate)
    let save = Task { try await f.service.completeLogin(f.candidate("100002"), lease: lease) }
    await gate.waitForEntry()
    #expect(f.service.isMutating)
    await #expect(throws: AccountServiceError.self) {
      try await f.service.select(AccountID(userID: "100001"))
    }
    await f.service.endLogin(lease)
    await gate.open()
    try await save.value
    #expect(f.service.current?.accounts.count == 2)
    #expect(try await f.store.pendingLogins().isEmpty)
  }

  @Test func test_SESSION_06_failedRemovalResumesAfterRestartAndPreservesOtherAccount() async throws
  {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    try await f.signIn("100002")
    f.contexts.failRemoval = true
    await #expect(throws: (any Error).self) {
      try await f.service.remove(AccountID(userID: "100002"))
    }
    #expect(try await f.store.pendingRemovals().count == 1)
    f.contexts.failRemoval = false
    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.map(\.id) == [AccountID(userID: "100001")])
    #expect(restarted.current?.accounts.first?.status == .ready)
    #expect(try await f.store.pendingRemovals().isEmpty)
  }

  @Test func installedButUncommittedLoginIsRolledBackOnStartup() async throws {
    let f = try await Fixture.make()
    let context = UUID()
    let account = AccountID(userID: "100001")
    let reference = AccountRef(id: account, sessionGeneration: 1)
    let jar = CookieJar(account: reference)
    let candidate = try f.candidate(account.userID)
    let credential = try await jar.merge(
      candidate.cookies, from: candidate.sourceURL, expected: jar.currentReference())
    try await f.store.beginLogin(account: account, contextID: context)
    let key = SecretKey(account: account, audience: .xWeb, mode: .cookie, contextID: context)
    let stored = try await f.vault.save(
      JSONEncoder().encode(
        WebSessionPayload(cookieJar: await jar.snapshot(), profile: candidate.profile)), for: key,
      expectedVersion: nil)
    try await f.store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account, loginContextID: context),
        credential: credential, vaultVersion: stored.version))
    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.isEmpty == true)
    #expect(try await f.vault.load(key) == .missing)
    #expect(try await f.store.pendingLogins().isEmpty)
  }

  @Test func committedLoginSurvivesDelayedOldContextCleanup() async throws {
    let f = try await Fixture.make()
    let old = try await f.signIn("100001")
    f.contexts.failRemoval = true
    let next = try await f.signIn("100001")
    #expect(f.service.hasPendingCleanup)
    #expect(try await f.store.pendingLogins().first?.phase == .committed)
    f.contexts.failRemoval = false
    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.first?.registration.loginContextID == next.contextID)
    #expect(restarted.current?.accounts.first?.status == .ready)
    #expect(f.contexts.removed.contains(old.contextID))
    #expect(!f.contexts.removed.contains(next.contextID))
  }

  @Test func test_SESSION_02_badCredentialDoesNotDisableAnotherRestoredAccount() async throws {
    let f = try await Fixture.make()
    let first = try await f.signIn("100001")
    try await f.signIn("100002")
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: first.contextID)
    let old = await f.secrets.read(key)
    try await f.secrets.replace(key, expected: old, value: Data("corrupt".utf8))
    let restarted = try await f.restart()
    #expect(
      restarted.current?.accounts.first { $0.id.userID == "100001" }?.status
        == .recoverableInvalidSession)
    #expect(restarted.current?.accounts.first { $0.id.userID == "100002" }?.status == .ready)
    try await restarted.remove(AccountID(userID: "100001"))
    #expect(restarted.current?.accounts.map(\.id) == [AccountID(userID: "100002")])
  }

  @Test func test_NET_07_userAgentCacheDistinguishesRuntimeFallbackAndExpiration() async throws {
    let cache = BrowserProfileCache(lifetime: 10)
    let context = UUID()
    let now = Date(timeIntervalSince1970: 100)
    var calls = 0
    let first = try await cache.profile(contextID: context, acceptLanguage: "en", now: now) {
      calls += 1
      return "Runtime/1"
    }
    let hit = try await cache.profile(
      contextID: context, acceptLanguage: "en", now: now.addingTimeInterval(1)
    ) {
      calls += 1
      return "Runtime/2"
    }
    let refreshed = try await cache.profile(
      contextID: context, acceptLanguage: "en", now: now.addingTimeInterval(11)
    ) {
      calls += 1
      return "Runtime/2"
    }
    #expect(
      first.source == .runtime && hit.source == .cached
        && refreshed.profile.userAgent == "Runtime/2")
    #expect(calls == 2)
    let fallback = try await cache.profile(contextID: UUID(), acceptLanguage: "en", now: now) {
      throw AccountServiceError.notReady
    }
    #expect(fallback.source == .fallback)
    #expect(fallback.profile.source == .fallback)
    // Without Safari's tokens X sends the sign-in to Safari, so the fallback carries them too.
    #expect(fallback.profile.userAgent.hasSuffix("Version/26.0 Mobile/15E148 Safari/604.1"))
  }

  @Test func loginAgentsTakeSafarisMobileFormForTheRunningSystem() {
    #expect(
      SafariUserAgent.applicationName(systemVersion: "26.1")
        == "Version/26.1 Mobile/15E148 Safari/604.1")
    #expect(SafariUserAgent.applicationName(systemVersion: "26.1.2").hasPrefix("Version/26.1 "))
    #expect(SafariUserAgent.applicationName(systemVersion: "26").hasPrefix("Version/26.0 "))
    #expect(SafariUserAgent.applicationName(systemVersion: "").hasPrefix("Version/26.0 "))
    #expect(SafariUserAgent.applicationName(systemVersion: "27.0").hasPrefix("Version/27.0 "))
  }
  @Test func accountBoundImagesDoNotSendSessionCookiesAndRejectPreviousOwner() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let authorization = AccountImageAuthorization(service: f.service)
    let value = try await authorization.request(
      url: #require(URL(string: "https://pbs.twimg.com/media/fixture.jpg")), access: .account(owner)
    )
    #expect(value.credential?.account == owner)
    #expect(value.request.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(value.request.value(forHTTPHeaderField: "Authorization") == nil)
    // A routine switch keeps the owner's session and its account-bound images.
    try await f.signIn("100002")
    try await authorization.validate(.account(owner), credential: value.credential)
    // Signing in to the same account again replaces the session the image belonged to.
    try await f.signIn("100001")
    await #expect(throws: OwnershipError.self) {
      try await authorization.validate(.account(owner), credential: value.credential)
    }
  }

}

@MainActor struct AccountRequestTests {
  private let url = URL(string: "https://x.com/i/api/graphql/fixture/Probe")!
  private let body = Data(#"{"data":{"items":[]}}"#.utf8)

  private func endpoint(action: RequestAction = .read) throws -> PipelineEndpoint {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    return try PipelineEndpoint(
      key: EndpointKey(
        contractID: "XGQL-053", channel: .web, operationID: "fixture", path: nil,
        encoding: .getJSON, profileVersion: 1),
      sourceDigest: "fixture", baseURL: url, method: action == .read ? "GET" : "POST",
      action: action, idempotent: action == .read,
      graphQL: true, requiredRoots: ["items"], maximumBytes: 4096,
      timeout: TimeoutProfile(name: "fixture", idleSeconds: 5, overall: .seconds(30)),
      headers: HeaderProfile.browser(
        BrowserProfile(userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        origins: origins),
      redirects: RedirectPolicy(allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1))
  }

  private func pipeline(
    _ transport: any HTTPTransport, clock: any RequestClock = MonotonicRequestClock()
  ) throws -> RequestPipeline {
    return RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock, gate: OpenGate(),
      random: { 0.5 })
  }

  /// Runs one read through the real pipeline and returns the lease that reached the commit.
  private func read(
    _ service: AccountService, owner: AccountRef, transport: ScriptedTransport
  ) async throws -> RequestLease? {
    let request = try await service.beginRequest(owner: owner)
    defer { Task { await service.finishRequest(request) } }
    let committed = Mutex<RequestLease?>(nil)
    _ = try await pipeline(transport).execute(
      endpoint: endpoint(),
      context: service.pipelineContext(for: request, bearer: "SYNTHETIC"),
      buildRequest: { [url] in URLRequest(url: url) },
      decode: { envelope in envelope.data ?? .null },
      commit: { _, lease in
        guard let lease else { throw OwnershipError.superseded }
        try await service.validateRequest(SessionRequest(lease: lease, scope: .page))
        committed.withLock { $0 = lease }
      })
    return committed.withLock { $0 }
  }

  private func payload(_ f: Fixture, _ id: String, context: UUID) async throws -> (
    StoredCredential, WebSessionPayload
  ) {
    let key = SecretKey(
      account: AccountID(userID: id), audience: .xWeb, mode: .cookie, contextID: context)
    guard case .available(let stored) = try await f.vault.load(key) else {
      throw AccountServiceError.notReady
    }
    return (stored, try JSONDecoder().decode(WebSessionPayload.self, from: stored.payload))
  }

  @Test func test_NET_02_rotatedCookiesPersistAndFeedTheNextRequestAfterRestart() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let first = ScriptedTransport([
      NetworkResponse(
        url: url, status: 200,
        headers: ["Set-Cookie": "ct0=SYNTHETIC-CSRF-B; Domain=.x.com; Path=/; Secure"], body: body)
    ])
    let committed = try #require(try await read(f.service, owner: owner, transport: first))
    // The rotation is stored as revision 2; the session's own credential keeps revision 1.
    #expect(committed.credential.revision == 1)
    let sent = try #require(await first.sent.first)
    #expect(sent.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC")
    let (stored, payload) = try await payload(f, "100001", context: login.contextID)
    #expect(stored.revision == 2 && payload.cookieJar.revision == 2)
    let metadata = try #require(try await f.store.loadAccounts().accounts.first)
    #expect(metadata.credential.revision == 2 && metadata.vaultVersion == stored.version)

    let restarted = try await f.restart()
    let restoredOwner = try #require(restarted.current?.accounts.first?.reference)
    let second = ScriptedTransport([NetworkResponse(url: url, status: 200, body: body)])
    let lease = try #require(try await read(restarted, owner: restoredOwner, transport: second))
    #expect(lease.credential.revision == 2)
    let next = try #require(await second.sent.first)
    #expect(next.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF-B")
    #expect(next.value(forHTTPHeaderField: "Cookie")?.contains("ct0=SYNTHETIC-CSRF-B") == true)
    #expect(next.value(forHTTPHeaderField: "Cookie")?.contains("ct0=SYNTHETIC-CSRF;") == false)
  }

  @Test func vaultCommitAheadOfMetadataRollsForwardOnLaunch() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let (stored, payload) = try await payload(f, "100001", context: login.contextID)
    // Simulates a crash after the vault write and before the metadata update.
    let jar = try CookieJar(restoring: payload.cookieJar)
    try await jar.merge(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-B", domain: ".x.com")],
      from: #require(URL(string: "https://x.com/home")), expected: jar.currentReference())
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: login.contextID)
    try await f.vault.save(
      JSONEncoder().encode(
        WebSessionPayload(cookieJar: await jar.snapshot(), profile: payload.profile)),
      for: key, expectedVersion: stored.version)

    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.first?.status == .ready)
    let metadata = try #require(try await f.store.loadAccounts().accounts.first)
    #expect(metadata.credential.revision == 2 && metadata.vaultVersion.revision == 2)
    let owner = try #require(restarted.current?.accounts.first?.reference)
    let request = try await restarted.beginRequest(owner: owner)
    #expect(request.lease.credential.revision == 2)
    // Metadata can only move forwards: replaying the older revision is rejected.
    await #expect(throws: PersistenceError.self) {
      try await f.store.advanceCredential(
        account: AccountID(userID: "100001"), contextID: login.contextID,
        credential: CredentialRef(
          account: metadata.credential.account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: stored.version)
    }
  }

  /// A session that cannot restore names the step it stopped at, so an expired sign-in can be
  /// told apart from damaged storage; an expired or missing `ct0` with a valid `auth_token`
  /// restores ready so runtime recovery can refresh it without interrupting launch.
  @Test func failedRestoresNameTheStepTheyStoppedAt() async throws {
    let f = try await Fixture.make()
    let home = try #require(URL(string: "https://x.com/home"))
    func rotate(
      _ id: String, _ login: LoginLease, cookie: CookieRecord, at now: Date
    ) async throws {
      let (stored, payload) = try await payload(f, id, context: login.contextID)
      let jar = try CookieJar(restoring: payload.cookieJar)
      try await jar.merge([cookie], from: home, expected: jar.currentReference(), now: now)
      try await f.vault.save(
        JSONEncoder().encode(
          WebSessionPayload(cookieJar: await jar.snapshot(), profile: payload.profile)),
        for: SecretKey(
          account: AccountID(userID: id), audience: .xWeb, mode: .cookie,
          contextID: login.contextID),
        expectedVersion: stored.version)
    }
    let past = Date(timeIntervalSinceNow: -60)
    // An auth_token saved while still valid that has since expired.
    try await rotate(
      "100001", f.signIn("100001"),
      cookie: CookieRecord(
        name: "auth_token", value: "SYNTHETIC-AUTH-B", domain: ".x.com", expires: past),
      at: .distantPast)
    // An auth_token the server deleted.
    try await rotate(
      "100002", f.signIn("100002"),
      cookie: CookieRecord(name: "auth_token", value: "", domain: ".x.com", expires: past),
      at: Date())
    let damaged = try await f.signIn("100003")
    let key = SecretKey(
      account: AccountID(userID: "100003"), audience: .xWeb, mode: .cookie,
      contextID: damaged.contextID)
    let old = await f.secrets.read(key)
    try await f.secrets.replace(key, expected: old, value: Data("corrupt".utf8))
    // An expired ct0 and a deleted ct0 with valid auth_token still restore ready.
    try await rotate(
      "100004", f.signIn("100004"),
      cookie: CookieRecord(
        name: "ct0", value: "SYNTHETIC-CSRF-B", domain: ".x.com", expires: past),
      at: .distantPast)
    try await rotate(
      "100005", f.signIn("100005"),
      cookie: CookieRecord(name: "ct0", value: "", domain: ".x.com", expires: past),
      at: Date())

    let buffer = DiagnosticEventBuffer()
    let restarted = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    // The diagnostics page and export carry only the step names, never the account.
    let events = buffer.snapshot().events
    #expect(Set(events.map(\.stage)) == [.authTokenExpired, .signInCookiesMissing, .vaultCorrupt])
    #expect(events.allSatisfy { $0.event == .sessionRestoreFailed && $0.cause == nil })
    #expect(
      restarted.restoreFailures == [
        AccountID(userID: "100001"): .authTokenExpired,
        AccountID(userID: "100002"): .signInCookiesMissing,
        AccountID(userID: "100003"): .vaultCorrupt,
      ])
    let status = Dictionary(
      uniqueKeysWithValues: (restarted.current?.accounts ?? []).map { ($0.id.userID, $0) })
    #expect(status["100001"]?.diagnostic == .corruptCredential)
    #expect(status["100004"]?.status == .ready && status["100004"]?.diagnostic == nil)
    #expect(status["100005"]?.status == .ready && status["100005"]?.diagnostic == nil)
    let owner4 = try #require(status["100004"]?.reference)
    #expect(await !restarted.hasUsableCSRF(for: owner4, origin: home))
    let report = restarted.restoreReport()
    #expect(
      report.accounts.compactMap(\.failure).sorted() == [
        "authTokenExpired", "signInCookiesMissing", "vaultCorrupt",
      ])
    let encoded = try String(decoding: JSONEncoder().encode(report), as: UTF8.self)
    #expect(!encoded.contains("10000") && !encoded.contains("SYNTHETIC"))
  }

  /// Runtime expiry quarantines only the matching ready generation, records a failure event once,
  /// and clears after signing in again.
  @Test func markSessionExpiredRespectsGenerationAndClearsOnReSignIn() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let buffer = DiagnosticEventBuffer()
    let restarted = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    let owner = try #require(restarted.current?.accounts.first?.reference)
    let stale = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 99)

    #expect(await !restarted.markSessionExpired(stale, reason: .expiredToken))
    #expect(restarted.current?.accounts.first?.status == .ready)

    #expect(await restarted.markSessionExpired(owner, reason: .invalidCredentials))
    #expect(await !restarted.markSessionExpired(owner, reason: .expiredToken))
    #expect(restarted.current?.accounts.first?.status == .recoverableInvalidSession)
    #expect(restarted.restoreFailures == [owner.id: .authTokenExpired])
    let events = buffer.snapshot().events
    #expect(events.count == 1)
    #expect(events.first?.event == .sessionRecoveryFailed)
    #expect(events.first?.stage == .invalidCredentials)

    let lease = try await restarted.beginLogin(target: owner.id)
    f.contexts.contexts.insert(lease.contextID)
    try await restarted.completeLogin(f.candidate("100001"), lease: lease)
    #expect(restarted.current?.accounts.first?.status == .ready)
    #expect(restarted.restoreFailures.isEmpty)
  }

  /// Display name and username persisted onto an account's registration survive restarts and
  /// re-login so the account stays identifiable even when timeline caches are empty.
  @Test func persistedAccountIdentitySurvivesRestartAndReLogin() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    await f.service.updateAccountIdentity(
      for: owner, displayName: "  Ada Lovelace  ", username: "@ada")
    #expect(f.service.current?.accounts.first?.registration.displayName == "Ada Lovelace")
    #expect(f.service.current?.accounts.first?.registration.username == "ada")

    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.first?.registration.displayName == "Ada Lovelace")
    #expect(restarted.current?.accounts.first?.registration.username == "ada")

    // Re-signing in to the same account preserves its stored display name and username.
    let lease = try await restarted.beginLogin(target: AccountID(userID: "100001"))
    f.contexts.contexts.insert(lease.contextID)
    try await restarted.completeLogin(f.candidate("100001"), lease: lease)
    #expect(restarted.current?.accounts.first?.registration.displayName == "Ada Lovelace")
    #expect(restarted.current?.accounts.first?.registration.username == "ada")

    // Re-signing in to target 100001 with a different account is rejected with invalidIdentity.
    let wrongLease = try await restarted.beginLogin(target: AccountID(userID: "100001"))
    f.contexts.contexts.insert(wrongLease.contextID)
    await #expect(throws: SessionError.invalidIdentity) {
      try await restarted.completeLogin(f.candidate("100002"), lease: wrongLease)
    }
    #expect(restarted.current?.accounts.map(\.id) == [AccountID(userID: "100001")])
  }

  /// Signing in again replaces the session that failed to restore, so its reason no longer
  /// describes the account.
  @Test func signingInAgainClearsTheRestoreFailure() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: login.contextID)
    let old = await f.secrets.read(key)
    try await f.secrets.replace(key, expected: old, value: nil)

    let restarted = try await f.restart()
    #expect(restarted.restoreFailures == [AccountID(userID: "100001"): .vaultMissing])
    #expect(restarted.current?.accounts.first?.diagnostic == .corruptCredential)

    let lease = try await restarted.beginLogin(target: AccountID(userID: "100001"))
    f.contexts.contexts.insert(lease.contextID)
    try await restarted.completeLogin(f.candidate("100001"), lease: lease)
    #expect(restarted.restoreFailures.isEmpty)
    #expect(restarted.current?.accounts.first?.status == .ready)
  }

  /// A launch before the first unlock leaves the session waiting; once the keychain reads, the
  /// account becomes ready in place without signing in again. A session that turns out
  /// damaged asks to sign in again instead.
  @Test func sessionsTheKeychainWithheldRecoverAfterUnlock() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let damaged = try await f.signIn("100002")
    let key = SecretKey(
      account: AccountID(userID: "100002"), audience: .xWeb, mode: .cookie,
      contextID: damaged.contextID)
    let old = await f.secrets.read(key)
    try await f.secrets.replace(key, expected: old, value: nil)

    let keychain = LockableSecrets(base: f.secrets)
    let service = AccountService(
      persistence: f.store, vault: CredentialVault(store: keychain), pointer: f.pointer,
      webContexts: f.contexts, ownsAllWebContexts: false)
    try await service.start()
    func account(_ id: String) -> AccountSessionSnapshot? {
      service.current?.accounts.first { $0.id.userID == id }
    }
    #expect(account("100001")?.diagnostic == .credentialUnavailable)
    #expect(account("100002")?.diagnostic == .credentialUnavailable)

    // Still locked: nothing changes and nothing is lost.
    await service.retryUnavailableSessions()
    #expect(account("100001")?.diagnostic == .credentialUnavailable)

    await keychain.unlock()
    await service.retryUnavailableSessions()
    #expect(account("100001")?.status == .ready && account("100001")?.diagnostic == nil)
    #expect(account("100002")?.diagnostic == .corruptCredential)
    #expect(service.restoreFailures == [AccountID(userID: "100002"): .vaultMissing])
    try await service.select(AccountID(userID: "100001"))
    let owner = try #require(account("100001")?.reference)
    _ = try await service.beginRequest(owner: owner)
  }

  @Test func rotationsOfOneSessionPersistInOrderWithoutSupersedingItsRequests() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let source = try #require(URL(string: "https://x.com/home"))
    let first = try await f.service.beginRequest(owner: owner)
    let second = try await f.service.beginRequest(owner: owner)
    try await f.service.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-B", domain: ".x.com")], from: source,
      request: first)
    try await f.service.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-C", domain: ".x.com")], from: source,
      request: second)
    try await f.service.validateRequest(first)
    try await f.service.validateRequest(second)
    let (_, payload) = try await payload(f, "100001", context: login.contextID)
    #expect(payload.cookieJar.revision == 3)
    #expect(payload.cookieJar.cookies.first { $0.name == "ct0" }?.value == "SYNTHETIC-CSRF-C")
    await f.service.finishRequest(first)
    await f.service.finishRequest(second)
  }

  /// Routine cookies (and Set-Cookie for another origin) never write the Keychain or metadata;
  /// they are still sent on the session's next request.
  @Test func routineCookiesAreAbsorbedWithoutPersistingOrSupersedingRequests() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let source = try #require(URL(string: "https://x.com/home"))
    let (_, before) = try await payload(f, "100001", context: login.contextID)
    let writes = await f.secrets.writes
    let request = try await f.service.beginRequest(owner: owner)
    try await f.service.commitCookies(
      [
        CookieRecord(name: "guest_id", value: "SYNTHETIC-GUEST", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
        CookieRecord(name: "foreign", value: "SYNTHETIC-FOREIGN", domain: ".fixture.invalid"),
      ], from: source, request: request)
    try await f.service.validateRequest(request)
    await f.service.finishRequest(request)
    #expect(await f.secrets.writes == writes)
    let (_, after) = try await payload(f, "100001", context: login.contextID)
    #expect(after.cookieJar == before.cookieJar)
    let metadata = try #require(try await f.store.loadAccounts().accounts.first)
    #expect(metadata.credential.revision == before.cookieJar.revision)
    let next = ScriptedTransport([NetworkResponse(url: url, status: 200, body: body)])
    _ = try await read(f.service, owner: owner, transport: next)
    let cookie = try #require(await next.sent.first?.value(forHTTPHeaderField: "Cookie"))
    #expect(cookie.contains("guest_id=SYNTHETIC-GUEST") && !cookie.contains("foreign="))
  }

  @Test func switchedPageRequestCannotRotateButBackgroundWorkStaysInItsPartition() async throws {
    let f = try await Fixture.make()
    let firstLogin = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let page = try await f.service.beginRequest(owner: owner)
    let secondLogin = try await f.signIn("100002")
    let (_, secondBefore) = try await payload(f, "100002", context: secondLogin.contextID)
    let source = try #require(URL(string: "https://x.com/home"))
    await #expect(throws: (any Error).self) {
      try await f.service.commitCookies(
        [CookieRecord(name: "ct0", value: "LATE", domain: ".x.com")], from: source, request: page)
    }
    let (_, firstAfterLate) = try await payload(f, "100001", context: firstLogin.contextID)
    #expect(firstAfterLate.cookieJar.revision == 1)
    await #expect(throws: (any Error).self) { try await f.service.beginRequest(owner: owner) }

    let background = try await f.service.beginRequest(owner: owner, scope: .background)
    try await f.service.commitCookies(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-B", domain: ".x.com")], from: source,
      request: background)
    let (_, firstAfter) = try await payload(f, "100001", context: firstLogin.contextID)
    #expect(firstAfter.cookieJar.cookies.first { $0.name == "ct0" }?.value == "SYNTHETIC-CSRF-B")
    let (_, secondAfter) = try await payload(f, "100002", context: secondLogin.contextID)
    #expect(secondAfter.cookieJar == secondBefore.cookieJar)
    #expect(f.service.current?.activeAccount == AccountID(userID: "100002"))
    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.allSatisfy { $0.status == .ready } == true)
  }
}

extension AccountRequestTests {
  private actor ConcurrentCookieTransport: HTTPTransport {
    private(set) var sent: [URLRequest] = []
    private var counts: [String: Int] = [:]
    private var pending: [String: CheckedContinuation<NetworkResponse, Never>] = [:]
    private var waiting: [(Int, CheckedContinuation<Void, Never>)] = []
    func waitForRequests(_ count: Int) async {
      guard sent.count < count else { return }
      await withCheckedContinuation { waiting.append((count, $0)) }
    }
    func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      let url = try #require(request.url)
      let consumer = try #require(
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
          .first { $0.name == "consumer" }?.value)
      sent.append(request)
      counts[consumer, default: 0] += 1
      for (count, continuation) in waiting where sent.count >= count { continuation.resume() }
      waiting.removeAll { sent.count >= $0.0 }
      if counts[consumer] == 1 {
        return await withCheckedContinuation { pending[consumer] = $0 }
      }
      return answer(url: url, cookie: "SYNTHETIC-CSRF-C", value: "fresh-" + consumer)
    }
    func release(_ consumer: String, cookie: String? = nil, value: String = "obsolete") throws {
      let removed = pending.removeValue(forKey: consumer)
      let continuation = try #require(removed)
      let url = try #require(
        sent.last { request in
          request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?
            .contains { $0.name == "consumer" && $0.value == consumer } == true
        }?.url)
      continuation.resume(returning: answer(url: url, cookie: cookie, value: value))
    }
    private func answer(url: URL, cookie: String?, value: String) -> NetworkResponse {
      NetworkResponse(
        url: url, status: 200,
        headers: cookie.map { ["Set-Cookie": "ct0=" + $0 + "; Domain=.x.com; Path=/; Secure"] }
          ?? [:],
        body: Data((#"{"data":{"items":[""# + value + #""]}}"#).utf8))
    }
  }
  private func controlledRead(
    _ f: Fixture, owner: AccountRef, transport: ConcurrentCookieTransport, consumer: String,
    action: RequestAction = .read, capturedRequest: SessionRequest? = nil,
    observed: (@Sendable (NetworkResponse) -> Void)? = nil,
    clock: any RequestClock = MonotonicRequestClock()
  ) async throws -> (JSONValue, RequestLease) {
    let request: SessionRequest
    if let capturedRequest {
      request = capturedRequest
    } else {
      request = try await f.service.beginRequest(owner: owner)
    }
    let committed = Mutex<RequestLease?>(nil)
    let endpoint = try endpoint(action: action)
    var components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
    components.queryItems = [URLQueryItem(name: "consumer", value: consumer)]
    let target = try #require(components.url)
    do {
      let value = try await pipeline(transport, clock: clock).execute(
        endpoint: endpoint,
        context: f.service.pipelineContext(
          for: request, bearer: "SYNTHETIC", observeResponse: observed),
        buildRequest: {
          var request = URLRequest(url: target)
          request.httpMethod = endpoint.method
          return request
        }, decode: { $0.data ?? .null },
        commit: { _, lease in
          guard let lease else { throw OwnershipError.superseded }
          try await f.service.validateRequest(SessionRequest(lease: lease, scope: .page))
          committed.withLock { $0 = lease }
        })
      await f.service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      return (value, try #require(committed.withLock { $0 }))
    } catch {
      await f.service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      throw error
    }
  }
  private func rotate(_ f: Fixture, owner: AccountRef, value: String) async throws {
    let request = try await f.service.beginRequest(owner: owner)
    do {
      try await f.service.commitCookies(
        [CookieRecord(name: "ct0", value: value, domain: ".x.com")], from: url, request: request)
    } catch {
      await f.service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      throw error
    }
    await f.service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
  }

  /// A Cookie rotation keeps every request of the session; lifecycle changes still end them.
  @Test(arguments: ["rotate", "replace", "remove", "quarantine", "finish"])
  func cookieRotationKeepsRequestsButLifecycleChangesEndThem(change: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let fence = try await f.service.beginRequest(owner: owner, scope: .background)
    try await rotate(f, owner: owner, value: "SYNTHETIC-CSRF-B")
    try await f.service.validateRequest(fence)
    switch change {
    case "replace": try await f.signIn("100001")
    case "remove": try await f.service.remove(owner.id)
    case "quarantine": await f.service.registry.quarantine(owner.id, diagnostic: .corruptCredential)
    case "finish": await f.service.finishRequest(fence)
    default: break
    }
    if change == "rotate" {
      try await f.service.validateRequest(fence)
      await f.service.finishRequest(fence)
    } else {
      await #expect(throws: OwnershipError.self) { try await f.service.validateRequest(fence) }
    }
  }

  @Test func concurrentResponseRotationsBothCommitWithoutARepeatedRequest() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ConcurrentCookieTransport()
    let a = Task { try await controlledRead(f, owner: owner, transport: transport, consumer: "a") }
    let b = Task { try await controlledRead(f, owner: owner, transport: transport, consumer: "b") }
    await transport.waitForRequests(2)
    try await transport.release("a", cookie: "SYNTHETIC-CSRF-B", value: "first")
    let first = try await a.value
    try await transport.release("b", cookie: "SYNTHETIC-CSRF-C", value: "second")
    let second = try await b.value
    #expect(first.0 == .object(["items": .array([.string("first")])]))
    #expect(second.0 == .object(["items": .array([.string("second")])]))
    #expect(first.1.credential.revision == 1 && second.1.credential.revision == 1)
    let sent = await transport.sent
    #expect(sent.count == 2)
    #expect(sent.allSatisfy { $0.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF" })
    let (stored, persisted) = try await payload(f, "100001", context: login.contextID)
    #expect(stored.revision == 3 && persisted.cookieJar.revision == 3)
    #expect(persisted.cookieJar.cookies.first { $0.name == "ct0" }?.value == "SYNTHETIC-CSRF-C")
    #expect(await f.secrets.writes == 3)  // Login and the two authentication rotations.
    let restarted = try await f.restart()
    #expect(restarted.current?.accounts.first?.status == .ready)
  }

  /// A rotation by another request neither supersedes an in-flight request nor repeats it.
  @Test(arguments: [RequestAction.read, .write])
  func aRotationWhileARequestIsInFlightKeepsItWithoutARepeat(action: RequestAction) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ConcurrentCookieTransport()
    let work = Task {
      try await controlledRead(f, owner: owner, transport: transport, consumer: "a", action: action)
    }
    await transport.waitForRequests(1)
    try await rotate(f, owner: owner, value: "SYNTHETIC-CSRF-B")
    try await transport.release("a", cookie: "SYNTHETIC-CSRF-C", value: "kept")
    #expect(try await work.value.0 == .object(["items": .array([.string("kept")])]))
    #expect(await transport.sent.count == 1)
  }

  @Test(arguments: ["switch", "replace", "remove", "quarantine", "finish", "cancel"])
  func lifecycleChangesAndCancellationEndAnInFlightRead(change: String) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let transport = ConcurrentCookieTransport()
    let captured = try await f.service.beginRequest(owner: owner)
    let work = Task {
      try await controlledRead(
        f, owner: owner, transport: transport, consumer: "a", capturedRequest: captured)
    }
    await transport.waitForRequests(1)
    try await rotate(f, owner: owner, value: "SYNTHETIC-CSRF-B")
    switch change {
    case "switch": try await f.signIn("100002")
    case "replace": try await f.signIn("100001")
    case "remove": try await f.service.remove(owner.id)
    case "quarantine": await f.service.registry.quarantine(owner.id, diagnostic: .corruptCredential)
    case "finish": await f.service.finishRequest(captured)
    default: work.cancel()
    }
    try await transport.release("a", cookie: "SYNTHETIC-STALE")
    do {
      _ = try await work.value
      Issue.record("A lifecycle change cannot be recovered")
    } catch RequestFailure.superseded {
      #expect(change != "cancel")
    } catch RequestFailure.cancelled {
      #expect(change == "cancel")
    }
    #expect(await transport.sent.count == 1)
  }

  @Test func commitWaitersCancelIndependentlyWhileTheVaultWriteRemainsHeld() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    var requests: [SessionRequest] = []
    for _ in 0..<3 { requests.append(try await f.service.beginRequest(owner: owner)) }
    let held = SaveGate()
    await f.secrets.pauseNextWrite(held)
    let a = Task {
      try await f.service.commitCookies(
        [CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-B", domain: ".x.com")],
        from: url, request: requests[0])
    }
    await held.waitForEntry()
    let began = AsyncStream<Void>.makeStream()
    var entries = began.stream.makeAsyncIterator()
    let b = Task { @MainActor in
      began.continuation.yield(())
      return try await f.service.commitCookies(
        [CookieRecord(name: "ct0", value: "SYNTHETIC-STALE-B", domain: ".x.com")],
        from: url, request: requests[1])
    }
    let c = Task { @MainActor in
      began.continuation.yield(())
      return try await f.service.commitCookies(
        [CookieRecord(name: "ct0", value: "SYNTHETIC-STALE-C", domain: ".x.com")],
        from: url, request: requests[2])
    }
    _ = await entries.next()
    _ = await entries.next()
    b.cancel()
    await #expect(throws: CancellationError.self) { try await b.value }
    #expect(await f.secrets.writes == 2)  // The waiter never entered Keychain, and A is still held.
    await held.open()
    try await a.value
    // The remaining waiter commits after A, in order, without superseding anything.
    try await c.value
    #expect(await f.secrets.writes == 3)
    let (_, persisted) = try await payload(f, "100001", context: login.contextID)
    #expect(persisted.cookieJar.cookies.first { $0.name == "ct0" }?.value == "SYNTHETIC-STALE-C")
    for request in requests {
      await f.service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
    }
  }

  @Test func aDeliveryStaysValidAcrossARotationUntilItsRequestEnds() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    let request = try await f.service.beginRequest(owner: owner)
    try await rotate(f, owner: owner, value: "SYNTHETIC-CSRF-B")
    try await f.service.validateRequest(request)
    await f.service.finishRequest(request)
    await #expect(throws: OwnershipError.superseded) {
      try await f.service.validateRequest(request)
    }
  }
}

@MainActor struct ChallengeRecoveryTests {
  private let api = URL(string: "https://x.com/i/api/graphql/fixture/Probe")!

  private func challenged() -> RequestFailure {
    .challenged(ChallengeSignal(url: api, status: 403, authMode: .cookie, credentialRevision: 1))
  }

  private func firstPage(_ coordinator: ChallengeCoordinator) async -> ChallengePresentation? {
    for await pending in await coordinator.presentations() where !pending.isEmpty {
      return pending.first
    }
    return nil
  }

  @Test func test_NET_18_completedVerificationRetriesOnceAndSavesOnlyClearance() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    #expect(f.service.webContext(for: owner) == login.contextID)
    let coordinator = ChallengeCoordinator()
    let attempts = Attempts()
    let failure = challenged()
    let work = Task {
      try await performWithChallengeRecovery(coordinator: coordinator, account: owner) {
        if await attempts.next() == 1 { throw failure }
        return 42
      }
    }
    let page = try #require(await firstPage(coordinator))
    #expect(page.page == URL(string: "https://x.com/") && page.account == owner)
    try await f.service.importChallengeCookies(
      [
        CookieRecord(name: "cf_clearance", value: "SYNTHETIC-CLEARANCE", domain: ".x.com"),
        CookieRecord(name: "ct0", value: "STALE-WEB-CSRF", domain: ".x.com"),
        CookieRecord(name: "cf_clearance", value: "OTHER", domain: ".twitter.com"),
      ], page: page.page, owner: owner)
    await coordinator.complete(page.id)
    #expect(try await work.value == 42)
    #expect(await attempts.count == 2)
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: login.contextID)
    guard case .available(let stored) = try await f.vault.load(key) else {
      Issue.record("Missing vault record")
      return
    }
    let cookies = try JSONDecoder().decode(WebSessionPayload.self, from: stored.payload).cookieJar
      .cookies
    #expect(cookies.first { $0.name == "cf_clearance" }?.value == "SYNTHETIC-CLEARANCE")
    #expect(cookies.first { $0.name == "ct0" }?.value == "SYNTHETIC-CSRF")
    #expect(!cookies.contains { $0.domain == "twitter.com" })
  }

  @Test func closedOrRepeatedChallengesAreReturnedWithoutFurtherAttempts() async throws {
    let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let coordinator = ChallengeCoordinator()
    let attempts = Attempts()
    let failure = challenged()
    let closed = Task {
      try await performWithChallengeRecovery(coordinator: coordinator, account: owner) {
        _ = await attempts.next()
        throw failure
      } as Int
    }
    let first = try #require(await firstPage(coordinator))
    await coordinator.cancel(first.id)
    await #expect(throws: ChallengeFailure(outcome: .cancelled)) { try await closed.value }
    #expect(await attempts.count == 1)

    let repeated = Task {
      try await performWithChallengeRecovery(coordinator: coordinator, account: owner) {
        _ = await attempts.next()
        throw failure
      } as Int
    }
    let second = try #require(await firstPage(coordinator))
    await coordinator.complete(second.id)
    do {
      _ = try await repeated.value
      Issue.record("A repeated challenge was hidden")
    } catch {
      guard case RequestFailure.challenged = error else {
        Issue.record("Wrong failure")
        return
      }
    }
    #expect(await attempts.count == 3)
  }

  @Test func replacedSessionCannotImportClearance() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    let owner = try #require(f.service.current?.accounts.first?.reference)
    try await f.signIn("100002")
    // A routine switch keeps the departed session; it is no longer shown, so it cannot import.
    #expect(f.service.webContext(for: owner) != nil)
    await #expect(throws: (any Error).self) {
      try await f.service.importChallengeCookies(
        [CookieRecord(name: "cf_clearance", value: "LATE", domain: ".x.com")],
        page: #require(URL(string: "https://x.com/")), owner: owner)
    }
    let key = SecretKey(
      account: AccountID(userID: "100001"), audience: .xWeb, mode: .cookie,
      contextID: login.contextID)
    guard case .available(let stored) = try await f.vault.load(key) else {
      Issue.record("Missing vault record")
      return
    }
    #expect(stored.revision == 1)
    // Account-confirmation completion without cf_clearance must enforce the same ownership.
    await #expect(throws: (any Error).self) {
      try await f.service.importChallengeCookies(
        [], page: #require(URL(string: "https://x.com/account/access")), owner: owner)
    }
    // Signing in to the same account again replaces the session and its verification context.
    try await f.signIn("100001")
    #expect(f.service.webContext(for: owner) == nil)
    await #expect(throws: (any Error).self) {
      try await f.service.importChallengeCookies(
        [], page: #require(URL(string: "https://x.com/account/access")), owner: owner)
    }
  }
}

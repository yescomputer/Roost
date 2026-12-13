import Foundation
import RoostContracts
import RoostCredentials
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform

private let syntheticBearer = "AAAAAAAAAAAAAAAAAAAAASYNTHETIC%3DSyntheticToken0123456789abcdef"
private let syntheticScriptURL = URL(
  string: "https://abs.twimg.com/responsive-web/client-web/main.0123abcd.js")!

private func syntheticHomeHTML(user: String = "100001") -> Data {
  let html =
    #"<html><head><script src=""# + syntheticScriptURL.absoluteString
    + #"" nonce="n"></script></head><body><script>window.__INITIAL_STATE__={"session":{"user_id":""#
    + user + #""}};window.__META_DATA__={};</script></body></html>"#
  return Data(html.utf8)
}

private func syntheticScriptData() -> Data {
  Data((#"x=1;F=()=>"Bearer "# + syntheticBearer + #"";"#).utf8)
}

private actor RoutingTransport: HTTPTransport {
  private let handle: @Sendable (URLRequest) async throws -> NetworkResponse
  private(set) var requests: [URLRequest] = []

  init(_ handle: @escaping @Sendable (URLRequest) async throws -> NetworkResponse) {
    self.handle = handle
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    requests.append(request)
    return try await handle(request)
  }
}

private actor RecoveryGate {
  private var arrived = 0
  private var arrivalWaiter: CheckedContinuation<Void, Never>?
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
  private var released = false

  func enter() async {
    arrived += 1
    arrivalWaiter?.resume()
    arrivalWaiter = nil
    if !released {
      await withCheckedContinuation { releaseWaiters.append($0) }
    }
  }

  func waitForArrival() async {
    if arrived > 0 { return }
    await withCheckedContinuation { arrivalWaiter = $0 }
  }

  func release() {
    released = true
    for waiter in releaseWaiters { waiter.resume() }
    releaseWaiters.removeAll()
  }

  var count: Int { arrived }
}

private actor StaticMaterial: WebClientMaterialProviding {
  func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial {
    WebClientMaterial(
      bearer: syntheticBearer, sessionUserID: owner.id.userID, scriptURL: syntheticScriptURL)
  }
  func discard(_ account: AccountID) async {}
}

private actor FakePages: WebClientPageLoading {
  private let load: @Sendable (AccountRef, BrowserProfile) async throws -> String
  private(set) var pageLoads = 0

  init(_ load: @escaping @Sendable (AccountRef, BrowserProfile) async throws -> String) {
    self.load = load
  }

  func homePage(owner: AccountRef, profile: BrowserProfile) async throws -> String {
    pageLoads += 1
    return try await load(owner, profile)
  }

  func script(_ url: URL, profile: BrowserProfile) async throws -> String {
    #"x=1;F=()=>"Bearer "# + syntheticBearer + #"";"#
  }
}

@MainActor struct SessionCredentialRecoveryTests {
  private let readURL = URL(string: "https://x.com/i/api/graphql/fixture/ReadProbe")!
  private let writeURL = URL(string: "https://x.com/i/api/graphql/fixture/WriteProbe")!
  private let homeURL = URL(string: "https://x.com/home")!
  private let okBody = Data(#"{"data":{"items":[]}}"#.utf8)

  private func profile() throws -> BrowserProfile {
    try BrowserProfile(userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime)
  }

  private func endpoint(url: URL, action: RequestAction = .read) throws -> PipelineEndpoint {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    return try PipelineEndpoint(
      key: EndpointKey(
        contractID: "XGQL-053", channel: .web, operationID: "fixture", path: nil,
        encoding: .getJSON, profileVersion: 1),
      sourceDigest: "fixture", baseURL: url, method: action == .read ? "GET" : "POST",
      action: action, idempotent: action == .read,
      graphQL: true, requiredRoots: ["items"], maximumBytes: 8192,
      timeout: TimeoutProfile(name: "fixture", idleSeconds: 5, overall: .seconds(30)),
      headers: HeaderProfile.browser(try profile(), origins: origins),
      redirects: RedirectPolicy(allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1))
  }

  private func openPipeline(_ transport: any HTTPTransport) throws -> RequestPipeline {
    let scheduler = try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20)
    return RequestPipeline(
      transport: transport, scheduler: scheduler, clock: MonotonicRequestClock(),
      gate: OpenGate(), random: { 0.5 })
  }

  private func expireCT0(_ f: Fixture, id: String, login: LoginLease) async throws {
    let key = SecretKey(
      account: AccountID(userID: id), audience: .xWeb, mode: .cookie, contextID: login.contextID)
    guard case .available(let stored) = try await f.vault.load(key) else {
      throw AccountServiceError.notReady
    }
    let decoded = try JSONDecoder().decode(WebSessionPayload.self, from: stored.payload)
    let jar = try CookieJar(restoring: decoded.cookieJar)
    let past = Date(timeIntervalSinceNow: -120)
    try await jar.merge(
      [CookieRecord(name: "ct0", value: "SYNTHETIC-EXPIRED", domain: ".x.com", expires: past)],
      from: homeURL, expected: jar.currentReference(), now: .distantPast)
    try await f.vault.save(
      JSONEncoder().encode(
        WebSessionPayload(cookieJar: await jar.snapshot(), profile: decoded.profile)),
      for: key, expectedVersion: stored.version)
  }

  private func makeSender(
    service: AccountService, pipeline: RequestPipeline, transport: any HTTPTransport
  ) -> LiveRequestSender {
    let pages = LiveWebClientPages(service: service, pipeline: pipeline, transport: transport)
    let webClient = WebClientMaterialCache(pages: pages)
    let recovery = SessionCredentialRecovery(service: service, webClient: webClient)
    return LiveRequestSender(
      service: service, pipeline: pipeline, webClient: StaticMaterial(), transactions: nil,
      credentialRecovery: recovery, responses: nil, report: nil)
  }

  /// An account with an expired `ct0` and valid `auth_token` launches ready, refreshes `ct0` via
  /// `https://x.com/home` (`Set-Cookie`) before dispatch, persists it, and completes the read.
  @Test func expiredCT0RecoversViaHomePageAndPersistsBeforeDispatch() async throws {
    let f = try await Fixture.make()
    let login = try await f.signIn("100001")
    try await expireCT0(f, id: "100001", login: login)

    let buffer = DiagnosticEventBuffer()
    let restarted = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    let owner = try #require(restarted.current?.accounts.first?.reference)
    #expect(restarted.current?.accounts.first?.status == .ready)
    #expect(await !restarted.hasUsableCSRF(for: owner, origin: homeURL))

    let transport = RoutingTransport { [homeURL, okBody] request in
      if request.url?.path == "/home" {
        #expect(request.value(forHTTPHeaderField: "x-csrf-token") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("auth_token=") == true)
        return NetworkResponse(
          url: homeURL, status: 200,
          headers: [
            "Content-Type": "text/html",
            "Set-Cookie": "ct0=SYNTHETIC-CSRF-FRESH; Domain=.x.com; Path=/; Secure",
          ],
          body: syntheticHomeHTML())
      }
      if request.url == syntheticScriptURL {
        return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
      }
      #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF-FRESH")
      return NetworkResponse(url: try #require(request.url), status: 200, body: okBody)
    }
    let sender = makeSender(
      service: restarted, pipeline: try openPipeline(transport), transport: transport)

    let value: Int = try await sender.send(
      try endpoint(url: readURL), bearer: .webClient, owner: owner, browser: try profile(),
      challengePolicy: .recoverAndReplay,
      record: { _, _ in },
      build: { [readURL] in URLRequest(url: readURL) },
      decode: { _ in 42 })

    #expect(value == 42)
    #expect(restarted.current?.accounts.first?.status == .ready)
    #expect(await restarted.hasUsableCSRF(for: owner, origin: homeURL))
    let events = buffer.snapshot().events
    #expect(events.contains { $0.event == .sessionRecoveryStarted && $0.stage == .missingCSRF })
    #expect(events.contains { $0.event == .sessionRecoverySucceeded && $0.stage == .missingCSRF })

    // Verify the rotated ct0 was persisted to Keychain for the next launch.
    let again = try await f.restart()
    let restoredOwner = try #require(again.current?.accounts.first?.reference)
    #expect(await again.hasUsableCSRF(for: restoredOwner, origin: homeURL))
  }

  /// Concurrent reads hitting HTTP 403 + code 353 share a single `https://x.com/home` refresh and
  /// both retry once with the rotated `ct0`.
  @Test func concurrent353FailuresCoalesceIntoSingleHomeRecoveryAndRetryBothReads() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let buffer = DiagnosticEventBuffer()
    let service = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    let owner = try #require(service.current?.accounts.first?.reference)

    let urlA = try #require(URL(string: "https://x.com/i/api/graphql/fixture/ReadProbeA"))
    let urlB = try #require(URL(string: "https://x.com/i/api/graphql/fixture/ReadProbeB"))
    let gate = RecoveryGate()
    let seenInitial = Mutex(Set<String>())
    let bothFailed = RecoveryGate()
    let readAttempts = Mutex(0)
    let homeAttempts = Mutex(0)
    let transport = RoutingTransport { [homeURL, okBody] request in
      if request.url?.path == "/home" {
        homeAttempts.withLock { $0 += 1 }
        await gate.enter()
        return NetworkResponse(
          url: homeURL, status: 200,
          headers: [
            "Content-Type": "text/html",
            "Set-Cookie": "ct0=SYNTHETIC-CSRF-ROTATED; Domain=.x.com; Path=/; Secure",
          ],
          body: syntheticHomeHTML())
      }
      if request.url == syntheticScriptURL {
        return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
      }
      readAttempts.withLock { $0 += 1 }
      if request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF" {
        let ready = seenInitial.withLock { paths -> Bool in
          if let path = request.url?.path { paths.insert(path) }
          return paths.count == 2
        }
        if ready { await bothFailed.release() }
        return NetworkResponse(
          url: try #require(request.url), status: 403,
          body: Data(#"{"errors":[{"code":353,"message":"csrf mismatch"}]}"#.utf8))
      }
      #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF-ROTATED")
      return NetworkResponse(url: try #require(request.url), status: 200, body: okBody)
    }
    let sender = makeSender(
      service: service, pipeline: try openPipeline(transport), transport: transport)
    let epA = try endpoint(url: urlA)
    let epB = try endpoint(url: urlB)
    let browser = try profile()

    let first = Task {
      try await sender.send(
        epA, bearer: .webClient, owner: owner, browser: browser,
        challengePolicy: .recoverAndReplay,
        record: { _, _ in },
        build: { URLRequest(url: urlA) },
        decode: { _ in 1 })
    }
    let second = Task {
      try await sender.send(
        epB, bearer: .webClient, owner: owner, browser: browser,
        challengePolicy: .recoverAndReplay,
        record: { _, _ in },
        build: { URLRequest(url: urlB) },
        decode: { _ in 2 })
    }

    await bothFailed.enter()
    await gate.waitForArrival()
    await gate.release()

    let results = try await (first.value, second.value)
    #expect(results == (1, 2))
    #expect(homeAttempts.withLock { $0 } == 1)
    #expect(readAttempts.withLock { $0 } == 4)
    #expect(service.current?.accounts.first?.status == .ready)
    let events = buffer.snapshot().events
    #expect(events.filter { $0.event == .sessionRecoveryStarted }.count == 1)
    #expect(events.contains { $0.event == .sessionRecoverySucceeded && $0.stage == .csrfMismatch })
  }

  /// An unconfirmed HTTP 401 triggers home recovery; when `https://x.com/home` redirects to login,
  /// the account transitions to `.recoverableInvalidSession` with `.authTokenExpired`.
  @Test func unconfirmed401RedirectingHomeToLoginMarksSessionExpired() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let buffer = DiagnosticEventBuffer()
    let service = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    let owner = try #require(service.current?.accounts.first?.reference)

    let loginRedirect = try #require(URL(string: "https://x.com/i/flow/login"))
    let transport = RoutingTransport { request in
      if request.url?.path == "/home" {
        return NetworkResponse(
          url: loginRedirect, status: 200,
          headers: ["Content-Type": "text/html"],
          body: Data("<html><body>Sign in</body></html>".utf8))
      }
      return NetworkResponse(
        url: try #require(request.url), status: 401,
        body: Data(#"{"errors":[{"code":999,"message":"unauthorized"}]}"#.utf8))
    }
    let sender = makeSender(
      service: service, pipeline: try openPipeline(transport), transport: transport)

    await #expect(throws: (any Error).self) {
      let _: Int = try await sender.send(
        try endpoint(url: readURL), bearer: .webClient, owner: owner, browser: try profile(),
        challengePolicy: .recoverAndReplay,
        record: { _, _ in },
        build: { [readURL] in URLRequest(url: readURL) },
        decode: { _ in 1 })
    }

    #expect(service.current?.accounts.first?.status == .recoverableInvalidSession)
    #expect(service.restoreFailures[owner.id] == .authTokenExpired)
    let events = buffer.snapshot().events
    #expect(
      events.contains {
        $0.event == .sessionRecoveryStarted && $0.stage == .unconfirmedUnauthorized
      })
    #expect(events.contains { $0.event == .sessionRecoveryFailed && $0.stage == .expiredToken })
  }

  /// Confirmed invalid credential error codes (32, 89, 215) immediately expire the account without
  /// spending a home-page recovery round trip.
  @Test(arguments: [32, 89, 215])
  func confirmedInvalidCredentialCodesExpireImmediatelyWithoutHomeFetch(code: Int) async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let buffer = DiagnosticEventBuffer()
    let service = try await f.restart(
      diagnostics: Diagnostics(category: .persistence, buffer: buffer))
    let owner = try #require(service.current?.accounts.first?.reference)

    let homeCalls = Mutex(0)
    let transport = RoutingTransport { request in
      if request.url?.path == "/home" {
        homeCalls.withLock { $0 += 1 }
        return NetworkResponse(
          url: try #require(request.url), status: 200, body: syntheticHomeHTML())
      }
      return NetworkResponse(
        url: try #require(request.url), status: 401,
        body: Data(#"{"errors":[{"code":\#(code),"message":"invalid"}]}"#.utf8))
    }
    let sender = makeSender(
      service: service, pipeline: try openPipeline(transport), transport: transport)

    await #expect(throws: (any Error).self) {
      let _: Int = try await sender.send(
        try endpoint(url: readURL), bearer: .webClient, owner: owner, browser: try profile(),
        challengePolicy: .recoverAndReplay,
        record: { _, _ in },
        build: { [readURL] in URLRequest(url: readURL) },
        decode: { _ in 1 })
    }

    #expect(homeCalls.withLock { $0 } == 0)
    #expect(service.current?.accounts.first?.status == .recoverableInvalidSession)
    #expect(service.restoreFailures[owner.id] == .authTokenExpired)
    let events = buffer.snapshot().events
    #expect(
      events.contains { $0.event == .sessionRecoveryFailed && $0.stage == .invalidCredentials })
  }

  /// Offline, 5xx, 429 and Cloudflare challenges during recovery never quarantine a healthy account.
  @Test func transientFailuresAndChallengesNeverMarkSessionExpired() async throws {
    enum Mode: Sendable { case offline, serverError, rateLimited, challenge }
    for mode in [Mode.offline, .serverError, .rateLimited, .challenge] {
      let f = try await Fixture.make()
      try await f.signIn("100001")
      let service = try await f.restart()
      let owner = try #require(service.current?.accounts.first?.reference)

      let transport = RoutingTransport { [homeURL] request in
        if request.url?.path == "/home" {
          switch mode {
          case .offline:
            throw URLError(.notConnectedToInternet)
          case .serverError:
            return NetworkResponse(url: homeURL, status: 503, body: Data())
          case .rateLimited:
            return NetworkResponse(url: homeURL, status: 429, body: Data())
          case .challenge:
            return NetworkResponse(
              url: homeURL, status: 403, headers: ["cf-mitigated": "challenge"], body: Data())
          }
        }
        return NetworkResponse(
          url: try #require(request.url), status: 403,
          body: Data(#"{"errors":[{"code":353,"message":"csrf"}]}"#.utf8))
      }
      let pages = LiveWebClientPages(
        service: service, pipeline: try openPipeline(transport), transport: transport)
      let webClient = WebClientMaterialCache(pages: pages)
      let recovery = SessionCredentialRecovery(service: service, webClient: webClient)
      let sender = LiveRequestSender(
        service: service, pipeline: try openPipeline(transport), webClient: StaticMaterial(),
        transactions: nil, credentialRecovery: recovery, responses: nil, report: nil)

      await #expect(throws: (any Error).self) {
        let _: Int = try await sender.send(
          try endpoint(url: readURL), bearer: .webClient, owner: owner, browser: try profile(),
          challengePolicy: .stopWithoutReplay,
          record: { _, _ in },
          build: { [readURL] in URLRequest(url: readURL) },
          decode: { _ in 1 })
      }
      #expect(service.current?.accounts.first?.status == .ready)
      #expect(service.restoreFailures.isEmpty)
    }
  }

  /// Non-idempotent writes refresh an expired `ct0` before dispatch so the write succeeds in one
  /// send, and NEVER replay a write that already reached transport and got 403/353.
  @Test func nonIdempotentWriteRefreshesPreDispatchAndNeverReplaysAfterDispatch() async throws {
    // Part A: expired ct0 refreshes before dispatch, then write sends once and succeeds.
    let f1 = try await Fixture.make()
    let login1 = try await f1.signIn("100001")
    try await expireCT0(f1, id: "100001", login: login1)
    let service1 = try await f1.restart()
    let owner1 = try #require(service1.current?.accounts.first?.reference)
    let writeCount1 = Mutex(0)
    let transport1 = RoutingTransport { [homeURL, okBody] request in
      if request.url?.path == "/home" {
        return NetworkResponse(
          url: homeURL, status: 200,
          headers: [
            "Content-Type": "text/html",
            "Set-Cookie": "ct0=SYNTHETIC-CSRF-PRE; Domain=.x.com; Path=/; Secure",
          ],
          body: syntheticHomeHTML())
      }
      if request.url == syntheticScriptURL {
        return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
      }
      writeCount1.withLock { $0 += 1 }
      #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF-PRE")
      return NetworkResponse(url: try #require(request.url), status: 200, body: okBody)
    }
    let sender1 = makeSender(
      service: service1, pipeline: try openPipeline(transport1), transport: transport1)
    let created: Int = try await sender1.send(
      try endpoint(url: writeURL, action: .write), bearer: .webClient, owner: owner1,
      browser: try profile(), challengePolicy: .stopWithoutReplay,
      record: { _, _ in },
      build: { [writeURL] in
        var request = URLRequest(url: writeURL)
        request.httpMethod = "POST"
        return request
      },
      decode: { _ in 7 })
    #expect(created == 7)
    #expect(writeCount1.withLock { $0 } == 1)

    // Part B: post-dispatch 403/353 recovers ct0 for subsequent requests without replaying the write.
    let f2 = try await Fixture.make()
    try await f2.signIn("100001")
    let service2 = try await f2.restart()
    let owner2 = try #require(service2.current?.accounts.first?.reference)
    let writeCount2 = Mutex(0)
    let homeCount2 = Mutex(0)
    let transport2 = RoutingTransport { [homeURL] request in
      if request.url?.path == "/home" {
        homeCount2.withLock { $0 += 1 }
        return NetworkResponse(
          url: homeURL, status: 200,
          headers: [
            "Content-Type": "text/html",
            "Set-Cookie": "ct0=SYNTHETIC-CSRF-NEXT; Domain=.x.com; Path=/; Secure",
          ],
          body: syntheticHomeHTML())
      }
      if request.url == syntheticScriptURL {
        return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
      }
      writeCount2.withLock { $0 += 1 }
      return NetworkResponse(
        url: try #require(request.url), status: 403,
        body: Data(#"{"errors":[{"code":353,"message":"csrf"}]}"#.utf8))
    }
    let sender2 = makeSender(
      service: service2, pipeline: try openPipeline(transport2), transport: transport2)
    await #expect(throws: (any Error).self) {
      let _: Int = try await sender2.send(
        try endpoint(url: writeURL, action: .write), bearer: .webClient, owner: owner2,
        browser: try profile(), challengePolicy: .stopWithoutReplay,
        record: { _, _ in },
        build: { [writeURL] in
          var request = URLRequest(url: writeURL)
          request.httpMethod = "POST"
          return request
        },
        decode: { _ in 7 })
    }
    #expect(writeCount2.withLock { $0 } == 1)
    #expect(homeCount2.withLock { $0 } == 1)
    #expect(service2.current?.accounts.first?.status == .ready)
  }

  /// Background startup prewarm marks the account expired on confirmed `.sessionExpired`, while
  /// transient offline prewarm errors leave the account ready.
  @Test func startupPrewarmOnlyExpiresOnConfirmedSessionExpiry() async throws {
    let f = try await Fixture.make()
    try await f.signIn("100001")
    let service = try await f.restart()
    let owner = try #require(service.current?.accounts.first?.reference)

    let offlinePages = FakePages { _, _ in throw URLError(.notConnectedToInternet) }
    let offlineCache = WebClientMaterialCache(
      pages: offlinePages,
      onSessionExpired: { owner in
        await service.markSessionExpired(owner, failure: .authTokenExpired, reason: .expiredToken)
      })
    await offlineCache.activate(owner, profile: try profile(), revision: 1)
    try await Task.sleep(for: .milliseconds(50))
    #expect(service.current?.accounts.first?.status == .ready)

    let expiredNotified = RecoveryGate()
    let expiredPages = FakePages { _, _ in throw WebClientMaterialError.sessionExpired }
    let expiredCache = WebClientMaterialCache(
      pages: expiredPages,
      onSessionExpired: { owner in
        await service.markSessionExpired(owner, failure: .authTokenExpired, reason: .expiredToken)
        await expiredNotified.release()
      })
    await expiredCache.activate(owner, profile: try profile(), revision: 2)
    await expiredNotified.enter()
    #expect(service.current?.accounts.first?.status == .recoverableInvalidSession)
    #expect(service.restoreFailures[owner.id] == .authTokenExpired)
  }

  /// Background prewarm extracts and persists display name / username from the home document,
  /// cross-checks the active `twid` cookie against the account owner, and falls back to the
  /// reviewed `X-REST-01` settings endpoint when `session.user_id` is absent from the home page.
  @Test func backgroundPrewarmPersistsIdentityAndCrossChecksSession() async throws {
    // Part A: home document carries session.user_id + user entity -> persists displayName/username.
    let richHTML =
      #"<html><head><script src=""# + syntheticScriptURL.absoluteString
      + #"" nonce="n"></script></head><body><script>window.__INITIAL_STATE__={"entities":{"users":{"entities":{"100001":{"name":"Grace Hopper","screen_name":"grace"}}}},"session":{"user_id":"100001"}};window.__META_DATA__={};</script></body></html>"#
    let parsed = try #require(WebClientDocument.sessionIdentity(in: richHTML))
    #expect(
      parsed.userID == "100001" && parsed.displayName == "Grace Hopper"
        && parsed.username == "grace")

    let f1 = try await Fixture.make()
    try await f1.signIn("100001")
    let service1 = try await f1.restart()
    let owner1 = try #require(service1.current?.accounts.first?.reference)
    let identityUpdated = RecoveryGate()
    let cache1 = WebClientMaterialCache(
      pages: FakePages { _, _ in richHTML },
      onSessionIdentity: { owner, identity in
        await service1.updateAccountIdentity(
          for: owner, displayName: identity.displayName, username: identity.username)
        await identityUpdated.release()
      })
    await cache1.activate(owner1, profile: try profile(), revision: 1)
    await identityUpdated.enter()
    #expect(service1.current?.accounts.first?.registration.displayName == "Grace Hopper")
    #expect(service1.current?.accounts.first?.registration.username == "grace")

    // Part B: twid cookie rotated to another account during X-WEB-03 -> accountMismatch -> expired.
    let f2 = try await Fixture.make()
    try await f2.signIn("100001")
    let service2 = try await f2.restart()
    let owner2 = try #require(service2.current?.accounts.first?.reference)
    let mismatchTransport = RoutingTransport { [homeURL] request in
      if request.url?.path == "/home" {
        return NetworkResponse(
          url: homeURL, status: 200,
          headers: [
            "Content-Type": "text/html",
            "Set-Cookie": "twid=u%3D999999; Domain=.x.com; Path=/; Secure",
          ],
          body: syntheticHomeHTML())
      }
      return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
    }
    let mismatchPages = LiveWebClientPages(
      service: service2, pipeline: try openPipeline(mismatchTransport),
      transport: mismatchTransport)
    await #expect(throws: WebClientMaterialError.accountMismatch) {
      _ = try await mismatchPages.homePage(owner: owner2, profile: try profile())
    }

    // Part C: home page omits session.user_id -> prewarm runs verifySession fallback.
    let f3 = try await Fixture.make()
    try await f3.signIn("100001")
    let service3 = try await f3.restart()
    let owner3 = try #require(service3.current?.accounts.first?.reference)
    let fallbackHTML =
      #"<html><head><script src=""# + syntheticScriptURL.absoluteString
      + #"" nonce="n"></script></head><body></body></html>"#
    let settingsTransport = RoutingTransport { request in
      if request.url?.path == "/1.1/account/settings.json" {
        return NetworkResponse(
          url: try #require(request.url), status: 200,
          body: Data(
            #"{"screen_name":"verified_handle","universal_quality_filtering_enabled":"enabled"}"#
              .utf8))
      }
      return NetworkResponse(url: syntheticScriptURL, status: 200, body: syntheticScriptData())
    }
    let settingsPages = LiveWebClientPages(
      service: service3, pipeline: try openPipeline(settingsTransport),
      transport: settingsTransport)
    let verifiedUpdated = RecoveryGate()
    let cache3 = WebClientMaterialCache(
      pages: FakePages { _, _ in fallbackHTML },
      onSessionIdentity: { owner, identity in
        await service3.updateAccountIdentity(
          for: owner, displayName: identity.displayName, username: identity.username)
        await verifiedUpdated.release()
      },
      verifySession: { owner, profile, bearer in
        try await settingsPages.verifyAccountSession(
          owner: owner, profile: profile, bearer: bearer)
      })
    await cache3.activate(owner3, profile: try profile(), revision: 1)
    await verifiedUpdated.enter()
    #expect(service3.current?.accounts.first?.registration.username == "verified_handle")

    // Part D: verifySession receiving HTTP 401 marks session expired.
    let unauthorizedTransport = RoutingTransport { request in
      NetworkResponse(
        url: try #require(request.url), status: 401,
        body: Data(#"{"errors":[{"code":32,"message":"Could not authenticate you."}]}"#.utf8))
    }
    let unauthorizedPages = LiveWebClientPages(
      service: service3, pipeline: try openPipeline(unauthorizedTransport),
      transport: unauthorizedTransport)
    await #expect(throws: WebClientMaterialError.sessionExpired) {
      _ = try await unauthorizedPages.verifyAccountSession(
        owner: owner3, profile: try profile(), bearer: syntheticBearer)
    }
  }
}

import Foundation
import RoostContracts
import RoostCredentials
import RoostDiagnostics
import RoostIdentity
import Synchronization
import Testing

@testable import RoostNetworking

private struct FixtureGate: EndpointExecutionGate {
  func validate(_ endpoint: PipelineEndpoint) throws {
    guard endpoint.baseURL.host?.hasSuffix("fixture.invalid") == true else {
      throw RequestFailure.unavailable
    }
  }
}

private actor ScriptedTransport: HTTPTransport {
  private var responses: [Result<NetworkResponse, URLError>]
  private(set) var sent: [URLRequest] = []
  init(_ responses: [Result<NetworkResponse, URLError>]) { self.responses = responses }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    sent.append(request)
    guard !responses.isEmpty else { throw URLError(.cannotConnectToHost) }
    return try responses.removeFirst().get()
  }
}

private actor PipelineOwner {
  var credential: CredentialRef?
  var valid = true
  private(set) var committed: [RequestLease?] = []
  init(_ credential: CredentialRef? = nil) { self.credential = credential }
  func validate(_ lease: RequestLease?) throws {
    guard valid, lease?.credential == credential else { throw OwnershipError.superseded }
  }
  func invalidate() { valid = false }
  func rotate(_ credential: CredentialRef) { self.credential = credential }
  func commit(_ value: JSONValue, lease: RequestLease?) throws {
    try Task.checkCancellation()
    try validate(lease)
    committed.append(lease)
  }
}

private actor CheckpointGate {
  private let entered = AsyncStream<Void>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  func pause() async {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      entered.continuation.yield(())
    }
  }
  func waitForEntry() async {
    var it = entered.stream.makeAsyncIterator()
    _ = await it.next()
  }
  func open() {
    continuation?.resume()
    continuation = nil
  }
}

struct PipelineTests {
  @Test func serverCooldownBlocksLaterSameOriginReadsButNotAnotherOrigin() async throws {
    let first = URL(string: "https://fixture.invalid/first")!
    let second = URL(string: "https://fixture.invalid/second")!
    let other = URL(string: "https://other.fixture.invalid/first")!
    let transport = ScriptedTransport([
      .success(NetworkResponse(url: first, status: 503, headers: ["Retry-After": "60"])),
      .success(
        NetworkResponse(url: other, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))),
    ])
    let pipeline = try pipeline(transport)
    let owner = PipelineOwner()
    for url in [first, second] {
      do {
        _ = try await pipeline.execute(
          endpoint: endpoint(url: url), context: context(owner),
          buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) }, commit: { _, _ in }
        )
        Issue.record("A read bypassed the server cooldown")
      } catch {
        guard case RequestFailure.scheduling(.serverBackoff(let delay)) = error else {
          Issue.record("Expected bounded server backoff")
          return
        }
        #expect(delay > .seconds(30))
        #expect(RequestFailure.localRetryAfter(for: error) == nil)
      }
    }
    #expect(await transport.sent.count == 1)
    _ = try await pipeline.execute(
      endpoint: endpoint(url: other), context: context(owner),
      buildRequest: { URLRequest(url: other) }, decode: { try Self.data($0) }, commit: { _, _ in })
    #expect(await transport.sent.count == 2)
  }

  @Test func successfulReadRetryDoesNotEmitATerminalFailure() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/recovery"))
    let response = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    let transport = ScriptedTransport([
      .failure(URLError(.notConnectedToInternet)), .success(response),
    ])
    let owner = PipelineOwner()
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .networking) {
      observation in observations.withLock { $0.append(observation) }
    }
    _ = try await pipeline(transport, diagnostics: diagnostics).execute(
      endpoint: endpoint(url: url), context: context(owner),
      buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
      commit: { try await owner.commit($0, lease: $1) })
    #expect(await transport.sent.count == 2)
    #expect(await owner.committed.count == 1)
    #expect(observations.withLock { $0.isEmpty })
  }

  @Test func serverRetriesEmitOnlyOneTerminalFailureWithBoundedMetadata() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/PRIVATE-PATH"))
    let response = NetworkResponse(
      url: url, status: 503, headers: ["PRIVATE-HEADER": "PRIVATE-TOKEN"],
      body: Data(#"{"data":{"items":[]},"private":"PRIVATE-BODY"}"#.utf8))
    let transport = ScriptedTransport(Array(repeating: .success(response), count: 3))
    let owner = PipelineOwner()
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .networking) {
      observation in observations.withLock { $0.append(observation) }
    }
    do {
      _ = try await pipeline(transport, diagnostics: diagnostics).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
        commit: { try await owner.commit($0, lease: $1) })
      Issue.record("Server failure was accepted")
    } catch {
      #expect(RequestFailure.category(for: error) == .serviceRejection)
    }
    #expect(await transport.sent.count == 3)
    #expect(await owner.committed.isEmpty)
    #expect(
      observations.withLock { $0 } == [
        .event(
          DiagnosticRecord(
            event: .requestFailed, cause: .serviceRejection, stage: .decoding, status: .serverError)
        )
      ])
  }

  @Test func commitStorageFailureRetainsItsCauseAfterExactlyOneRequest() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/commit-error"))
    let response = NetworkResponse(
      url: url, status: 200, headers: [:],
      body: Data(#"{"data":{"items":[]}}"#.utf8))
    let transport = ScriptedTransport([.success(response)])
    let owner = PipelineOwner()
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .networking) {
      observation in observations.withLock { $0.append(observation) }
    }
    let failure = await #expect(throws: RequestFailure.self, "The failed commit was accepted") {
      _ = try await pipeline(transport, diagnostics: diagnostics).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
        commit: { _, _ in throw CocoaError(.fileWriteOutOfSpace) })
    }
    guard case .commitFailed(.storage) = failure else {
      Issue.record("The commit failure lost its storage category")
      return
    }
    #expect(await transport.sent.count == 1)
    #expect(await owner.committed.isEmpty)
    #expect(
      observations.withLock { $0 } == [
        .event(DiagnosticRecord(event: .requestFailed, cause: .storage, stage: .committing))
      ])
  }

  @Test func encodingStorageFailureRetainsItsCategoryAndNeverStartsTransport() async throws {
    let transport = ScriptedTransport([])
    let owner = PipelineOwner()
    let url = try #require(URL(string: "https://fixture.invalid/storage-error"))
    let failure = await #expect(throws: RequestFailure.self, "Storage failure was accepted") {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: {
          throw NSError(
            domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue,
            userInfo: [NSFilePathErrorKey: "/PRIVATE-PATH"])
        }, decode: { try Self.data($0) },
        commit: { try await owner.commit($0, lease: $1) })
    }
    guard case .processing(.storage) = failure else {
      Issue.record("The encoding failure lost its storage category")
      return
    }
    #expect(await transport.sent.isEmpty)
    #expect(await owner.committed.isEmpty)
  }

  @Test func test_NET_12_crossOriginHopReselectsCookiesAndDropsAuthorization() async throws {
    let first = try #require(URL(string: "https://fixture.invalid/start"))
    let target = try #require(URL(string: "https://next.fixture.invalid/target"))
    let account = AccountRef(id: AccountID(userID: "synthetic"), sessionGeneration: 1)
    let jar = CookieJar(account: account, allowedDomains: ["fixture.invalid"])
    let initial = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: "fixture.invalid"),
        CookieRecord(name: "ct0", value: "csrf", domain: "fixture.invalid"),
        CookieRecord(name: "region", value: "first", domain: "fixture.invalid", hostOnly: true),
      ], from: first, expected: jar.currentReference())
    let ref = try await jar.merge(
      [
        CookieRecord(
          name: "region", value: "target", domain: "next.fixture.invalid", hostOnly: true)
      ], from: target, expected: initial)
    let owner = PipelineOwner(ref)
    let transport = ScriptedTransport([
      .success(
        NetworkResponse(url: first, status: 302, headers: ["Location": target.absoluteString])),
      .success(
        NetworkResponse(url: target, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))),
    ])
    let endpoint = try endpoint(url: first, origins: [NetworkOrigin(first), NetworkOrigin(target)])
    _ = try await pipeline(transport).execute(
      endpoint: endpoint,
      context: context(owner, lease: RequestLease(credential: ref, queryGeneration: 1), jar: jar),
      buildRequest: { URLRequest(url: first) }, decode: { try Self.data($0) },
      commit: { try await owner.commit($0, lease: $1) })
    let sent = await transport.sent
    try #require(sent.count == 2)
    #expect(sent[0].value(forHTTPHeaderField: "Cookie")?.contains("region=first") == true)
    #expect(sent[1].value(forHTTPHeaderField: "Cookie")?.contains("region=target") == true)
    #expect(sent[1].value(forHTTPHeaderField: "Cookie")?.contains("region=first") == false)
    #expect(sent[1].value(forHTTPHeaderField: "Authorization") == nil)
  }

  private func endpoint(url: URL, action: RequestAction = .read, origins: Set<NetworkOrigin>? = nil)
    throws -> PipelineEndpoint
  {
    let origins = try origins ?? [NetworkOrigin(url)]
    let profile = try HeaderProfile.browser(
      BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime),
      origins: origins)
    return try PipelineEndpoint(
      key: EndpointKey(
        contractID: "XGQL-053", channel: .web, operationID: "fixture", path: nil,
        encoding: action == .read ? .getJSON : .postObject, profileVersion: 1),
      sourceDigest: "fixture", baseURL: url, method: action == .read ? "GET" : "POST",
      action: action,
      idempotent: true, graphQL: true, requiredRoots: ["items"], maximumBytes: 1024,
      timeout: TimeoutProfile(name: "fixture", idleSeconds: 7, overall: .seconds(30)),
      headers: profile, redirects: RedirectPolicy(allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 3, initialDelay: 0, maximumDelay: 0))
  }

  private func pipeline(
    _ transport: ScriptedTransport, bundled: Bool = false,
    diagnostics: Diagnostics = Diagnostics(category: .networking)
  ) throws
    -> RequestPipeline
  {
    let clock = MonotonicRequestClock()
    let scheduler = try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock)
    if bundled {
      return RequestPipeline(
        transport: transport, scheduler: scheduler, clock: clock)
    }
    return RequestPipeline(
      transport: transport, scheduler: scheduler, clock: clock,
      gate: FixtureGate(), random: { 0.5 }, diagnostics: diagnostics)
  }

  private func context(
    _ owner: PipelineOwner, lease: RequestLease? = nil, jar: CookieJar? = nil,
    effects: (@Sendable (NetworkResponse, CredentialRef?) async throws -> CredentialRef?)? = nil
  ) -> PipelineContext {
    PipelineContext(
      lease: lease, validate: { _, lease in try await owner.validate(lease) },
      authentication: { url, ref in
        if let jar {
          let snapshot = try await jar.authentication(for: url)
          return AuthenticationMaterial(
            reference: ref, target: url,
            payload: .cookie(snapshot, bearer: "SYNTHETIC", transactionID: "SYNTHETIC"))
        }
        return AuthenticationMaterial(reference: nil, target: url, payload: .anonymous)
      }, responseEffects: effects)
  }

  private static func data(_ envelope: DecodedEnvelope) throws -> JSONValue {
    guard let data = envelope.data else { throw TransportError.invalidResponse }
    return data
  }

  @Test func bundledGateRejectsUnverifiedEndpointsBeforeTransport() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let transport = ScriptedTransport([])
    let pipe = try pipeline(transport, bundled: true)
    let owner = PipelineOwner()
    let failure = await #expect(throws: RequestFailure.self, "Unverified endpoint executed") {
      _ = try await pipe.execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
        commit: { try await owner.commit($0, lease: $1) })
    }
    guard case .unavailable = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.sent.isEmpty)
    #expect(await owner.committed.isEmpty)
  }

  /// An endpoint built from a reviewed record, as the reviewed catalog does.
  private func reviewedEndpoint(_ record: ReviewedEndpoint, digest: String? = nil) throws
    -> PipelineEndpoint
  {
    let url = try #require(record.baseURL)
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    return try PipelineEndpoint(
      key: record.key, sourceDigest: digest ?? record.digest, baseURL: url,
      method: record.method, action: .read, idempotent: true,
      graphQL: record.response == .json, requiredRoots: Set(record.requiredRoots),
      maximumBytes: 1024, timeout: TimeoutProfile(name: "fixture", idleSeconds: 7, overall: nil),
      headers: HeaderProfile.browser(
        BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime),
        origins: origins),
      redirects: RedirectPolicy(allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1), response: record.response)
  }

  /// The bundled gate runs a reviewed record only with the record's exact review digest.
  @Test func reviewedRecordsRunOnlyWithTheirReviewDigest() async throws {
    let record = try #require(EndpointRegistry.bundled.reviewed(.xWeb03Web1))
    let url = try #require(record.baseURL)
    let page = NetworkResponse(
      url: url, status: 200, headers: ["Content-Type": "text/html"],
      body: Data("<html>{\"not\":\"json\"}</html>".utf8))
    let clock = MonotonicRequestClock()
    let transport = ScriptedTransport([.success(page)])
    let owner = PipelineOwner()
    func run(_ pipe: RequestPipeline, _ endpoint: PipelineEndpoint) async throws -> Data {
      try await pipe.execute(
        endpoint: endpoint, context: context(owner), buildRequest: { URLRequest(url: url) },
        decode: { $0.body }, commit: { _, _ in })
    }
    let production = RequestPipeline(
      transport: transport,
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock)
    let wrongDigest = try reviewedEndpoint(record, digest: String(repeating: "0", count: 64))
    #expect(!production.permits(wrongDigest))
    await #expect(throws: RequestFailure.self) { try await run(production, wrongDigest) }
    #expect(await transport.sent.isEmpty)
    let endpoint = try reviewedEndpoint(record)
    #expect(production.permits(endpoint))
    // A document comes back as text: the braces in the page are not parsed as JSON data.
    let body = try await run(production, endpoint)
    #expect(String(decoding: body, as: UTF8.self).hasPrefix("<html>"))
    #expect(await transport.sent.count == 1)
  }

  @Test func documentEndpointsMustBePlainReads() throws {
    let url = try #require(URL(string: "https://fixture.invalid/page"))
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let headers = try HeaderProfile.browser(
      BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime),
      origins: origins)
    for (graphQL, roots) in [(true, Set<String>()), (false, Set(["data"]))] {
      #expect(throws: RequestFailure.self) {
        try PipelineEndpoint(
          key: EndpointKey(
            contractID: "X-WEB-03", channel: .web, operationID: nil, path: "/page",
            encoding: .document, profileVersion: 1),
          sourceDigest: "fixture", baseURL: url, method: "GET", action: .read, idempotent: true,
          graphQL: graphQL, requiredRoots: roots, maximumBytes: 1024,
          timeout: TimeoutProfile(name: "fixture", idleSeconds: 7, overall: nil),
          headers: headers, redirects: RedirectPolicy(allowedOrigins: origins),
          retry: RetryPolicy(maximumAttempts: 1), response: .document)
      }
    }
  }

  @Test func test_NET_18_challengePagesStopBeforeRetryDecodeAndCredentialPolicy() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let page = NetworkResponse(
      url: url, status: 503, headers: ["cf-mitigated": "challenge", "Content-Type": "text/html"],
      body: Data("<html></html>".utf8))
    let base = try endpoint(url: url)
    let detecting = try PipelineEndpoint(
      key: base.key, sourceDigest: base.sourceDigest, baseURL: base.baseURL, method: base.method,
      action: base.action, idempotent: true, graphQL: true, requiredRoots: base.requiredRoots,
      maximumBytes: base.maximumBytes, timeout: base.timeout, headers: base.headers,
      redirects: base.redirects, retry: base.retry, challenge: .cloudflare)
    let transport = ScriptedTransport([.success(page), .success(page)])
    let owner = PipelineOwner()
    let failure = await #expect(throws: RequestFailure.self, "A challenge page was treated as data")
    {
      _ = try await pipeline(transport).execute(
        endpoint: detecting, context: context(owner), buildRequest: { URLRequest(url: url) },
        decode: { try Self.data($0) }, commit: { try await owner.commit($0, lease: $1) })
    }
    guard case .challenged(let signal) = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(signal.url == url && signal.status == 503 && signal.authMode == .anonymous)
    // The declared retry budget is for transport failures; a person must act first.
    #expect(await transport.sent.count == 1)
    #expect(await owner.committed.isEmpty)
    let other = NetworkResponse(url: url, status: 403, headers: ["cf-mitigated": "other"])
    #expect(!ChallengeDetection.cloudflare.matches(other))
    #expect(
      ChallengeDetection.cloudflare.matches(
        NetworkResponse(url: url, status: 403, headers: ["CF-Mitigated": " Challenge "])))
  }

  @Test func test_NET_17_partialReadsCommitButMissingRootsDoNot() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let partial = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[1]},"errors":[{"code":144}]}"#.utf8))
    let transport = ScriptedTransport([.success(partial)])
    let owner = PipelineOwner()
    let result = try await pipeline(transport).execute(
      endpoint: endpoint(url: url), context: context(owner), buildRequest: { URLRequest(url: url) },
      decode: { try Self.data($0) }, commit: { try await owner.commit($0, lease: $1) })
    #expect(result == .object(["items": .array([.integer(1)])]))
    #expect(await owner.committed.count == 1)
    #expect(await transport.sent.first?.timeoutInterval == 7)
    for json in [#"{"data":{}}"#, #"{"data":"not-an-object"}"#, #"{"errors":[{"code":89}]}"#] {
      let failing = ScriptedTransport([
        .success(NetworkResponse(url: url, status: 200, body: Data(json.utf8)))
      ])
      let newOwner = PipelineOwner()
      await #expect(throws: RequestFailure.self) {
        try await pipeline(failing).execute(
          endpoint: endpoint(url: url), context: context(newOwner),
          buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
          commit: { try await newOwner.commit($0, lease: $1) })
      }
      #expect(await newOwner.committed.isEmpty)
    }
  }

  @Test func test_PLATFORM_06_certificateFailuresAreTerminalAndNeverRetried() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let success = NetworkResponse(url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    for code in [
      URLError.serverCertificateUntrusted, .serverCertificateHasBadDate,
      .secureConnectionFailed,
    ] {
      let transport = ScriptedTransport([.failure(URLError(code)), .success(success)])
      let owner = PipelineOwner()
      let failure = await #expect(
        throws: RequestFailure.self, "A certificate failure produced data"
      ) {
        _ = try await pipeline(transport).execute(
          endpoint: endpoint(url: url), context: context(owner),
          buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
          commit: { try await owner.commit($0, lease: $1) })
      }
      guard case .envelope(let envelope) = failure else {
        Issue.record("Wrong failure")
        continue
      }
      #expect(envelope.transportFailure == .tls)
      // The declared read retry budget of three is for connection problems, not trust.
      #expect(await transport.sent.count == 1)
      #expect(await owner.committed.isEmpty)
    }
  }

  @Test func test_SESSION_07_readsWithoutANetworkPathEndAsTheirOwnReason() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    for (code, expected) in [
      (URLError.notConnectedToInternet, TransportFailure.offline),
      (.networkConnectionLost, .offline), (.cannotFindHost, .nameResolution),
      (.dnsLookupFailed, .nameResolution),
    ] {
      // A declared read retries within its budget, then reports the path, not a server error.
      let transport = ScriptedTransport([
        .failure(URLError(code)), .failure(URLError(code)), .failure(URLError(code)),
      ])
      let owner = PipelineOwner()
      let failure = await #expect(
        throws: RequestFailure.self, "A read without a path produced data"
      ) {
        _ = try await pipeline(transport).execute(
          endpoint: endpoint(url: url), context: context(owner),
          buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
          commit: { try await owner.commit($0, lease: $1) })
      }
      guard case .envelope(let envelope) = failure else {
        Issue.record("Wrong failure")
        continue
      }
      #expect(envelope.transportFailure == expected)
      #expect(envelope.transportStatus == nil && envelope.serviceErrors.isEmpty)
      #expect(expected.awaitsNetworkPath)
      #expect(await transport.sent.count == 3)
      #expect(await owner.committed.isEmpty)
    }
    for code in [URLError.timedOut, .cannotConnectToHost, .badServerResponse] {
      #expect(!ResponseDecoder.transportFailure(URLError(code)).awaitsNetworkPath)
    }
  }

  @Test func retryIsLimitedToDeclaredIdempotentReads() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let success = NetworkResponse(url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    let read = ScriptedTransport([.failure(URLError(.timedOut)), .success(success)])
    let owner = PipelineOwner()
    _ = try await pipeline(read).execute(
      endpoint: endpoint(url: url), context: context(owner), buildRequest: { URLRequest(url: url) },
      decode: { try Self.data($0) }, commit: { try await owner.commit($0, lease: $1) })
    #expect(await read.sent.count == 2)
    let write = ScriptedTransport([.failure(URLError(.timedOut)), .success(success)])
    let writeOwner = PipelineOwner()
    await #expect(throws: RequestFailure.self) {
      try await pipeline(write).execute(
        endpoint: endpoint(url: url, action: .write), context: context(writeOwner),
        buildRequest: {
          var request = URLRequest(url: url)
          request.httpMethod = "POST"
          return request
        }, decode: { try Self.data($0) }, commit: { try await writeOwner.commit($0, lease: $1) })
    }
    #expect(await write.sent.count == 1)
    #expect(await writeOwner.committed.isEmpty)
  }

  @Test func supersededOwnerCannotCommitAfterDecoding() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let transport = ScriptedTransport([
      .success(NetworkResponse(url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8)))
    ])
    let owner = PipelineOwner()
    let failure = await #expect(throws: RequestFailure.self, "Old owner committed") {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) },
        decode: { value in
          await owner.invalidate()
          return try Self.data(value)
        }, commit: { try await owner.commit($0, lease: $1) })
    }
    guard case .superseded = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await owner.committed.isEmpty)
  }

  private enum StopStage: CaseIterable, Sendable { case waiting, decoding, committing }
  @Test(.timeLimit(.minutes(1)), arguments: StopStage.allCases)
  private func test_NET_15_cancellationNeverPublishesOrCommits(stage: StopStage) async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let transport = ScriptedTransport([
      .success(NetworkResponse(url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8)))
    ])
    let owner = PipelineOwner()
    let gate = CheckpointGate()
    let context = PipelineContext(
      lease: nil,
      validate: { point, lease in
        if (stage == .waiting && point == .beforeAuthentication)
          || (stage == .committing && point == .beforeCommit)
        {
          await gate.pause()
        }
        try await owner.validate(lease)
      },
      authentication: { url, _ in
        AuthenticationMaterial(reference: nil, target: url, payload: .anonymous)
      })
    // The app stopped this work itself, so the reader's diagnostics list no failure for it.
    let diagnostics = Diagnostics(category: .networking) { observation in
      if case .event(let record) = observation {
        Issue.record("Recorded a cancelled read: \(record.event.rawValue)")
      }
    }
    let pipe = try pipeline(transport, diagnostics: diagnostics)
    let endpoint = try endpoint(url: url)
    let task = Task {
      try await pipe.execute(
        endpoint: endpoint, context: context, buildRequest: { URLRequest(url: url) },
        decode: { value in
          if stage == .decoding { await gate.pause() }
          return try Self.data(value)
        }, commit: { try await owner.commit($0, lease: $1) })
    }
    await gate.waitForEntry()
    task.cancel()
    await gate.open()
    let failure = await #expect(throws: RequestFailure.self, "Cancelled work returned success") {
      _ = try await task.value
    }
    guard case .cancelled = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await owner.committed.isEmpty)
  }

  @Test func test_NET_02_responseRotationFeedsTheNextRequestAndKeepsOwnership() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/start"))
    let account = AccountRef(id: AccountID(userID: "synthetic"), sessionGeneration: 1)
    let jar = CookieJar(account: account, allowedDomains: ["fixture.invalid"])
    let ref = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: "fixture.invalid"),
        CookieRecord(name: "ct0", value: "csrf-a", domain: "fixture.invalid"),
      ], from: url, expected: jar.currentReference())
    let owner = PipelineOwner(ref)
    let body = Data(#"{"data":{"items":[]}}"#.utf8)
    let transport = ScriptedTransport([
      .success(
        NetworkResponse(
          url: url, status: 200, headers: ["Set-Cookie": "ct0=csrf-b; Path=/; Secure"], body: body)),
      .success(NetworkResponse(url: url, status: 200, body: body)),
    ])
    let pipe = try pipeline(transport)
    let lease = RequestLease(credential: ref, queryGeneration: 1)
    let effects: @Sendable (NetworkResponse, CredentialRef?) async throws -> CredentialRef? = {
      response, ref in
      guard let ref, let header = response.headers["set-cookie"] else { return ref }
      let parsed = try HTTPCookie.cookies(
        withResponseHeaderFields: ["Set-Cookie": header], for: response.url
      ).map {
        try CookieRecord(
          name: $0.name, value: $0.value, domain: $0.domain, path: $0.path,
          hostOnly: !$0.domain.hasPrefix("."), secure: $0.isSecure, httpOnly: $0.isHTTPOnly,
          expires: $0.expiresDate)
      }
      let updated = try await jar.merge(parsed, from: response.url, expected: ref)
      await owner.rotate(updated)
      return updated
    }
    _ = try await pipe.execute(
      endpoint: endpoint(url: url),
      context: context(owner, lease: lease, jar: jar, effects: effects),
      buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
      commit: { try await owner.commit($0, lease: $1) })
    let nextLease = RequestLease(credential: await jar.currentReference(), queryGeneration: 1)
    _ = try await pipe.execute(
      endpoint: endpoint(url: url),
      context: context(owner, lease: nextLease, jar: jar, effects: effects),
      buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
      commit: { try await owner.commit($0, lease: $1) })
    let sent = await transport.sent
    #expect(sent[0].value(forHTTPHeaderField: "x-csrf-token") == "csrf-a")
    #expect(sent[1].value(forHTTPHeaderField: "Cookie")?.contains("ct0=csrf-b") == true)
    #expect(sent[1].value(forHTTPHeaderField: "x-csrf-token") == "csrf-b")
    #expect(await owner.committed.first??.credential.revision == nextLease.credential.revision)
  }

  private static func sslError(
    _ code: Int, domain: Int? = 3, nested: Bool = false
  ) -> URLError {
    var streamInfo: [String: Any] = ["_kCFStreamErrorCodeKey": NSNumber(value: code)]
    if let domain { streamInfo["_kCFStreamErrorDomainKey"] = NSNumber(value: domain) }
    if nested {
      let underlying = NSError(
        domain: "kCFErrorDomainCFNetwork", code: URLError.secureConnectionFailed.rawValue,
        userInfo: streamInfo)
      return URLError(.secureConnectionFailed, userInfo: [NSUnderlyingErrorKey: underlying])
    }
    return URLError(.secureConnectionFailed, userInfo: streamInfo)
  }

  @Test func tlsHandshakeCloseRetriesIdempotentReadAtMostOnce() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/tls-close"))
    let response = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    for (code, nested) in [(-9805, false), (-9806, false), (-9816, false), (-9816, true)] {
      let error = Self.sslError(code, nested: nested)
      #expect(ResponseDecoder.transportFailure(error) == .tlsClosed)
      #expect(!ResponseDecoder.transportFailure(error).awaitsNetworkPath)
      #expect(FailureCategory.classify(error) == .tlsClosed)
      let transport = ScriptedTransport([.failure(error), .success(response)])
      let owner = PipelineOwner()
      let observations = Mutex<[DiagnosticObservation]>([])
      let diagnostics = Diagnostics(category: .networking) { observation in
        observations.withLock { $0.append(observation) }
      }
      _ = try await pipeline(transport, diagnostics: diagnostics).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) },
        commit: { try await owner.commit($0, lease: $1) })
      #expect(await transport.sent.count == 2)
      #expect(observations.withLock { $0.isEmpty })
    }

    // Even when endpoint allows 3 attempts, tlsClosed caps at 1 retry (2 total attempts) and
    // reports .tlsClosed at the transport stage.
    let failing = ScriptedTransport([
      .failure(Self.sslError(-9816)), .failure(Self.sslError(-9816)), .success(response),
    ])
    let owner = PipelineOwner()
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .networking) { observation in
      observations.withLock { $0.append(observation) }
    }
    let failure = await #expect(throws: RequestFailure.self) {
      _ = try await pipeline(failing, diagnostics: diagnostics).execute(
        endpoint: endpoint(url: url), context: context(owner),
        buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) }, commit: { _, _ in })
    }
    #expect(failure?.category == .tlsClosed)
    #expect(await failing.sent.count == 2)
    #expect(
      observations.withLock { $0 } == [
        .event(
          DiagnosticRecord(
            event: .requestFailed, cause: .tlsClosed, stage: .transport, status: nil))
      ])
  }

  @Test func certificateAndUnknownTLSErrorsNeverRetry() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/tls-cert"))
    let response = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    let cases: [URLError] = [
      URLError(.secureConnectionFailed),
      URLError(.serverCertificateUntrusted),
      URLError(.serverCertificateHasBadDate),
      URLError(.serverCertificateHasUnknownRoot),
      URLError(.serverCertificateNotYetValid),
      URLError(.clientCertificateRejected),
      Self.sslError(-9807),  // errSSLXCertChainInvalid
      Self.sslError(-9800),  // errSSLProtocol
      Self.sslError(-9843),  // errSSLHostNameMismatch
      Self.sslError(-9816, domain: 1),  // wrong stream error domain (POSIX)
      Self.sslError(-9816, domain: nil),  // missing stream error domain
    ]
    for error in cases {
      #expect(ResponseDecoder.transportFailure(error) == .tls)
      #expect(FailureCategory.classify(error) == .tls)
      let transport = ScriptedTransport([.failure(error), .success(response)])
      let owner = PipelineOwner()
      let failure = await #expect(throws: RequestFailure.self) {
        _ = try await pipeline(transport).execute(
          endpoint: endpoint(url: url), context: context(owner),
          buildRequest: { URLRequest(url: url) }, decode: { try Self.data($0) }, commit: { _, _ in }
        )
      }
      #expect(failure?.category == .tls)
      #expect(await transport.sent.count == 1)
    }
  }

  @Test func writesNeverRetryOnTLSHandshakeClose() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/tls-write"))
    let response = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[]}}"#.utf8))
    let transport = ScriptedTransport([.failure(Self.sslError(-9816)), .success(response)])
    let owner = PipelineOwner()
    let failure = await #expect(throws: RequestFailure.self) {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(url: url, action: .write), context: context(owner),
        buildRequest: {
          var request = URLRequest(url: url)
          request.httpMethod = "POST"
          return request
        },
        decode: { try Self.data($0) }, commit: { _, _ in })
    }
    #expect(failure?.category == .tlsClosed)
    #expect(await transport.sent.count == 1)
  }
}

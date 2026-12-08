import Foundation
import RoostContracts
import RoostCredentials
import RoostIdentity
import Testing

@testable import RoostNetworking

private struct FileFixtureGate: EndpointExecutionGate {
  func validate(_ endpoint: PipelineEndpoint) throws {
    guard endpoint.baseURL.host == "file.fixture.invalid" else {
      throw RequestFailure.unavailable
    }
  }
}

private actor FilePipelinePause {
  private let entered = AsyncStream<Void>.makeStream()
  private var continuation: CheckedContinuation<Void, Never>?
  func pause() async {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      entered.continuation.yield(())
    }
  }
  func waitForEntry() async {
    var iterator = entered.stream.makeAsyncIterator()
    _ = await iterator.next()
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
}

private struct PausedFileSchedulerClock: RequestClock {
  let pause: FilePipelinePause
  func now() async -> Duration {
    await pause.pause()
    return .zero
  }
  func sleep(for duration: Duration) async throws { try Task.checkCancellation() }
}

private actor FileCapacityClock: RequestClock {
  private var instant: Duration = .zero
  private let pause: FilePipelinePause?
  private(set) var waits: [Duration] = []
  init(pause: FilePipelinePause? = nil) { self.pause = pause }
  func now() -> Duration { instant }
  func sleep(for duration: Duration) async throws {
    waits.append(duration)
    if let pause { await pause.pause() }
    try Task.checkCancellation()
    instant += duration
  }
}

private actor FilePipelineOwner {
  private var current: RequestLease
  private(set) var committed: [RequestLease] = []
  private(set) var authentications = 0
  init(_ current: RequestLease) { self.current = current }
  func validate(_ lease: RequestLease?) throws {
    guard lease == current else { throw OwnershipError.superseded }
  }
  func replace(_ current: RequestLease) { self.current = current }
  func authenticated() { authentications += 1 }
  func commit(_ lease: RequestLease?) throws {
    try Task.checkCancellation()
    try validate(lease)
    guard let lease else { throw OwnershipError.superseded }
    committed.append(lease)
  }
}

private enum FileTransportOutcome: Sendable {
  case response(NetworkResponse)
  case failure(URLError.Code)
  case tooLarge
}

/// Reads only a per-test local fixture; no URLSession, shared state or network I/O.
private actor RecordingFileTransport: HTTPTransport {
  private let outcome: FileTransportOutcome
  private let pause: FilePipelinePause?
  private(set) var sent: [URLRequest] = []
  private(set) var uploaded: [URLRequest] = []
  private(set) var files: [URL] = []
  private(set) var bodies: [Data] = []
  private(set) var limits: [Int] = []
  init(_ outcome: FileTransportOutcome, pause: FilePipelinePause? = nil) {
    self.outcome = outcome
    self.pause = pause
  }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    sent.append(request)
    throw TransportError.invalidResponse
  }
  func upload(
    _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
    progress: (@Sendable (Int64) -> Void)? = nil
  ) async throws
    -> NetworkResponse
  {
    uploaded.append(request)
    files.append(file)
    limits.append(maximumBytes)
    bodies.append(try Data(contentsOf: file))
    // Deliberately ignores cancellation here so the pipeline must reject a late response.
    if let pause { await pause.pause() }
    switch outcome {
    case .response(let response): return response
    case .failure(let code): throw URLError(code)
    case .tooLarge: throw TransportError.responseTooLarge
    }
  }
}

private actor SendOnlyFileTransport: HTTPTransport {
  private(set) var sent = 0
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    sent += 1
    throw TransportError.invalidResponse
  }
}

private struct FilePipelineFixture: Sendable {
  let root: URL
  let file: URL
  let bytes: Data
  let url: URL
  let jar: CookieJar
  let lease: RequestLease
  let owner: FilePipelineOwner

  static func make() async throws -> Self {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "file-pipeline-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let file = root.appendingPathComponent("body.multipart")
    let bytes = try MultipartEncoder.encode(
      [
        MultipartPart(
          name: "media", filename: "blob", contentType: "application/octet-stream",
          data: Data([0, 1, 255]))
      ],
      boundary: "fixture-boundary")
    try bytes.write(to: file)
    let url = try #require(URL(string: "https://file.fixture.invalid/upload?command=APPEND"))
    let account = AccountRef(id: AccountID(userID: "synthetic-file-owner"), sessionGeneration: 7)
    let jar = CookieJar(account: account, allowedDomains: ["file.fixture.invalid"])
    let reference = try await jar.merge(
      [
        CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: "file.fixture.invalid"),
        CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: "file.fixture.invalid"),
      ], from: url, expected: jar.currentReference())
    let lease = RequestLease(credential: reference, queryGeneration: 11)
    return Self(
      root: root, file: file, bytes: bytes, url: url, jar: jar, lease: lease,
      owner: FilePipelineOwner(lease))
  }

  func request() -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue(
      "multipart/form-data; boundary=fixture-boundary", forHTTPHeaderField: "Content-Type")
    request.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
    return request
  }

  func context(
    authenticationPause: FilePipelinePause? = nil, commitPause: FilePipelinePause? = nil
  ) -> PipelineContext {
    PipelineContext(
      lease: lease,
      validate: { point, lease in
        if point == .beforeCommit, let commitPause { await commitPause.pause() }
        try await owner.validate(lease)
      },
      authentication: { url, reference in
        await owner.authenticated()
        let snapshot = try await jar.authentication(for: url)
        if let authenticationPause { await authenticationPause.pause() }
        return AuthenticationMaterial(
          reference: reference, target: url,
          payload: .cookie(
            snapshot, bearer: "SYNTHETIC-BEARER", transactionID: "SYNTHETIC-TRANSACTION"))
      })
  }
}

struct FilePipelineTests {
  private func pipeline(_ transport: any HTTPTransport, bundled: Bool = false) throws
    -> RequestPipeline
  {
    let clock = MonotonicRequestClock()
    let scheduler = try RequestScheduler(maximumRequests: 20, maximumPerOrigin: 4, clock: clock)
    if bundled {
      return RequestPipeline(
        transport: transport, scheduler: scheduler, clock: clock)
    }
    return RequestPipeline(
      transport: transport, scheduler: scheduler, clock: clock,
      gate: FileFixtureGate(), random: { 0.5 })
  }

  private func endpoint(
    _ url: URL, action: RequestAction = .write, idempotent: Bool = false,
    attempts: Int = 1, hops: Int = 0, method: String = "POST"
  ) throws -> PipelineEndpoint {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    return try PipelineEndpoint(
      key: EndpointKey(
        contractID: "X-MEDIA-01", channel: .web, operationID: nil,
        path: "/upload", encoding: .mediaUpload, profileVersion: 1),
      sourceDigest: "synthetic-file-fixture", baseURL: url, method: method,
      action: action, idempotent: idempotent, graphQL: false, requiredRoots: [], maximumBytes: 1024,
      timeout: TimeoutProfile(name: "file-fixture", idleSeconds: 7, overall: nil),
      headers: HeaderProfile.browser(
        BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime),
        origins: origins),
      redirects: RedirectPolicy(maximumHops: hops, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: attempts, initialDelay: 0, maximumDelay: 0),
      response: .empty)
  }

  private func run(
    _ fixture: FilePipelineFixture, transport: any HTTPTransport, bundled: Bool = false
  ) async throws -> Data {
    try await pipeline(transport, bundled: bundled).execute(
      endpoint: endpoint(fixture.url), context: fixture.context(), bodyFile: fixture.file,
      buildRequest: { fixture.request() }, decode: { $0.body },
      commit: { _, lease in try await fixture.owner.commit(lease) })
  }

  @Test func fileRouteAuthenticatesWithoutBuildingAnInMemoryBody() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    #expect(try await run(fixture, transport: transport).isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await transport.files == [fixture.file])
    #expect(await transport.bodies == [fixture.bytes])
    #expect(await transport.limits == [1024])
    let requests = await transport.uploaded
    let request = try #require(requests.first)
    #expect(requests.count == 1)
    #expect(request.url == fixture.url && request.httpMethod == "POST")
    #expect(request.httpBody == nil && request.httpBodyStream == nil)
    #expect(request.timeoutInterval == 7)
    #expect(request.value(forHTTPHeaderField: "Content-Length") == String(fixture.bytes.count))
    #expect(
      request.value(forHTTPHeaderField: "Content-Type")
        == "multipart/form-data; boundary=fixture-boundary")
    #expect(request.value(forHTTPHeaderField: "Cookie")?.contains("auth_token=SYNTHETIC") == true)
    #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-CSRF")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC-BEARER")
    #expect(request.value(forHTTPHeaderField: "x-client-transaction-id") == "SYNTHETIC-TRANSACTION")
    #expect(await fixture.owner.committed == [fixture.lease])
    // The caller, rather than the pipeline, owns body-file lifetime.
    #expect(try Data(contentsOf: fixture.file) == fixture.bytes)
    #expect(fixture.bytes.range(of: Data("SYNTHETIC".utf8)) == nil)
  }

  @Test func consecutiveUploadStepsWaitAtTheUnchangedLocalWindowWithoutReplay() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = FileCapacityClock()
    let scheduler = try RequestScheduler(maximumRequests: 10, clock: clock)
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let pipe = RequestPipeline(
      transport: transport, scheduler: scheduler,
      clock: clock, gate: FileFixtureGate(), random: { 0.5 })
    let endpoint = try endpoint(fixture.url)
    for _ in 0..<15 {
      _ = try await pipe.execute(
        endpoint: endpoint, context: fixture.context(), bodyFile: fixture.file,
        buildRequest: { fixture.request() }, decode: { $0.body },
        commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    #expect(await clock.waits == [.seconds(5)])
    #expect(await transport.uploaded.count == 15)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.count == 15)
    #expect(await scheduler.activeCount == 0)
  }

  private enum CapacityOutcome: CaseIterable, Sendable {
    case cancelled, superseded, http429, lostResponse
  }
  @Test(.timeLimit(.minutes(1)), arguments: CapacityOutcome.allCases)
  private func queuedWriteRechecksOwnershipAndServerLimitsAndNeverReplays(
    outcome: CapacityOutcome
  ) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = FilePipelinePause()
    let clock = FileCapacityClock(pause: pause)
    let scheduler = try RequestScheduler(maximumRequests: 10, clock: clock)
    let origin = try NetworkOrigin(fixture.url)
    for _ in 0..<10 {
      let permit = try await scheduler.acquire(origin: origin)
      await scheduler.release(permit)
    }
    let transport = RecordingFileTransport(
      outcome == .lostResponse
        ? .failure(.networkConnectionLost)
        : .response(NetworkResponse(url: fixture.url, status: 429)))
    let pipe = RequestPipeline(
      transport: transport, scheduler: scheduler, clock: clock,
      gate: FileFixtureGate(), random: { 0.5 })
    let endpoint = try endpoint(fixture.url)
    let task = Task {
      try await pipe.execute(
        endpoint: endpoint, context: fixture.context(), bodyFile: fixture.file,
        buildRequest: { fixture.request() }, decode: { $0.body },
        commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    await pause.waitForEntry()
    #expect(await transport.uploaded.isEmpty)
    #expect(await scheduler.activeCount == 0)
    switch outcome {
    case .cancelled: task.cancel()
    case .superseded:
      let prior = fixture.lease.credential
      let rotated = CredentialRef(
        account: prior.account, audience: prior.audience, mode: prior.mode,
        revision: prior.revision + 1)
      await fixture.owner.replace(
        RequestLease(
          credential: rotated, queryGeneration: fixture.lease.queryGeneration,
          requestID: fixture.lease.requestID))
    case .http429, .lostResponse: break
    }
    await pause.release()
    do {
      _ = try await task.value
      Issue.record("Queued failed write succeeded")
    } catch {
      switch outcome {
      case .cancelled:
        guard case RequestFailure.cancelled = error else { throw error }
      case .superseded:
        guard case RequestFailure.superseded = error else { throw error }
      case .http429, .lostResponse:
        guard case RequestFailure.envelope = error else { throw error }
      }
    }
    #expect(
      await transport.uploaded.count == ([.http429, .lostResponse].contains(outcome) ? 1 : 0))
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
    #expect(await scheduler.activeCount == 0)
    #expect(await clock.waits == [.seconds(5)])
  }

  @Test func bundledGateRejectsFixtureBeforeAuthenticationOrFileRead() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.removeItem(at: fixture.file)
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let failure = await #expect(throws: RequestFailure.self, "Unreviewed file endpoint ran") {
      _ = try await run(fixture, transport: transport, bundled: true)
    }
    guard case .unavailable = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
    #expect(await fixture.owner.committed.isEmpty)
  }

  private enum UnsafePolicy: CaseIterable, Sendable {
    case read, idempotent, retry, redirect, get, patch
  }
  @Test(arguments: UnsafePolicy.allCases)
  private func incompatibleEndpointPoliciesCannotUseFileRoute(policy: UnsafePolicy) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let method = policy == .get ? "GET" : (policy == .patch ? "PATCH" : "POST")
    let endpoint = try endpoint(
      fixture.url, action: policy == .read ? .read : .write, idempotent: policy == .idempotent,
      attempts: policy == .retry ? 2 : 1, hops: policy == .redirect ? 1 : 0, method: method)
    let failure = await #expect(throws: RequestFailure.self, "Unsafe file policy ran") {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint, context: fixture.context(), bodyFile: fixture.file,
        buildRequest: {
          var request = fixture.request()
          request.httpMethod = method
          return request
        }, decode: { $0.body }, commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    guard case .invalidRequest = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
  }

  private enum BodyConflict: CaseIterable, Sendable {
    case bytes, stream, missingType, jsonType, remoteFile
  }
  @Test(arguments: BodyConflict.allCases)
  private func conflictingBodiesAndNonMultipartRequestsFailClosed(conflict: BodyConflict)
    async throws
  {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let file = conflict == .remoteFile ? fixture.url : fixture.file
    let failure = await #expect(throws: RequestFailure.self, "Conflicting file body ran") {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(fixture.url), context: fixture.context(), bodyFile: file,
        buildRequest: {
          var request = fixture.request()
          switch conflict {
          case .bytes: request.httpBody = Data([9])
          case .stream: request.httpBodyStream = InputStream(data: Data([9]))
          case .missingType: request.setValue(nil, forHTTPHeaderField: "Content-Type")
          case .jsonType: request.setValue("application/json", forHTTPHeaderField: "Content-Type")
          case .remoteFile: break
          }
          return request
        }, decode: { $0.body }, commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    guard case .invalidRequest = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
  }

  private enum WrongIdentity: CaseIterable, Sendable { case anonymous, oauth, otherAudience }
  @Test(arguments: WrongIdentity.allCases)
  private func fileRouteRequiresCookieWebLease(identity: WrongIdentity) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let reference = CredentialRef(
      account: fixture.lease.credential.account,
      audience: identity == .oauth ? .xOAuth : .xchat,
      mode: identity == .oauth ? .bearerToken : .cookie, revision: 1)
    let lease =
      identity == .anonymous ? nil : RequestLease(credential: reference, queryGeneration: 1)
    let context = PipelineContext(
      lease: lease, validate: { _, _ in },
      authentication: { url, reference in
        await fixture.owner.authenticated()
        return AuthenticationMaterial(reference: reference, target: url, payload: .anonymous)
      })
    let failure = await #expect(throws: RequestFailure.self, "Wrong file identity ran") {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(fixture.url), context: context, bodyFile: fixture.file,
        buildRequest: { fixture.request() }, decode: { $0.body }, commit: { _, _ in })
    }
    guard case .invalidRequest = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
  }

  @Test(arguments: [301, 302, 303, 307, 308])
  func redirectsNeverReplayFileBody(status: Int) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(
        NetworkResponse(
          url: fixture.url, status: status,
          headers: ["Location": "https://other.fixture.invalid/steal"])))
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.uploaded.count == 1)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test(arguments: [429, 500, 503])
  func serviceFailuresNeverRetryFileWrites(status: Int) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: status)))
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.uploaded.count == 1)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
    #expect(FileManager.default.fileExists(atPath: fixture.file.path))
  }

  @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost, .cannotConnectToHost])
  func transportFailuresNeverRetryFileWrites(code: URLError.Code) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(.failure(code))
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.uploaded.count == 1)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test func missingBodyFileFailsWithoutOrdinarySendFallback() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.removeItem(at: fixture.file)
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.uploaded.count == 1)
    #expect(await transport.sent.isEmpty)
    #expect(await transport.bodies.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test func sendOnlyTransportDoesNotSilentlyReadOrSendTheFile() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = SendOnlyFileTransport()
    let failure = await #expect(
      throws: TransportError.self, "Default upload unexpectedly available"
    ) {
      _ = try await transport.upload(fixture.request(), fromFile: fixture.file, maximumBytes: 1024)
    }
    guard case .fileUploadUnavailable = failure else {
      Issue.record("Wrong failure")
      return
    }
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.sent == 0)
    #expect(await fixture.owner.committed.isEmpty)
    #expect(try Data(contentsOf: fixture.file) == fixture.bytes)
  }

  @Test func oversizedResponseKeepsItsFailureAndCannotCommit() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(.tooLarge)
    let failure = await #expect(throws: RequestFailure.self, "Oversized upload response committed")
    {
      _ = try await run(fixture, transport: transport)
    }
    guard case .envelope(let envelope) = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(envelope.transportFailure == .tooLarge)
    #expect(await transport.uploaded.count == 1)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test func cookieResponseEffectsRemainMandatoryForFileWrites() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(
        NetworkResponse(
          url: fixture.url, status: 204,
          headers: ["Set-Cookie": "ct0=SYNTHETIC-ROTATED; Secure; Path=/"])))
    let failure = await #expect(throws: RequestFailure.self, "Cookie rotation was ignored") {
      _ = try await run(fixture, transport: transport)
    }
    guard case .responseEffectsUnavailable = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.count == 1)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test func aRotatedCookieSnapshotAuthenticatesTheSessionsEarlierLease() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = try await fixture.jar.merge(
      [
        CookieRecord(
          name: "ct0", value: "SYNTHETIC-ROTATED", domain: "file.fixture.invalid")
      ], from: fixture.url, expected: fixture.lease.credential)
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    _ = try await run(fixture, transport: transport)
    let request = try #require(await transport.uploaded.first)
    #expect(request.value(forHTTPHeaderField: "x-csrf-token") == "SYNTHETIC-ROTATED")
    #expect(await fixture.owner.committed == [fixture.lease])
  }

  @Test func anotherSessionsCookieSnapshotCannotAuthenticateAnOldLease() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try await fixture.jar.advanceSession(
      to: fixture.lease.credential.account.sessionGeneration + 1)
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    await #expect(throws: RequestFailure.self) { try await run(fixture, transport: transport) }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 1)
    #expect(await fixture.owner.committed.isEmpty)
  }

  private enum WrongRequest: CaseIterable, Sendable { case origin, path, method }
  @Test(arguments: WrongRequest.allCases)
  private func requestMustMatchReviewedTargetBeforeFileDispatch(change: WrongRequest) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let failure = await #expect(throws: RequestFailure.self, "Mismatched target received file body")
    {
      _ = try await pipeline(transport).execute(
        endpoint: endpoint(fixture.url), context: fixture.context(), bodyFile: fixture.file,
        buildRequest: {
          var request = fixture.request()
          switch change {
          case .origin:
            request.url = URL(string: "https://other.fixture.invalid/upload?command=APPEND")
          case .path:
            request.url = URL(string: "https://file.fixture.invalid/other?command=APPEND")
          case .method: request.httpMethod = "PUT"
          }
          return request
        }, decode: { $0.body }, commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    guard case .invalidRequest = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
    #expect(await fixture.owner.committed.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func ownershipAndCancellationAreRecheckedAfterSchedulerSuspends(cancel: Bool) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = FilePipelinePause()
    let clock = MonotonicRequestClock()
    let scheduler = try RequestScheduler(
      maximumRequests: 10, maximumPerOrigin: 1, clock: PausedFileSchedulerClock(pause: pause))
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let pipe = RequestPipeline(
      transport: transport, scheduler: scheduler,
      clock: clock, gate: FileFixtureGate(), random: { 0.5 })
    let endpoint = try endpoint(fixture.url)
    let task = Task {
      try await pipe.execute(
        endpoint: endpoint, context: fixture.context(), bodyFile: fixture.file,
        buildRequest: { fixture.request() }, decode: { $0.body },
        commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    // This clock is used only by acquire, after authentication has already finished.
    await pause.waitForEntry()
    #expect(await fixture.owner.authentications == 1)
    if cancel {
      task.cancel()
    } else {
      let prior = fixture.lease.credential
      let rotated = CredentialRef(
        account: prior.account, audience: prior.audience, mode: prior.mode,
        revision: prior.revision + 1)
      await fixture.owner.replace(
        RequestLease(
          credential: rotated, queryGeneration: fixture.lease.queryGeneration,
          requestID: fixture.lease.requestID))
    }
    await pause.release()
    do {
      _ = try await task.value
      Issue.record("Stale or cancelled queued work dispatched")
    } catch {
      if cancel {
        guard case RequestFailure.cancelled = error else {
          Issue.record("Wrong cancellation failure")
          return
        }
      } else {
        guard case RequestFailure.superseded = error else {
          Issue.record("Wrong ownership failure")
          return
        }
      }
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
    #expect(await scheduler.activeCount == 0)
  }

  private enum OwnerChange: CaseIterable, Sendable { case account, session, revision, query }
  @Test(.timeLimit(.minutes(1)), arguments: OwnerChange.allCases, [false, true])
  private func changedOwnerCannotSendOrCommit(change: OwnerChange, afterSend: Bool) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = FilePipelinePause()
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)), pause: afterSend ? pause : nil)
    let pipe = try pipeline(transport)
    let endpoint = try endpoint(fixture.url)
    let context = fixture.context(authenticationPause: afterSend ? nil : pause)
    let task = Task {
      try await pipe.execute(
        endpoint: endpoint, context: context, bodyFile: fixture.file,
        buildRequest: { fixture.request() }, decode: { $0.body },
        commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    await pause.waitForEntry()
    let prior = fixture.lease.credential
    let account = AccountRef(
      id: change == .account ? AccountID(userID: "synthetic-other-owner") : prior.account.id,
      sessionGeneration: prior.account.sessionGeneration + (change == .session ? 1 : 0))
    let reference = CredentialRef(
      account: account, audience: prior.audience, mode: prior.mode,
      revision: prior.revision + (change == .revision ? 1 : 0))
    await fixture.owner.replace(
      RequestLease(
        credential: reference,
        queryGeneration: fixture.lease.queryGeneration + (change == .query ? 1 : 0),
        requestID: fixture.lease.requestID))
    await pause.release()
    let failure = await #expect(throws: RequestFailure.self, "Superseded file work succeeded") {
      _ = try await task.value
    }
    guard case .superseded = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.count == (afterSend ? 1 : 0))
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
  }

  private enum CancelStage: CaseIterable, Sendable { case authentication, upload, decode, commit }
  @Test(.timeLimit(.minutes(1)), arguments: CancelStage.allCases)
  private func cancellationAcrossSuspensionsCannotCommit(stage: CancelStage) async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = FilePipelinePause()
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)),
      pause: stage == .upload ? pause : nil)
    let context = fixture.context(
      authenticationPause: stage == .authentication ? pause : nil,
      commitPause: stage == .commit ? pause : nil)
    let pipe = try pipeline(transport)
    let endpoint = try endpoint(fixture.url)
    let task = Task {
      try await pipe.execute(
        endpoint: endpoint, context: context, bodyFile: fixture.file,
        buildRequest: { fixture.request() },
        decode: { envelope in
          if stage == .decode { await pause.pause() }
          return envelope.body
        }, commit: { _, lease in try await fixture.owner.commit(lease) })
    }
    await pause.waitForEntry()
    #expect(FileManager.default.fileExists(atPath: fixture.file.path))
    task.cancel()
    await pause.release()
    let failure = await #expect(throws: RequestFailure.self, "Cancelled file work succeeded") {
      _ = try await task.value
    }
    guard case .cancelled = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.count == (stage == .authentication ? 0 : 1))
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.committed.isEmpty)
    #expect(try Data(contentsOf: fixture.file) == fixture.bytes)
  }

  @Test func alreadyCancelledFileWorkNeverAuthenticatesOrReadsTheFile() async throws {
    let fixture = try await FilePipelineFixture.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let transport = RecordingFileTransport(
      .response(NetworkResponse(url: fixture.url, status: 204)))
    let task = Task {
      unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      return try await run(fixture, transport: transport)
    }
    let failure = await #expect(throws: RequestFailure.self, "Already cancelled work ran") {
      _ = try await task.value
    }
    guard case .cancelled = failure else {
      Issue.record("Wrong failure")
      return
    }
    #expect(await transport.uploaded.isEmpty)
    #expect(await transport.sent.isEmpty)
    #expect(await fixture.owner.authentications == 0)
    #expect(await fixture.owner.committed.isEmpty)
  }
}

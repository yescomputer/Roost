import Foundation
import RoostIdentity
import RoostNetworking
import Synchronization
import Testing

private struct ProtocolScenario: Sendable {
  let status: Int
  let headers: [String: String]
  let chunks: [Data]
  let started: AsyncStream<URLRequest>.Continuation?
  let gate: AsyncStream<Void>?
}

// URLProtocol requires inherited unchecked Sendable. All state added here is Mutex-protected;
// clients and request objects belong to Foundation's protocol callback machinery.
private final class FixtureProtocol: URLProtocol, @unchecked Sendable {
  static let scenarios = Mutex<[String: ProtocolScenario]>([:])
  private struct Work {
    var task: Task<Void, Never>?
    var stopped = false
  }
  private let work = Mutex(Work())
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let id = request.value(forHTTPHeaderField: "X-Test-ID"),
      let scenario = Self.scenarios.withLock({ $0[id] }), let url = request.url
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let request = self.request
    let task = Task { @Sendable [self, scenario, url, request] in
      scenario.started?.yield(request)
      if let gate = scenario.gate { for await _ in gate { break } }
      guard !Task.isCancelled else { return }
      guard
        let response = HTTPURLResponse(
          url: url, statusCode: scenario.status, httpVersion: "HTTP/1.1",
          headerFields: scenario.headers)
      else { return }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for data in scenario.chunks where !Task.isCancelled {
        client?.urlProtocol(self, didLoad: data)
      }
      if !Task.isCancelled { client?.urlProtocolDidFinishLoading(self) }
    }
    let stopped = work.withLock {
      $0.task = task
      return $0.stopped
    }
    if stopped { task.cancel() }
  }
  override func stopLoading() {
    let task = work.withLock {
      $0.stopped = true
      let task = $0.task
      $0.task = nil
      return task
    }
    task?.cancel()
  }
}

struct TransportTests {
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func megabyteChunkedResponsesPreserveBytesAndEnforceTheExactBudget(overflow: Bool) async throws {
    let id = UUID().uuidString
    let chunk = Data((0..<16_384).map { UInt8(truncatingIfNeeded: $0) })
    let body = (0..<256).reduce(into: Data()) { result, _ in
      result.append(chunk)
    }
    FixtureProtocol.scenarios.withLock {
      $0[id] = ProtocolScenario(
        status: 200, headers: [:], chunks: Array(repeating: chunk, count: 256),
        started: nil, gate: nil)
    }
    defer { _ = FixtureProtocol.scenarios.withLock { $0.removeValue(forKey: id) } }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    let transport = try URLSessionTransport(configuration: configuration)
    var request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/chunks")))
    request.setValue(id, forHTTPHeaderField: "X-Test-ID")
    if overflow {
      await #expect(throws: TransportError.self) {
        try await transport.send(request, maximumBytes: body.count - 1)
      }
    } else {
      let response = try await transport.send(request, maximumBytes: body.count)
      #expect(response.body == body)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [3, 8])
  func actualFileUploadUsesTheDelegateResponseBudget(limit: Int) async throws {
    let id = UUID().uuidString
    let started = AsyncStream<URLRequest>.makeStream()
    FixtureProtocol.scenarios.withLock {
      $0[id] = ProtocolScenario(
        status: 200, headers: [:], chunks: [Data("12345".utf8)],
        started: started.continuation, gate: nil)
    }
    defer { _ = FixtureProtocol.scenarios.withLock { $0.removeValue(forKey: id) } }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try Data("SYNTHETIC-UPLOAD".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    let transport = try URLSessionTransport(configuration: configuration)
    var request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/upload")))
    request.httpMethod = "POST"
    request.setValue(id, forHTTPHeaderField: "X-Test-ID")
    request.setValue("Bearer SYNTHETIC", forHTTPHeaderField: "Authorization")
    if limit < 5 {
      await #expect(throws: TransportError.self) {
        try await transport.upload(request, fromFile: file, maximumBytes: limit)
      }
    } else {
      let result = try await transport.upload(request, fromFile: file, maximumBytes: limit)
      #expect(result.status == 200 && result.body == Data("12345".utf8))
    }
    var events = started.stream.makeAsyncIterator()
    let sent = try #require(await events.next())
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC")
    #expect(try Data(contentsOf: file) == Data("SYNTHETIC-UPLOAD".utf8))
  }

  @Test func backgroundSessionsCannotClaimToRejectRedirects() throws {
    #expect(throws: TransportError.self) {
      try URLSessionTransport(
        configuration: .background(withIdentifier: "yes.computer.roost.tests.rejected-background"))
    }
    _ = try URLSessionTransport(configuration: .ephemeral)
    _ = try URLSessionTransport(configuration: .default)
  }

  @Test func actualURLSessionPreservesExplicitAuthorizationAndBoundsResponseBody() async throws {
    let id = UUID().uuidString
    let started = AsyncStream<URLRequest>.makeStream()
    FixtureProtocol.scenarios.withLock {
      $0[id] = ProtocolScenario(
        status: 200, headers: [:], chunks: [Data("12345".utf8)], started: started.continuation,
        gate: nil)
    }
    defer { _ = FixtureProtocol.scenarios.withLock { $0.removeValue(forKey: id) } }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    configuration.httpAdditionalHeaders = ["Authorization": "SHOULD-NOT-LEAK"]
    let transport = try URLSessionTransport(configuration: configuration)
    var request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/")))
    request.setValue(id, forHTTPHeaderField: "X-Test-ID")
    request.setValue("Bearer SYNTHETIC", forHTTPHeaderField: "Authorization")
    let response = try await transport.send(request, maximumBytes: 5)
    #expect(response.body == Data("12345".utf8))
    var iterator = started.stream.makeAsyncIterator()
    let sent = try #require(await iterator.next())
    #expect(sent.value(forHTTPHeaderField: "Authorization") == "Bearer SYNTHETIC")
    #expect(sent.value(forHTTPHeaderField: "Cookie") == nil)
    var anonymous = request
    anonymous.setValue(nil, forHTTPHeaderField: "Authorization")
    _ = try await transport.send(anonymous, maximumBytes: 5)
    let publicRequest = try #require(await iterator.next())
    #expect(publicRequest.value(forHTTPHeaderField: "Authorization") == nil)
    await #expect(throws: TransportError.self) {
      try await transport.send(request, maximumBytes: 4)
    }
  }

  @Test func cancellingURLSessionTerminatesWithoutWaitingForResponse() async throws {
    let id = UUID().uuidString
    let started = AsyncStream<URLRequest>.makeStream()
    let gate = AsyncStream<Void>.makeStream()
    FixtureProtocol.scenarios.withLock {
      $0[id] = ProtocolScenario(
        status: 200, headers: [:], chunks: [], started: started.continuation, gate: gate.stream)
    }
    defer {
      gate.continuation.finish()
      _ = FixtureProtocol.scenarios.withLock { $0.removeValue(forKey: id) }
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    let transport = try URLSessionTransport(configuration: configuration)
    var request = URLRequest(url: try #require(URL(string: "https://fixture.invalid/")))
    request.setValue(id, forHTTPHeaderField: "X-Test-ID")
    let task = Task { try await transport.send(request, maximumBytes: 10) }
    var iterator = started.stream.makeAsyncIterator()
    _ = await iterator.next()
    task.cancel()
    do {
      _ = try await task.value
      Issue.record("Cancellation returned success")
    } catch { #expect(ResponseDecoder.transportFailure(error) == .cancelled) }
  }

  @Test func test_NET_11_redirectWithoutLocationReturnsOriginalResponse() async throws {
    let id = UUID().uuidString
    FixtureProtocol.scenarios.withLock {
      $0[id] = ProtocolScenario(
        status: 302, headers: [:], chunks: [Data("original".utf8)], started: nil, gate: nil)
    }
    defer { _ = FixtureProtocol.scenarios.withLock { $0.removeValue(forKey: id) } }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureProtocol.self]
    let transport = try URLSessionTransport(configuration: configuration)
    let url = try #require(URL(string: "https://fixture.invalid/"))
    var request = URLRequest(url: url)
    request.setValue(id, forHTTPHeaderField: "X-Test-ID")
    let response = try await transport.send(request, maximumBytes: 20)
    #expect(response.status == 302)
    #expect(response.body == Data("original".utf8))
    let policy = try RedirectPolicy(allowedOrigins: [NetworkOrigin(url)])
    guard case .returnResponse = try policy.evaluate(request: request, response: response, hops: 0)
    else {
      Issue.record("Redirect was invented")
      return
    }
  }

  @Test func test_NET_12_redirectsStripCredentialsRejectDowngradesAndNeverReplayWrites() throws {
    let original = try #require(URL(string: "https://x.com/source"))
    let destination = try #require(URL(string: "https://api.x.com/target"))
    let policy = try RedirectPolicy(allowedOrigins: [
      NetworkOrigin(original), NetworkOrigin(destination),
    ])
    var request = URLRequest(url: original)
    for header in [
      "Authorization", "Cookie", "x-csrf-token", "x-client-transaction-id",
      "x-twitter-client-deviceid",
    ] { request.setValue("SYNTHETIC", forHTTPHeaderField: header) }
    let response = NetworkResponse(
      url: original, status: 302, headers: ["Location": destination.absoluteString])
    guard
      case .follow(let target, let crossOrigin) = try policy.evaluate(
        request: request, response: response, hops: 0)
    else {
      Issue.record("Expected redirect")
      return
    }
    #expect(crossOrigin)
    let next = RedirectPolicy.stripCredentials(request, target: target)
    #expect(next.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(next.value(forHTTPHeaderField: "Cookie") == nil)
    #expect(next.value(forHTTPHeaderField: "x-twitter-client-deviceid") == nil)
    #expect(throws: RedirectError.self) {
      try policy.evaluate(
        request: request,
        response: NetworkResponse(
          url: original, status: 302, headers: ["location": "http://x.com/"]), hops: 0)
    }
    request.httpMethod = "POST"
    #expect(throws: RedirectError.self) {
      try policy.evaluate(request: request, response: response, hops: 0)
    }
  }

  @Test func test_NET_13_HTTPAndServiceErrorsHaveIndependentPolicy() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/"))
    let response = NetworkResponse(
      url: url, status: 403, body: Data(#"{"errors":[{"code":500}]}"#.utf8))
    let web = try await ResponseDecoder.decode(response, mode: .cookie, revision: 2, graphQL: true)
    #expect(web.error.transportStatus == 403)
    #expect(web.error.serviceErrors.first?.code == 500)
    #expect(web.error.credentialRevision == 2)
    #expect(ResponseDecoder.transportFailure(URLError(.serverCertificateUntrusted)) == .tls)
    for mode in [AuthMode.cookie, .bearerToken] {
      for (status, code) in [(401, 89), (403, 239), (403, 32), (200, 353), (500, 500)] {
        let response = NetworkResponse(
          url: url, status: status, body: Data("{\"errors\":[{\"code\":\(code)}]}".utf8))
        let decoded = try await ResponseDecoder.decode(
          response, mode: mode, revision: 7, graphQL: true)
        #expect(decoded.error.transportStatus == status)
        #expect(decoded.error.serviceErrors.first?.code == code)
        #expect(decoded.error.authMode == mode)
      }
    }
  }

  /// Only a 204 may come without a body (a media upload's APPEND); any other empty answer is
  /// still malformed.
  @Test func onlyA204MayHaveNoBody() async throws {
    let url = URL(string: "https://upload.x.com/i/media/upload.json")!
    let empty = try await ResponseDecoder.decode(
      NetworkResponse(url: url, status: 204, body: Data()), mode: .cookie, revision: 1,
      graphQL: false)
    #expect(empty.data == nil && empty.error.serviceErrors.isEmpty && !empty.error.partialData)
    await #expect(throws: (any Error).self) {
      try await ResponseDecoder.decode(
        NetworkResponse(url: url, status: 200, body: Data()), mode: .cookie, revision: 1,
        graphQL: false)
    }
  }

  @Test func test_NET_17_partialDataAndMalformedErrorsDoNotBecomeEmptySuccess() async throws {
    let url = try #require(URL(string: "https://fixture.invalid/"))
    let mixed = NetworkResponse(
      url: url, status: 200,
      body: Data(#"{"data":{"items":[1,2]},"errors":[{"code":144,"message":"private"}]}"#.utf8))
    let result = try await ResponseDecoder.decode(mixed, mode: .cookie, revision: 1, graphQL: true)
    #expect(result.data == .object(["items": .array([.integer(1), .integer(2)])]))
    #expect(result.error.partialData)
    let malformed = NetworkResponse(
      url: url, status: 200, body: Data(#"{"data":{"items":[]},"errors":["broken"]}"#.utf8))
    let broken = try await ResponseDecoder.decode(
      malformed, mode: .cookie, revision: 1, graphQL: true)
    #expect(broken.error.serviceErrors.count == 1)
    #expect(broken.error.decodeIssues.first?.reason == .malformedError)
    let errors = NetworkResponse(
      url: url, status: 200, body: Data(#"{"errors":[{"code":89}]}"#.utf8))
    #expect(
      try await ResponseDecoder.decode(errors, mode: .cookie, revision: 1, graphQL: true).data
        == nil)
  }
}

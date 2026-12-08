import Foundation
import RoostDomain
import RoostLive
import RoostNetworking
import Testing

@testable import RoostSynthetic

private actor HardLaborHost: HTTPTransport {
  struct Reply {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var redirectedTo: URL?
  }
  private var reply = Reply(status: 404)
  private var error: (any Error)?
  private(set) var requests: [(url: String, headers: [String: String])] = []

  func serve(_ body: String, status: Int = 200, redirectedTo: URL? = nil) {
    error = nil
    reply = Reply(status: status, body: Data(body.utf8), redirectedTo: redirectedTo)
  }

  func serve(data: Data, status: Int = 200) {
    error = nil
    reply = Reply(status: status, body: data)
  }

  func fail(with error: any Error) {
    self.error = error
  }

  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    let url = try #require(request.url)
    requests.append((url.absoluteString, request.allHTTPHeaderFields ?? [:]))
    if let error { throw error }
    if reply.body.count > maximumBytes { throw TransportError.responseTooLarge }
    return NetworkResponse(
      url: reply.redirectedTo ?? url, status: reply.status, headers: reply.headers,
      body: reply.body)
  }
}

struct HardLaborListTests {
  @Test func filterListNormalizesDeduplicatesSortsAndMatchesInConstantTime() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let list = HardLaborFilterList(
      enabled: true,
      handles: [" @SpamBot ", "alpha_bot", "spambot", "", "bad handle", "with@at", "Beta01"],
      updatedAt: now)
    #expect(list.handles == ["alpha_bot", "beta01", "spambot"])
    #expect(!list.needsRefresh(now: now.addingTimeInterval(3600)))
    #expect(list.needsRefresh(now: now.addingTimeInterval(HardLaborFilterList.refreshInterval)))

    let matcher = list.makeMatcher()
    #expect(matcher.count == 3)
    #expect(matcher.matchedHandle("SPAMBOT") == "spambot")
    #expect(matcher.matchedHandle("@Beta01") == "beta01")
    #expect(matcher.matchedHandle("innocent") == nil)
    #expect(matcher.matchedHandle(nil) == nil)

    let disabled = HardLaborFilterList(enabled: false, handles: list.handles, updatedAt: now)
    #expect(disabled.makeMatcher().isEmpty)
    #expect(
      !disabled.needsRefresh(now: now.addingTimeInterval(HardLaborFilterList.refreshInterval)))

    let encoded = try JSONEncoder().encode(list)
    #expect(try JSONDecoder().decode(HardLaborFilterList.self, from: encoded) == list)

    let noncanonical = Data(#"{"enabled":true,"handles":["UpperCase"]}"#.utf8)
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode(HardLaborFilterList.self, from: noncanonical)
    }
  }

  @Test func clientFetchesValidPayloadWithoutCredentialsAndRejectsErrors() async throws {
    let host = HardLaborHost()
    let client = HardLaborListClient(transport: host)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    await host.serve(#"{"handles":[" @BotB ","botA","bota"]}"#)
    let ok = await client.fetchListed(now: now)
    #expect(ok == .success(HardLaborListedSnapshot(handles: ["bota", "botb"], fetchedAt: now)))
    let request = try #require(await host.requests.last)
    #expect(request.url == HardLaborFilterList.endpoint.absoluteString)
    #expect(request.headers["Cookie"] == nil && request.headers["Authorization"] == nil)

    await host.serve(#"{"handles":[]}"#)
    #expect(await client.fetchListed(now: now) == .failure(.empty))

    await host.serve("not-json")
    #expect(await client.fetchListed(now: now) == .failure(.unexpectedResponse))

    await host.serve(#"{"handles":["bot"]}"#, status: 429)
    #expect(await client.fetchListed(now: now) == .failure(.rateLimited))

    await host.serve(
      #"{"handles":["bot"]}"#, status: 200,
      redirectedTo: URL(string: "https://example.com/api/listed"))
    #expect(await client.fetchListed(now: now) == .failure(.unexpectedResponse))

    await host.serve(data: Data(repeating: 0x61, count: HardLaborListClient.maximumBytes + 1))
    #expect(await client.fetchListed(now: now) == .failure(.tooLarge))

    await host.fail(with: URLError(.notConnectedToInternet))
    #expect(await client.fetchListed(now: now) == .failure(.network))

    await host.fail(with: URLError(.cancelled))
    #expect(await client.fetchListed(now: now) == .failure(.cancelled))

    let synthetic = HardLaborListClient(transport: SyntheticRuleListHost())
    let syntheticResult = await synthetic.fetchListed(now: now)
    #expect(
      syntheticResult
        == .success(HardLaborListedSnapshot(handles: ["hardlabor_bot"], fetchedAt: now)))
  }
}

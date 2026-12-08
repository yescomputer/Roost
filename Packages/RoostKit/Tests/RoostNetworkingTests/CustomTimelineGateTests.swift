import Foundation
import RoostContracts
import RoostIdentity
import Testing

@testable import RoostNetworking

struct CustomTimelineGateTests {
  private func makeEndpoint(
    contractID: String = CustomTimelineOperationPolicy.contractID,
    operationID: String = "OpSyntheticGate01",
    operationName: String = "ListLatestTweetsTimeline",
    urlString: String? = nil,
    method: String = "GET",
    action: RequestAction = .read,
    idempotent: Bool = true,
    encoding: RequestEncoding = .getJSON,
    redirectHops: Int = 0
  ) throws -> PipelineEndpoint {
    let resolvedURL = try #require(
      URL(
        string: urlString
          ?? "https://x.com/i/api/graphql/\(operationID)/\(operationName)"))
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(resolvedURL)]
    let browser = try BrowserProfile(
      userAgent: "Mozilla/5.0", acceptLanguage: "en-US,en;q=0.9", source: .runtime)
    return try PipelineEndpoint(
      key: EndpointKey(
        contractID: contractID,
        channel: .web,
        operationID: operationID,
        path: "/i/api/graphql/\(operationID)/\(operationName)",
        encoding: encoding,
        profileVersion: 1),
      sourceDigest: "custom-v1:\(operationID)/\(operationName)",
      baseURL: resolvedURL,
      method: method,
      action: action,
      idempotent: idempotent,
      graphQL: true,
      requiredRoots: [],
      maximumBytes: 1_048_576,
      timeout: TimeoutProfile(name: "test", idleSeconds: 10, overall: .seconds(20)),
      headers: HeaderProfile.browser(browser, origins: origins),
      redirects: RedirectPolicy(maximumHops: redirectHops, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1))
  }

  @Test func bundledGatePermitsValidReadOnlyCustomTimelineAndRejectsWritesRedirectsOrMutations()
    throws
  {
    let clock = MonotonicRequestClock()
    let pipeline = RequestPipeline(
      transport: NullTransport(),
      scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
      clock: clock)

    let valid = try makeEndpoint()
    #expect(pipeline.permits(valid))

    // Non-zero redirect hops are refused for custom sniffed endpoints.
    let redirecting = try makeEndpoint(redirectHops: 1)
    #expect(!pipeline.permits(redirecting))

    // POST / write / postJSONString are refused.
    let postEndpoint = try makeEndpoint(method: "POST", encoding: .postObject)
    #expect(!pipeline.permits(postEndpoint))

    // Mutation operation names are refused even with GET.
    let mutationEndpoint = try makeEndpoint(operationName: "CreateTweet")
    #expect(!pipeline.permits(mutationEndpoint))

    // Foreign host is refused.
    let foreignEndpoint = try makeEndpoint(
      urlString: "https://api.x.com/i/api/graphql/OpSyntheticGate01/ListLatestTweetsTimeline")
    #expect(!pipeline.permits(foreignEndpoint))
  }
}

private struct NullTransport: HTTPTransport {
  func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
    throw URLError(.cannotConnectToHost)
  }
}

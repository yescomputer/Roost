import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol
import Synchronization

public enum SnoozeTopicSourceError: Error, Sendable { case unconfigured }

public struct SnoozeRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let payload: GraphQLPayload
  public let requestHeaders: [String: String]
}

public protocol SnoozeRequestCatalog: Sendable {
  func profile(browser: BrowserProfile) -> SnoozeRequestProfile?
}

public struct ReviewedSnoozeCatalog: SnoozeRequestCatalog {
  public init() {}
  public func profile(browser: BrowserProfile) -> SnoozeRequestProfile? {
    guard let record = EndpointRegistry.bundled.reviewed(.rweb018Web1),
      record.method == "GET", record.encoding == .getJSON, record.response == .json,
      record.bearer == .webClient, record.transactionID == .omitted,
      record.requestVariables.isEmpty, (try? record.variables())?.isEmpty == true,
      record.features == nil, record.fieldToggles == nil,
      record.resultPath == ["viewer_v2", "timeline_filters"], let url = record.baseURL
    else { return nil }
    return try? Self.make(record, url: url, browser: browser)
  }

  private static func make(_ record: ReviewedEndpoint, url: URL, browser: BrowserProfile) throws
    -> SnoozeRequestProfile
  {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    var extras = record.headers
    let contentType = extras.removeValue(forKey: "content-type")
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: true, requiredRoots: Set(record.requiredRoots),
      maximumBytes: 1024 * 1024,
      timeout: TimeoutProfile(name: "web-snooze-read", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: extras),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .cloudflare)
    return SnoozeRequestProfile(
      endpoint: endpoint, payload: try GraphQLPayload(variables: record.variables()),
      requestHeaders: contentType.map { ["Content-Type": $0] } ?? [:])
  }
}

/// Reads through the same credential, ownership and reviewed-record gates as timelines.
public struct LiveSnoozeTopicSource: SnoozeTopicSource {
  private let sender: LiveRequestSender
  private let catalog: (any SnoozeRequestCatalog)?

  public init(
    context: LiveRequestContext,
    catalog: (any SnoozeRequestCatalog)?
  ) {
    sender = context.sender
    self.catalog = catalog
  }

  public func read(owner: AccountRef) async throws -> [SnoozeTopic] {
    try Task.checkCancellation()
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.profile(browser: browser)
    else { throw SnoozeTopicSourceError.unconfigured }
    let endpoint = profile.endpoint
    let count = Mutex<Int?>(nil)
    return try await sender.send(
      endpoint, bearer: .webClient, owner: owner, browser: browser,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        record(endpoint, failure: failure, status: status, count: count.withLock { $0 })
      },
      build: {
        try .graphQL(endpoint, payload: profile.payload, headers: profile.requestHeaders)
      },
      decode: { envelope in
        guard let data = envelope.data else { throw SnoozeCatalogError.malformed }
        let topics = try SnoozeTopicCatalog.parseData(data)
        count.withLock { $0 = topics.count }
        return topics
      })
  }

  private func record(
    _ endpoint: PipelineEndpoint, failure: (any Error)?, status: Int?, count: Int?
  ) {
    sender.recordSnoozeRead(
      contractID: endpoint.key.contractID, failure: failure, status: status, count: count)
  }
}

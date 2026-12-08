import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText

public enum CustomTimelineProfileBuilder {
  static func profile(
    source: CustomTimelineSource, browser: BrowserProfile, maximumAttempts: Int = 2
  ) throws -> TimelineRequestProfile {
    try profile(
      operationID: source.operationID,
      operationName: source.operationName,
      variablesJSON: source.variablesJSON,
      featuresJSON: source.featuresJSON,
      fieldTogglesJSON: source.fieldTogglesJSON,
      browser: browser,
      maximumAttempts: maximumAttempts)
  }

  static func profile(
    candidate: SniffedTimelineCandidate, browser: BrowserProfile, maximumAttempts: Int = 1
  ) throws -> TimelineRequestProfile {
    try profile(
      operationID: candidate.operationID,
      operationName: candidate.operationName,
      variablesJSON: candidate.variablesJSON,
      featuresJSON: candidate.featuresJSON,
      fieldTogglesJSON: candidate.fieldTogglesJSON,
      browser: browser,
      maximumAttempts: maximumAttempts)
  }

  static func profile(
    operationID: String, operationName: String,
    variablesJSON: String, featuresJSON: String?, fieldTogglesJSON: String?,
    browser: BrowserProfile, maximumAttempts: Int = 2
  ) throws -> TimelineRequestProfile {
    guard
      let url = CustomTimelineOperationPolicy.baseURL(
        operationID: operationID, operationName: operationName)
    else {
      throw TimelineReadError.unconfigured
    }
    let baseVariables = try CustomTimelineSourceValidator.decodeObject(
      variablesJSON, name: "variables")
    let features = try featuresJSON.map {
      try CustomTimelineSourceValidator.decodeObject($0, name: "features")
    }
    let fieldToggles = try fieldTogglesJSON.map {
      try CustomTimelineSourceValidator.decodeObject($0, name: "fieldToggles")
    }
    let key = EndpointKey(
      contractID: CustomTimelineOperationPolicy.contractID,
      channel: .web,
      operationID: operationID,
      path: "/i/api/graphql/\(operationID)/\(operationName)",
      encoding: .getJSON,
      profileVersion: 1)
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let extras: [String: String] = [
      "x-twitter-active-user": "yes",
      "x-twitter-auth-type": "OAuth2Session",
      "x-twitter-client-language": "en",
    ]
    let endpoint = try PipelineEndpoint(
      key: key,
      sourceDigest: "custom-v1:\(operationID)/\(operationName)",
      baseURL: url,
      method: "GET",
      action: .read,
      idempotent: true,
      graphQL: true,
      requiredRoots: [],
      maximumBytes: 8 * 1024 * 1024,
      timeout: TimeoutProfile(name: "web-graphql-read", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: extras),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: maximumAttempts),
      challenge: .cloudflare)
    let normalization = try NormalizationProfile(
      name: "custom." + operationName,
      version: 1,
      timelinePath: [],
      indexUnit: .unicodeScalar)
    return TimelineRequestProfile(
      endpoint: endpoint,
      normalization: normalization,
      shape: .discoveredURT,
      bearer: .webClient,
      transactionIDs: true,
      requestHeaders: ["Content-Type": "application/json"],
      acceptsCursor: true,
      payload: { request in
        var merged = baseVariables
        if let cursor = request.cursor, !cursor.token.isEmpty {
          merged["cursor"] = .string(cursor.token)
        }
        return try GraphQLPayload(
          variables: merged, features: features, fieldToggles: fieldToggles)
      })
  }

  public static func summarize(_ batch: NormalizedBatch) -> SniffedTimelinePreview {
    var entryCount = 0
    for instruction in batch.patch.instructions {
      switch instruction {
      case .add(let entries): entryCount += entries.count
      case .pin, .replace: entryCount += 1
      default: break
      }
    }
    var authors: [String] = []
    for user in batch.entities.users {
      if case .value(let handle) = user.username, !handle.isEmpty {
        let formatted = "@" + handle
        if !authors.contains(formatted) { authors.append(formatted) }
      } else if case .value(let name) = user.name, !name.isEmpty {
        if !authors.contains(name) { authors.append(name) }
      }
      if authors.count >= 3 { break }
    }
    var snippets: [String] = []
    for post in batch.entities.posts {
      guard case .value(let content) = post.content else { continue }
      let raw: String
      switch content {
      case .plain(let doc), .note(let doc):
        raw = doc.rawText
      case .article(let article):
        raw = article.title ?? article.preview ?? ""
      }
      let clean =
        raw
        .components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.isEmpty }
        .joined(separator: " ")
      guard !clean.isEmpty else { continue }
      let clipped =
        clean.unicodeScalars.count > 80
        ? String(clean.unicodeScalars.prefix(80)) + "…" : clean
      if !snippets.contains(clipped) { snippets.append(clipped) }
      if snippets.count >= 3 { break }
    }
    return SniffedTimelinePreview(
      postCount: batch.entities.posts.count,
      entryCount: entryCount,
      hasBottomCursor: batch.patch.cursors[.bottom] != nil,
      sampleAuthors: authors,
      sampleSnippets: snippets)
  }
}

/// Runs one non-persisted test read for a sniffed candidate through the owner's `LiveRequestContext`
/// and summarizes the normalized URT batch before saving the source.
public struct LiveCustomTimelinePreviewer: CustomTimelinePreviewing {
  private let context: LiveRequestContext

  public init(context: LiveRequestContext) {
    self.context = context
  }

  public func preview(_ candidate: SniffedTimelineCandidate, owner: AccountRef) async throws
    -> SniffedTimelinePreview
  {
    guard let browser = await context.sender.service.browserProfile(for: owner) else {
      throw TimelineReadError.unconfigured
    }
    let profile = try CustomTimelineProfileBuilder.profile(
      candidate: candidate, browser: browser, maximumAttempts: 1)
    guard
      context.sender.permits(
        profile.endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs)
    else {
      throw TimelineReadError.unconfigured
    }
    let query = QueryIdentity(account: owner.id, timeline: .custom, owner: "preview")
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    let headers = profile.requestHeaders
    let endpoint = profile.endpoint
    let data = try await context.sender.send(
      endpoint,
      bearer: profile.bearer,
      transactionIDs: profile.transactionIDs,
      owner: owner,
      browser: browser,
      challengePolicy: .recoverAndReplay,
      record: { _, _ in },
      build: {
        var request = try GraphQLEncoder.encode(
          url: endpoint.baseURL, payload: payload, encoding: endpoint.key.encoding)
        for (name, value) in headers where request.value(forHTTPHeaderField: name) == nil {
          request.setValue(value, forHTTPHeaderField: name)
        }
        return request
      },
      decode: { envelope in
        guard let data = envelope.data else { throw NormalizationError.missingTimeline }
        return data
      })
    let batch = try await profile.shape.normalize(
      data,
      profile: profile.normalization,
      context: NormalizationContext(
        query: query, direction: .refresh, responseRevision: UUID().uuidString))
    return CustomTimelineProfileBuilder.summarize(batch)
  }
}

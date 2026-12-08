public import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPlatform
import RoostProtocol

public enum TypeaheadSearchError: Error, Sendable, Equatable {
  /// No reviewed record, no usable browser profile, or text the observation did not cover.
  case unavailable
}

/// The reviewed read profile for X-REST-24: the three fixed `include_ext` flags come from the
/// record, while the entry point's own items are added by the caller.
public struct TypeaheadRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let fixedQuery: [URLQueryItem]
}

public protocol TypeaheadRequestCatalog: Sendable {
  func profile(browser: BrowserProfile) -> TypeaheadRequestProfile?
}

public struct ReviewedTypeaheadCatalog: TypeaheadRequestCatalog {
  public init() {}
  public func profile(browser: BrowserProfile) -> TypeaheadRequestProfile? {
    guard let record = EndpointRegistry.bundled.reviewed(.xRest24Web1),
      record.method == "GET", record.encoding == .getJSON, record.response == .json,
      record.operationID == nil, record.requestVariables.isEmpty, let url = record.baseURL
    else { return nil }
    return try? Self.make(record, url: url, browser: browser)
  }

  static func make(_ record: ReviewedEndpoint, url: URL, browser: BrowserProfile) throws
    -> TypeaheadRequestProfile
  {
    // Every host in the record is one origin; the address itself is never derived elsewhere.
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: false,
      requiredRoots: Set(record.requiredRoots), maximumBytes: 512 * 1024,
      timeout: TimeoutProfile(name: "web-typeahead", idleSeconds: 15, overall: .seconds(30)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: record.headers),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .cloudflare)
    return TypeaheadRequestProfile(
      endpoint: endpoint, bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required, fixedQuery: record.queryItems)
  }
}

public struct LiveTypeaheadSearch: TypeaheadSearching {
  private let sender: LiveRequestSender
  private let catalog: (any TypeaheadRequestCatalog)?

  public init(context: LiveRequestContext, catalog: (any TypeaheadRequestCatalog)?) {
    sender = context.sender
    self.catalog = catalog
  }

  public func typeahead(context: TypeaheadContext, text: String, owner: AccountRef) async throws
    -> TypeaheadResults
  {
    try Task.checkCancellation()
    guard let query = context.query(for: text),
      let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.profile(browser: browser),
      sender.permits(profile.endpoint, bearer: profile.bearer)
    else { throw TypeaheadSearchError.unavailable }
    let parameters = context.parameters
    var items = profile.fixedQuery
    items.append(URLQueryItem(name: "q", value: query))
    items.append(URLQueryItem(name: "src", value: parameters.source))
    items.append(URLQueryItem(name: "result_type", value: parameters.resultType))
    if let topicType = parameters.topicType {
      items.append(URLQueryItem(name: "topic_type", value: topicType))
    }
    if parameters.sendsContextText {
      items.append(URLQueryItem(name: "context_text", value: ""))
    }
    var components = URLComponents(
      url: profile.endpoint.baseURL, resolvingAgainstBaseURL: false)
    components?.queryItems = items.sorted { $0.name < $1.name }
    guard let address = components?.url else { throw TypeaheadSearchError.unavailable }
    let endpoint = profile.endpoint
    return try await sender.send(
      endpoint, bearer: profile.bearer, transactionIDs: profile.transactionIDs, owner: owner,
      browser: browser,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        sender.recordTypeahead(
          contractID: endpoint.key.contractID, context: context, failure: failure, status: status)
      },
      build: { URLRequest(url: address) },
      decode: { envelope in
        guard let data = envelope.data else { throw TypeaheadSearchError.unavailable }
        return try TypeaheadNormalizer.decode(data, context: context, query: query)
      })
  }
}

public struct GifRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let payload: GraphQLPayload
  public let requestHeaders: [String: String]
}

public protocol GifRequestCatalog: Sendable {
  func category(browser: BrowserProfile) -> GifRequestProfile?
  func search(browser: BrowserProfile) -> GifRequestProfile?
}

public struct ReviewedGifCatalog: GifRequestCatalog {
  public init() {}
  public func category(browser: BrowserProfile) -> GifRequestProfile? {
    Self.profile(id: .rweb061Web1, browser: browser)
  }
  public func search(browser: BrowserProfile) -> GifRequestProfile? {
    Self.profile(id: .rweb062Web1, browser: browser)
  }
  static func profile(id: EndpointID, browser: BrowserProfile) -> GifRequestProfile? {
    guard let record = EndpointRegistry.bundled.reviewed(id), record.method == "GET",
      record.encoding == .getJSON, record.response == .json, record.bearer == .webClient,
      let url = record.baseURL
    else { return nil }
    return try? Self.make(record, url: url, browser: browser)
  }
  static func make(_ record: ReviewedEndpoint, url: URL, browser: BrowserProfile) throws
    -> GifRequestProfile
  {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    var extras = record.headers
    let contentType = extras.removeValue(forKey: "content-type")
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: true, requiredRoots: Set(record.requiredRoots),
      maximumBytes: 2 * 1024 * 1024,
      timeout: TimeoutProfile(name: "web-gif-read", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: extras),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 2),
      challenge: .cloudflare)
    return GifRequestProfile(
      endpoint: endpoint, payload: try GraphQLPayload(variables: record.variables()),
      requestHeaders: contentType.map { ["Content-Type": $0] } ?? [:])
  }
}

public struct LiveGifSearch: GifSearching {
  private let sender: LiveRequestSender
  private let catalog: (any GifRequestCatalog)?

  public init(context: LiveRequestContext, catalog: (any GifRequestCatalog)?) {
    sender = context.sender
    self.catalog = catalog
  }

  public func category(_ category: GifCategory, owner: AccountRef) async throws -> GifPage {
    guard let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.category(browser: browser),
      sender.permits(profile.endpoint, bearer: .webClient)
    else { throw TypeaheadSearchError.unavailable }
    let endpoint = profile.endpoint
    return try await sender.send(
      endpoint, bearer: .webClient, owner: owner, browser: browser,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        self.report(endpoint, kind: "category", failure: failure, status: status, page: nil)
      },
      build: {
        try .graphQL(endpoint, payload: profile.payload, headers: profile.requestHeaders)
      },
      decode: { envelope in
        guard let data = envelope.data else { throw GifDecodingError.unusable }
        return try GifCatalogNormalizer.category(data, category: category)
      })
  }

  public func search(_ query: String, cursor: String?, owner: AccountRef) async throws
    -> GifPage
  {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 64,
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
      cursor.map({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true,
      let browser = await sender.service.browserProfile(for: owner),
      let profile = catalog?.search(browser: browser),
      sender.permits(profile.endpoint, bearer: .webClient)
    else { throw TypeaheadSearchError.unavailable }
    var items: [String: JSONValue] = ["query": .string(trimmed)]
    if let cursor { items["cursor"] = .string(cursor) }
    let endpoint = profile.endpoint
    let merged = try EndpointRegistry.bundled.reviewed(.rweb062Web1)?
      .variables(adding: items)
    guard let variables = merged else { throw TypeaheadSearchError.unavailable }
    let body = try GraphQLPayload(variables: variables, features: profile.payload.features)
    return try await sender.send(
      endpoint, bearer: .webClient, owner: owner, browser: browser,
      challengePolicy: .recoverAndReplay,
      record: { failure, status in
        self.report(endpoint, kind: "search", failure: failure, status: status, page: nil)
      },
      build: { try .graphQL(endpoint, payload: body, headers: profile.requestHeaders) },
      decode: { envelope in
        guard let data = envelope.data else { throw GifDecodingError.unusable }
        return try GifCatalogNormalizer.search(data)
      })
  }

  private func report(
    _ endpoint: PipelineEndpoint, kind: String, failure: (any Error)?, status: Int?,
    page: GifPage?
  ) {
    sender.recordGifRead(
      contractID: endpoint.key.contractID, kind: kind, failure: failure, status: status, page: page)
  }
}

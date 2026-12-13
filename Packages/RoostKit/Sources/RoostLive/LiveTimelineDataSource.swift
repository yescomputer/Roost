import Foundation
import RoostContracts
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
public import RoostPlatform
public import RoostProtocol

/// The page a timeline request asks for: its query, direction and the direction's cursor.
public struct TimelinePageRequest: Sendable {
  public let query: QueryIdentity
  public let direction: LoadDirection
  public let cursor: TimelineCursor?
}

/// Where a timeline request's `Authorization` comes from.
public enum TimelineBearer: Sendable {
  case none
  /// The public web client token read at runtime (`WebClientMaterialCache`).
  case webClient
  /// A fixed value; only synthetic tests use it.
  case fixed(String)
}

/// A reviewed request description for one kind of timeline: endpoint and header profile, how
/// variables and features are built, and where the response timeline lives.
public struct TimelineRequestProfile: Sendable {
  public let endpoint: PipelineEndpoint
  public let normalization: NormalizationProfile
  public let shape: TimelineResponseShape
  public let bearer: TimelineBearer
  public let transactionIDs: Bool
  public let acceptsCursor: Bool
  /// Headers set on the request itself (for example the observed `Content-Type`), outside the
  /// browser header profile.
  public let requestHeaders: [String: String]
  public let payload: @Sendable (TimelinePageRequest) throws -> GraphQLPayload

  public init(
    endpoint: PipelineEndpoint, normalization: NormalizationProfile,
    shape: TimelineResponseShape = .urt, bearer: TimelineBearer, transactionIDs: Bool,
    requestHeaders: [String: String] = [:], acceptsCursor: Bool = true,
    payload: @escaping @Sendable (TimelinePageRequest) throws -> GraphQLPayload
  ) {
    self.endpoint = endpoint
    self.normalization = normalization
    self.shape = shape
    self.bearer = bearer
    self.transactionIDs = transactionIDs
    self.acceptsCursor = acceptsCursor
    self.requestHeaders = requestHeaders
    self.payload = payload
  }
}

public protocol TimelineRequestCatalog: Sendable {
  /// The account's own browser profile shapes the request headers.
  func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile?
}

/// How a live read ended, in value-free terms for Debug probe records: an outcome category,
/// the HTTP status and X's service error codes.
public enum RequestOutcome {
  public static func describe(_ failure: any Error) -> (outcome: String, status: Int?, codes: [Int])
  {
    switch failure {
    case let request as RequestFailure:
      switch request {
      case .envelope(let envelope):
        return (
          envelope.transportFailure.map { "transport-\($0)" } ?? "envelope",
          envelope.transportStatus, envelope.serviceErrors.compactMap(\.code)
        )
      case .challenged: return ("challenged", nil, [])
      case .unavailable: return ("unavailable", nil, [])
      case .superseded: return ("superseded", nil, [])
      case .cancelled: return ("cancelled", nil, [])
      case .invalidRequest: return ("invalid-request", nil, [])
      case .missingCSRF: return ("missing-csrf", nil, [])
      case .responseEffectsUnavailable: return ("response-effects-unavailable", nil, [])
      case .commitFailed(let category): return ("commit-failed-\(category.rawValue)", nil, [])
      case .processing(let category): return ("processing-\(category.rawValue)", nil, [])
      case .scheduling(let error):
        switch error {
        case .invalidPolicy: return ("scheduling-invalid-policy", nil, [])
        case .localThrottle: return ("scheduling-local-throttle", nil, [])
        case .serverBackoff: return ("scheduling-server-backoff", nil, [])
        }
      }
    case let material as WebClientMaterialError: return ("material-\(material)", nil, [])
    case is URLError, is TransportError:
      return ("transport-\(ResponseDecoder.transportFailure(failure).rawValue)", nil, [])
    case is CancellationError: return ("cancelled", nil, [])
    case is AccountSettingsError: return ("unconfigured", nil, [])
    default: return ("failed", nil, [])
    }
  }
}

/// Loads timeline pages through the account's request context and the request pipeline. Each
/// attempt captures the page's own session and query generation and waits only for the account's
/// verification bridge when challenged.
public struct LiveTimelineDataSource: TimelineDataSource {
  let sender: LiveRequestSender
  let service: AccountService
  let pipeline: RequestPipeline
  let catalog: (any TimelineRequestCatalog)?
  let challenges: ChallengeCoordinator
  let transactions: (any TransactionStamping)?
  let webClient: (any WebClientMaterialProviding)?
  let customSources: (any CustomTimelineSourceStoring)?
  let observations: RequestObservationClock

  /// The context's reporter receives a value-free record of every attempt and each raw
  /// response's `data` with its contract ID, for the approved Debug live probes whose fixtures
  /// are redacted before anything leaves the sandbox.
  public init(
    context: LiveRequestContext,
    catalog: (any TimelineRequestCatalog)?,
    customSources: (any CustomTimelineSourceStoring)? = nil
  ) {
    self.sender = context.sender
    self.service = context.sender.service
    self.pipeline = context.sender.pipeline
    self.catalog = catalog
    self.challenges = context.challenges
    self.transactions = context.sender.transactions
    self.webClient = context.sender.webClient
    self.customSources = customSources
    self.observations = context.observations
  }

  public func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    let typed = TimelineQuery(query)
    if !query.excludedTopicIDs.isEmpty {
      guard case .home(_, .ranked, _) = typed else {
        unconfigured(ticket, contractID: nil, reason: "unsupported-topic-exclusions")
        throw TimelineReadError.unconfigured
      }
    }
    if await service.sessionStatus(for: ticket.binding.account.id) == .recoverableInvalidSession {
      throw AccountServiceError.notReady
    }
    guard let browser = await service.browserProfile(for: ticket.binding.account) else {
      unconfigured(ticket, contractID: nil, reason: "no-browser-profile")
      throw TimelineReadError.unconfigured
    }
    if query.timeline == .exploreSegment || query.timeline == .newsStory {
      return try await exploreComposite(ticket, browser: browser)
    }
    if query.timeline == .user || query.timeline == .userName {
      return try await performWithChallengeRecovery(
        coordinator: challenges, account: ticket.binding.account
      ) {
        try await userPage(ticket, browser: browser)
      }
    }
    // A list's or community's page refreshes with its header when that read may be sent;
    // further pages, and pages without it, read the posts alone.
    if ticket.direction == .refresh,
      let headerLookup = Self.headerLookup(for: typed),
      let header = catalog?.profile(
        for: headerLookup.queryIdentity(account: query.account), browser: browser),
      pipeline.permits(header.endpoint), !header.transactionIDs || transactions != nil,
      let posts = catalog?.profile(for: query, browser: browser),
      pipeline.permits(posts.endpoint), !posts.transactionIDs || transactions != nil
    {
      return try await performWithChallengeRecovery(
        coordinator: challenges, account: ticket.binding.account
      ) {
        try await headedPage(ticket, header: header, posts: posts, browser: browser)
      }
    }
    let resolvedProfile: TimelineRequestProfile?
    if query.timeline == .custom {
      guard case .custom(let account, let customOwner) = typed,
        account == ticket.binding.account.id,
        let customSources,
        let source = try? await customSources.source(
          id: customOwner.sourceID, owner: ticket.binding.account)
      else {
        unconfigured(ticket, contractID: nil, reason: "no-custom-source")
        throw TimelineReadError.unconfigured
      }
      resolvedProfile = try? CustomTimelineProfileBuilder.profile(source: source, browser: browser)
    } else {
      resolvedProfile = catalog?.profile(for: query, browser: browser)
    }
    guard let profile = resolvedProfile, profile.endpoint.graphQL
    else {
      unconfigured(ticket, contractID: nil, reason: "no-reviewed-request")
      throw TimelineReadError.unconfigured
    }
    // A request the gate would refuse is not prepared at all: no material is read for it.
    guard pipeline.permits(profile.endpoint) else {
      unconfigured(ticket, contractID: profile.endpoint.key.contractID, reason: "not-enabled")
      throw TimelineReadError.unconfigured
    }
    // Excluded topics come from the account's own snooze choices; X ignores any it does not
    // know, so the page is read without first re-reading the topic catalog.
    if case .webClient = profile.bearer, webClient == nil { throw TimelineReadError.unconfigured }
    let stamping: (any TransactionStamping)?
    if profile.transactionIDs {
      // A profile that needs transaction IDs cannot fall back to sending none.
      guard let transactions else { throw TimelineReadError.unconfigured }
      stamping = transactions
    } else {
      stamping = nil
    }
    guard profile.acceptsCursor || ticket.direction == .refresh else {
      unconfigured(
        ticket, contractID: profile.endpoint.key.contractID, reason: "pagination-unavailable")
      throw TimelineReadError.unconfigured
    }
    let page = TimelinePageRequest(
      query: query, direction: ticket.direction, cursor: profile.acceptsCursor ? ticket.cursor : nil
    )
    let payload = try profile.payload(page)
    let method = profile.endpoint.method
    return try await performWithChallengeRecovery(
      coordinator: challenges, account: ticket.binding.account
    ) {
      // A Likes directory is offered only on the account's own post; X answers any other
      // post's directory itself, so no detail read precedes it.
      if case .postInteractions(let account, _, .likes) = typed,
        account != ticket.binding.account.id
      {
        throw NormalizationError.unexpectedIdentity
      }
      // Each attempt records the material revision its own headers used.
      return try await attempt(
        ticket, profile: profile, browser: browser, payload: payload,
        transactions: stamping.map { TransactionContext(stamping: $0, method: method) })
    }
  }

  /// The pages whose subject is read as their header, mapped to their typed `EntityLookup`.
  static func headerLookup(for query: TimelineQuery?) -> EntityLookup? {
    switch query {
    case .list(_, let id): .listHeader(id)
    case .community(_, let id, _): .communityHeader(id)
    default: nil
    }
  }

  func attempt(
    _ ticket: TimelineLoadTicket, profile: TimelineRequestProfile, browser: BrowserProfile,
    payload: GraphQLPayload, transactions: TransactionContext?,
    continuing requestLease: RequestLease? = nil,
    combine: (@Sendable (NormalizedBatch) throws -> NormalizedBatch)? = nil, staged: Bool = false
  ) async throws -> TimelineReadDelivery {
    let endpoint = profile.endpoint
    let normalization = profile.normalization
    let shape = profile.shape
    let query = ticket.binding.query
    let direction = ticket.direction
    let headers = profile.requestHeaders
    let sender = sender
    do {
      let result = try await sender.sendPage(
        endpoint,
        bearer: profile.bearer,
        transactions: transactions,
        owner: ticket.binding.account,
        browser: browser,
        queryGeneration: ticket.generation,
        readNotBefore: ticket.readNotBefore,
        continuing: requestLease,
        build: {
          var request = try GraphQLEncoder.encode(
            url: endpoint.baseURL, payload: payload, encoding: endpoint.key.encoding)
          for (name, value) in headers where request.value(forHTTPHeaderField: name) == nil {
            request.setValue(value, forHTTPHeaderField: name)
          }
          return request
        },
        decode: { envelope, revision in
          // Errors on fields inside a returned page (a list banner, one unavailable result)
          // leave the rest to the normalizer, which skips what is missing. For these reads an
          // error about the request as a whole is the answer, even beside data.
          let strict: Bool
          switch TimelineQuery(ticket.binding.query) {
          case .search(_, _, .list), .notifications, .bookmarks, .explore, .exploreSegment,
            .newsStory, .connectPeople:
            strict = true
          default: strict = false
          }
          if strict,
            !envelope.error.serviceErrors.allSatisfy({
              RequestPipeline.isPeripheral($0, in: envelope.data)
            })
          {
            throw RequestFailure.envelope(envelope.error)
          }
          guard let data = envelope.data else { throw NormalizationError.missingTimeline }
          sender.observeResponse(endpoint.key.contractID, data)
          let normalized = try await shape.normalize(
            data, profile: normalization,
            context: NormalizationContext(
              query: query, direction: direction, responseRevision: revision))
          var batch = try combine?(normalized) ?? normalized
          batch.requestObservation = envelope.observation
          return (batch, envelope.error.transportStatus)
        })
      record(
        ticket, profile: profile, batch: result.value, staged: staged, httpStatus: result.status)
      return TimelineReadDelivery(batch: result.value, lease: result.lease, receivedAt: Date())
    } catch {
      record(ticket, profile: profile, failure: error)
      throw error
    }
  }

  public func validate(_ lease: RequestLease) async throws {
    try await service.validateRequest(SessionRequest(lease: lease, scope: .page))
  }

  public func release(_ lease: RequestLease) async {
    await service.finishRequest(id: lease.requestID, account: lease.credential)
  }

  /// Cursor positions by kind only: module and gap positions name entries, which carry IDs.
  static func category(_ position: CursorPosition) -> String {
    switch position {
    case .top: "top"
    case .bottom: "bottom"
    case .gap: "gap"
    case .showMore: "showMore"
    case .unknown: "unknown"
    }
  }

  func unconfigured(_ ticket: TimelineLoadTicket, contractID: String?, reason: String) {
    sender.recordTimelineUnconfigured(ticket, contractID: contractID, reason: reason)
  }

  func record(
    _ ticket: TimelineLoadTicket, profile: TimelineRequestProfile, batch: NormalizedBatch? = nil,
    failure: (any Error)? = nil, staged: Bool = false, httpStatus: Int? = nil
  ) {
    sender.recordTimelineRead(
      ticket, profile: profile, batch: batch, failure: failure, staged: staged,
      httpStatus: httpStatus)
  }
}

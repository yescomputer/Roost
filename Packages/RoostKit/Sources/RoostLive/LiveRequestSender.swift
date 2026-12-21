import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostPlatform
import Synchronization

/// Explicit challenge handling policy for `LiveRequestSender`. Non-idempotent writes must keep
/// `.stopWithoutReplay` so a Cloudflare/access challenge never replays a side effect.
public enum ChallengePolicy: Sendable, Equatable {
  case recoverAndReplay
  case stopWithoutReplay
}

/// The account request context every live write and settings read goes through: the web
/// client's token, transaction material and the request's ownership around one pipeline run.
/// Each `Live*` type keeps only its body, its confirmation and its report.
struct LiveRequestSender: Sendable {
  let service: AccountService
  let observations: RequestObservationClock
  let pipeline: RequestPipeline
  let challenges: ChallengeCoordinator
  let webClient: (any WebClientMaterialProviding)?
  let transactions: (any TransactionStamping)?
  let credentialRecovery: (any SessionCredentialRecovering)?
  #if DEBUG
    /// Debug probes only: each raw answer with its contract ID, and each step's value-free report.
    let responses: (@Sendable (String, JSONValue) -> Void)?
    let report: ProbeReporter?

    init(
      service: AccountService, pipeline: RequestPipeline,
      challenges: ChallengeCoordinator = ChallengeCoordinator(),
      webClient: (any WebClientMaterialProviding)?, transactions: (any TransactionStamping)?,
      credentialRecovery: (any SessionCredentialRecovering)? = nil,
      responses: (@Sendable (String, JSONValue) -> Void)?, report: ProbeReporter?,
      observations: RequestObservationClock? = nil
    ) {
      self.service = service
      self.observations = observations ?? service.observations
      self.pipeline = pipeline
      self.challenges = challenges
      self.webClient = webClient
      self.transactions = transactions
      self.credentialRecovery = credentialRecovery
      self.responses = responses
      self.report = report
    }
  #else
    init(
      service: AccountService, pipeline: RequestPipeline,
      challenges: ChallengeCoordinator = ChallengeCoordinator(),
      webClient: (any WebClientMaterialProviding)?, transactions: (any TransactionStamping)?,
      credentialRecovery: (any SessionCredentialRecovering)? = nil,
      observations: RequestObservationClock? = nil
    ) {
      self.service = service
      self.observations = observations ?? service.observations
      self.pipeline = pipeline
      self.challenges = challenges
      self.webClient = webClient
      self.transactions = transactions
      self.credentialRecovery = credentialRecovery
    }
  #endif

  /// Whether the gate allows the endpoint and the material it is signed with is configured; a
  /// request that needs transaction IDs never falls back to sending none.
  func permits(_ endpoint: PipelineEndpoint, bearer: TimelineBearer, transactionIDs: Bool = false)
    -> Bool
  {
    guard pipeline.permits(endpoint), !transactionIDs || transactions != nil else { return false }
    if case .webClient = bearer { return webClient != nil }
    return true
  }

  /// Sends once through the owner's request context. Web client and transaction material are
  /// prepared before the request captures its credential revision, because reading them can
  /// rotate Cookies. `record` sees every attempt: its failure, or nil and the HTTP status once
  /// the answer is confirmed and committed.
  ///
  /// Challenge replay occurs ONLY when `challengePolicy == .recoverAndReplay`.
  func send<Value: Sendable>(
    _ endpoint: PipelineEndpoint, bearer: TimelineBearer, transactionIDs: Bool = false,
    owner: AccountRef, browser: BrowserProfile, scope: RequestScope = .page, bodyFile: URL? = nil,
    uploadProgress: (@Sendable (Int64) -> Void)? = nil,
    readNotBefore: ContinuousClock.Instant? = nil,
    challengePolicy: ChallengePolicy,
    observeHTTP: (@Sendable (NetworkResponse) -> Void)? = nil,
    beforeSend: (@Sendable () async throws -> Void)? = nil,
    wasDispatched: (@Sendable () -> Void)? = nil,
    record: (_ failure: (any Error)?, _ status: Int?) -> Void,
    build: @escaping @Sendable () throws -> URLRequest,
    decode: @escaping @Sendable (DecodedEnvelope) throws -> Value
  ) async throws -> Value {
    switch challengePolicy {
    case .stopWithoutReplay:
      return try await runWithSessionRecovery(
        owner: owner, browser: browser, replayOnRecovery: false
      ) {
        try await sendOnce(
          endpoint, bearer: bearer, transactionIDs: transactionIDs, owner: owner, browser: browser,
          scope: scope, bodyFile: bodyFile, uploadProgress: uploadProgress,
          readNotBefore: readNotBefore, observeHTTP: observeHTTP, beforeSend: beforeSend,
          wasDispatched: wasDispatched,
          record: record, build: build, decode: decode)
      }
    case .recoverAndReplay:
      return try await performWithChallengeRecovery(coordinator: challenges, account: owner) {
        try await runWithSessionRecovery(
          owner: owner, browser: browser, replayOnRecovery: true
        ) {
          try await sendOnce(
            endpoint, bearer: bearer, transactionIDs: transactionIDs, owner: owner,
            browser: browser, scope: scope, bodyFile: bodyFile, uploadProgress: uploadProgress,
            readNotBefore: readNotBefore, observeHTTP: observeHTTP, beforeSend: beforeSend,
            wasDispatched: wasDispatched,
            record: record, build: build, decode: decode)
        }
      }
    }
  }

  /// Sends a reviewed form-encoded settings/filter write once (`.stopWithoutReplay`), checking
  /// the enclosing lease before and after any `beforeSend` claim.
  func sendFormWrite<Value: Sendable>(
    _ identifier: EndpointID, values: [String: JSONValue], owner: AccountRef,
    lease: SessionRequest, timeout: String = "notification-filter-write",
    reportAction: String = "notification-filter-write",
    beforeSend: (@Sendable () async throws -> Void)? = nil,
    dispatched: @escaping @Sendable () -> Void,
    decode: @escaping @Sendable (JSONValue) throws -> Value
  ) async throws -> Value {
    try await sendFormWriteObserved(
      identifier, values: values, owner: owner, lease: lease, timeout: timeout,
      reportAction: reportAction, beforeSend: beforeSend, dispatched: dispatched, decode: decode
    ).value
  }

  /// Sends a reviewed form-encoded write once and returns both the decoded body and its
  /// request-order observation.
  func sendFormWriteObserved<Value: Sendable>(
    _ identifier: EndpointID, values: [String: JSONValue], owner: AccountRef,
    lease: SessionRequest, timeout: String = "notification-filter-write",
    reportAction: String = "notification-filter-write",
    beforeSend: (@Sendable () async throws -> Void)? = nil,
    dispatched: @escaping @Sendable () -> Void,
    decode: @escaping @Sendable (JSONValue) throws -> Value
  ) async throws -> (value: Value, observation: RequestObservation?) {
    guard let browser = await service.browserProfile(for: owner),
      let record = EndpointRegistry.bundled.reviewed(identifier), let url = record.baseURL
    else { throw PostManagementError.unavailable }
    let endpoint = try record.writeEndpoint(
      url: url, browser: browser, graphQL: false,
      maximumBytes: 1024 * 1024, timeout: timeout)
    guard permits(endpoint, bearer: .webClient, transactionIDs: true) else {
      throw PostManagementError.unavailable
    }
    let form = try record.variables(adding: values)
    let body = FormEncoder.encode(
      try form.sorted { $0.key < $1.key }.map {
        guard let value = $0.value.stringValue else { throw PostManagementError.unavailable }
        return FormField($0.key, value)
      })
    return try await send(
      endpoint, bearer: .webClient, transactionIDs: true,
      owner: owner, browser: browser, scope: .background,
      challengePolicy: .stopWithoutReplay,
      beforeSend: {
        try await service.validateRequest(lease)
        try await beforeSend?()
        try await service.validateRequest(lease)
      }, wasDispatched: dispatched,
      record: { failure, status in
        recordSettings(
          contractID: record.contractID, action: reportAction, failure: failure, status: status)
      }, build: { .post(url, body: body, contentType: "application/x-www-form-urlencoded") },
      decode: { envelope in
        guard envelope.error.transportStatus == 200, envelope.error.serviceErrors.isEmpty,
          envelope.error.decodeIssues.isEmpty, let data = envelope.data
        else { throw RequestFailure.envelope(envelope.error) }
        return (try decode(data), envelope.observation)
      })
  }

  private func sendOnce<Value: Sendable>(
    _ endpoint: PipelineEndpoint, bearer: TimelineBearer, transactionIDs: Bool,
    owner: AccountRef, browser: BrowserProfile, scope: RequestScope, bodyFile: URL?,
    uploadProgress: (@Sendable (Int64) -> Void)?,
    readNotBefore: ContinuousClock.Instant?,
    observeHTTP: (@Sendable (NetworkResponse) -> Void)?,
    beforeSend: (@Sendable () async throws -> Void)?,
    wasDispatched: (@Sendable () -> Void)?,
    record: (_ failure: (any Error)?, _ status: Int?) -> Void,
    build: @escaping @Sendable () throws -> URLRequest,
    decode: @escaping @Sendable (DecodedEnvelope) throws -> Value
  ) async throws -> Value {
    let token: String?
    do {
      if let credentialRecovery {
        try await credentialRecovery.ensureCSRF(for: owner, profile: browser)
      }
      switch bearer {
      case .none: token = nil
      case .fixed(let value): token = value
      case .webClient:
        guard let webClient else { throw PublishingError.unavailable }
        token = try await webClient.material(for: owner, profile: browser).bearer
      }
      if transactionIDs, let transactions {
        try await transactions.refresh(owner: owner, profile: browser)
      }
      try Task.checkCancellation()
    } catch {
      record(error, nil)
      throw error
    }
    let stamping =
      transactionIDs
      ? transactions.map { TransactionContext(stamping: $0, method: endpoint.method) } : nil
    let request = try await service.beginRequest(owner: owner, scope: scope)
    // A background request outlives its page, never a session replacement before it is sent.
    guard request.lease.credential.account == owner else {
      await service.finishRequest(request)
      throw OwnershipError.superseded
    }
    let context = await service.pipelineContext(
      for: request, bearer: token, transactions: stamping,
      observeResponse: observeHTTP, observations: observations, readNotBefore: readNotBefore)
    let sender = self
    do {
      // Durable non-idempotent attempts are claimed after preflight material preparation,
      // before transport can send them. A failed claim never reaches the pipeline.
      try await beforeSend?()
      let (value, status) = try await pipeline.execute(
        endpoint: endpoint, context: context, bodyFile: bodyFile, uploadProgress: uploadProgress,
        buildRequest: build,
        decode: { envelope in
          if let data = envelope.data { sender.observeResponse(endpoint.key.contractID, data) }
          return (try decode(envelope), envelope.error.transportStatus)
        },
        commit: { [service] _, lease in
          guard let lease else { throw OwnershipError.superseded }
          try await service.validateRequest(SessionRequest(lease: lease, scope: scope))
        },
        onTransportDispatch: wasDispatched)
      record(nil, status)
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      return value
    } catch {
      record(error, nil)
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      throw error
    }
  }

  /// Sends one timeline page request through the shared pipeline and hands its still-registered
  /// lease to the caller for timeline-store commit. Releases the lease automatically on failure.
  func sendPage<Value: Sendable>(
    _ endpoint: PipelineEndpoint,
    bearer: TimelineBearer,
    transactions: TransactionContext?,
    owner: AccountRef,
    browser: BrowserProfile,
    queryGeneration: UInt64,
    readNotBefore: ContinuousClock.Instant?,
    continuing requestLease: RequestLease? = nil,
    onPreparationFailure: ((any Error) -> Void)? = nil,
    build: @escaping @Sendable () throws -> URLRequest,
    decode: @escaping @Sendable (DecodedEnvelope, String) async throws -> (Value, Int?)
  ) async throws -> (value: Value, lease: RequestLease, status: Int?) {
    try await runWithSessionRecovery(
      owner: owner, browser: browser, replayOnRecovery: requestLease == nil
    ) {
      try await sendPageOnce(
        endpoint, bearer: bearer, transactions: transactions, owner: owner, browser: browser,
        queryGeneration: queryGeneration, readNotBefore: readNotBefore,
        continuing: requestLease, onPreparationFailure: onPreparationFailure, build: build,
        decode: decode)
    }
  }

  private func runWithSessionRecovery<Value: Sendable>(
    owner: AccountRef, browser: BrowserProfile, replayOnRecovery: Bool,
    operation: () async throws -> Value
  ) async throws -> Value {
    guard let credentialRecovery else { return try await operation() }
    let observedRevision = await service.cookieRevision(for: owner)
    do {
      return try await operation()
    } catch {
      guard let reason = SessionAuthClassification.reason(for: error) else { throw error }
      guard reason.isRecoverable else {
        await credentialRecovery.confirmExpired(owner: owner, reason: reason)
        throw error
      }
      guard replayOnRecovery else {
        _ = try? await credentialRecovery.recover(
          owner: owner, profile: browser, reason: reason, observedRevision: observedRevision)
        throw error
      }
      let recovered = try await credentialRecovery.recover(
        owner: owner, profile: browser, reason: reason, observedRevision: observedRevision)
      guard recovered else { throw error }
      do {
        return try await operation()
      } catch let retryError {
        if let retryReason = SessionAuthClassification.reason(for: retryError) {
          await credentialRecovery.confirmExpired(
            owner: owner, reason: retryReason.isRecoverable ? .expiredToken : retryReason)
        }
        throw retryError
      }
    }
  }

  private func sendPageOnce<Value: Sendable>(
    _ endpoint: PipelineEndpoint,
    bearer: TimelineBearer,
    transactions: TransactionContext?,
    owner: AccountRef,
    browser: BrowserProfile,
    queryGeneration: UInt64,
    readNotBefore: ContinuousClock.Instant?,
    continuing requestLease: RequestLease? = nil,
    onPreparationFailure: ((any Error) -> Void)? = nil,
    build: @escaping @Sendable () throws -> URLRequest,
    decode: @escaping @Sendable (DecodedEnvelope, String) async throws -> (Value, Int?)
  ) async throws -> (value: Value, lease: RequestLease, status: Int?) {
    if let credentialRecovery {
      do {
        try await credentialRecovery.ensureCSRF(for: owner, profile: browser)
      } catch {
        onPreparationFailure?(error)
        throw error
      }
    }
    let token: String?
    switch bearer {
    case .none: token = nil
    case .fixed(let value): token = value
    case .webClient:
      guard let webClient else { throw TimelineReadError.unconfigured }
      do {
        token = try await webClient.material(for: owner, profile: browser).bearer
      } catch {
        onPreparationFailure?(error)
        throw error
      }
    }
    if let transactions {
      do {
        _ = try await transactions.stamping.refresh(owner: owner, profile: browser)
      } catch {
        onPreparationFailure?(error)
        throw error
      }
    }
    let request: SessionRequest
    if let requestLease {
      request = SessionRequest(lease: requestLease, scope: .page)
    } else {
      request = try await service.beginRequest(
        owner: owner, scope: .page, queryGeneration: queryGeneration)
    }
    let context = await service.pipelineContext(
      for: request, bearer: token, transactions: transactions,
      observations: observations, readNotBefore: readNotBefore)
    let committed = Mutex<RequestLease?>(nil)
    let revision = request.lease.requestID.uuidString
    do {
      let (value, status) = try await pipeline.execute(
        endpoint: endpoint, context: context,
        buildRequest: build,
        decode: { envelope in
          try await decode(envelope, revision)
        },
        commit: { [service] _, lease in
          guard let lease else { throw OwnershipError.superseded }
          try await service.validateRequest(SessionRequest(lease: lease, scope: .page))
          committed.withLock { $0 = lease }
        })
      guard let lease = committed.withLock({ $0 }) else { throw OwnershipError.superseded }
      return (value, lease, status)
    } catch {
      await service.finishRequest(id: request.lease.requestID, account: request.lease.credential)
      throw error
    }
  }
}

extension ReviewedEndpoint {
  /// A write to the record's own origin, sent once: never redirected or retried and stopped by a
  /// challenge, with the account's browser headers and the record's fixed ones. The observed
  /// `Content-Type` is set on each request instead.
  nonisolated func writeEndpoint(
    url: URL, browser: BrowserProfile, graphQL: Bool, maximumBytes: Int, timeout: String,
    response: ReviewedResponse = .json, tolerated: Set<ToleratedServiceError> = []
  ) throws -> PipelineEndpoint {
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    return try PipelineEndpoint(
      key: key, sourceDigest: digest, baseURL: url, method: method, action: .write,
      idempotent: false, graphQL: graphQL, requiredRoots: Set(requiredRoots),
      maximumBytes: maximumBytes,
      timeout: TimeoutProfile(name: timeout, idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(
        browser, origins: origins, extras: headers.filter { $0.key != "content-type" }),
      redirects: RedirectPolicy(maximumHops: 0, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: 1),
      challenge: .cloudflare, response: response, toleratedErrors: tolerated)
  }

  /// The observed `Content-Type` as a request header, when the record has one.
  nonisolated var contentTypeHeader: [String: String] {
    headers["content-type"].map { ["Content-Type": $0] } ?? [:]
  }

  /// A GraphQL body: the caller's declared values, the record's features and, where X's web
  /// client sends it, `queryId`.
  nonisolated func graphQLPayload(adding values: [String: JSONValue]) throws -> GraphQLPayload {
    try GraphQLPayload(
      variables: variables(adding: values), features: features,
      extraFields: bodyFields.contains("queryId")
        ? operationID.map { ["queryId": .string($0)] } ?? [:] : [:])
  }
}

extension URLRequest {
  /// A GraphQL request for a reviewed payload, with the headers set on the request itself.
  nonisolated static func graphQL(
    _ endpoint: PipelineEndpoint, payload: GraphQLPayload, headers: [String: String]
  ) throws -> URLRequest {
    var request = try GraphQLEncoder.encode(
      url: endpoint.baseURL, payload: payload, encoding: endpoint.key.encoding)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    return request
  }

  /// A POST with a prepared body and its content type.
  nonisolated static func post(_ url: URL, body: Data, contentType: String) -> URLRequest {
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    return request
  }
}

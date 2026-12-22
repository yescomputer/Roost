public import Foundation
import OSLog
public import RoostContracts
import RoostCredentials
import RoostDiagnostics
public import RoostIdentity

/// One `Request` interval per transport attempt, for Instruments: the contract ID and the
/// reviewed profile's channel and version (which request description ran), then
/// `NetworkResponse.timingSummary`. No URL, header or body content.
private let requestSignposter = OSSignposter(
  subsystem: RoostAppIdentity.namespace, category: "network")

public enum RequestFailure: Error, Sendable {
  case unavailable, invalidRequest, cancelled, superseded, responseEffectsUnavailable, missingCSRF
  case commitFailed(FailureCategory)
  case processing(FailureCategory)
  case scheduling(SchedulingError)
  case envelope(ErrorEnvelope)
  case challenged(ChallengeSignal)
}
public enum PipelineCheckpoint: Sendable {
  case beforeEncoding, beforeAuthentication, beforeResponseEffects, beforeDecode, beforeCommit
}
public enum RequestAction: Sendable { case read, write }

public struct RetryPolicy: Sendable {
  public let maximumAttempts: Int
  public let initialDelay: TimeInterval
  public let maximumDelay: TimeInterval
  public init(
    maximumAttempts: Int = 1, initialDelay: TimeInterval = 0.2, maximumDelay: TimeInterval = 5
  ) throws {
    guard (1...5).contains(maximumAttempts), initialDelay.isFinite, maximumDelay.isFinite,
      initialDelay >= 0, maximumDelay >= initialDelay
    else { throw SchedulingError.invalidPolicy }
    self.maximumAttempts = maximumAttempts
    self.initialDelay = initialDelay
    self.maximumDelay = maximumDelay
  }
  func delay(after attempt: Int, random: Double) -> Duration {
    .seconds(
      min(maximumDelay, initialDelay * pow(2, Double(attempt - 1)) * (0.5 + min(1, max(0, random))))
    )
  }
}

public struct PipelineEndpoint: Sendable {
  public let key: EndpointKey
  public let sourceDigest: String
  public let baseURL: URL
  public let method: String
  public let action: RequestAction
  public let idempotent: Bool
  public let graphQL: Bool
  public let requiredRoots: Set<String>
  public let maximumBytes: Int
  public let timeout: TimeoutProfile
  public let headers: HeaderProfile
  public let redirects: RedirectPolicy
  public let retry: RetryPolicy
  public let challenge: ChallengeDetection?
  /// A document or JSON-lines response is handed to the decoder as text; it has no JSON roots
  /// or errors.
  public let response: ReviewedResponse
  /// Partial errors a write may carry and still be decoded; any other error fails a write.
  public let toleratedErrors: Set<ToleratedServiceError>

  public init(
    key: EndpointKey, sourceDigest: String, baseURL: URL, method: String, action: RequestAction,
    idempotent: Bool, graphQL: Bool, requiredRoots: Set<String>, maximumBytes: Int,
    timeout: TimeoutProfile, headers: HeaderProfile, redirects: RedirectPolicy,
    retry: RetryPolicy, challenge: ChallengeDetection? = nil, response: ReviewedResponse = .json,
    toleratedErrors: Set<ToleratedServiceError> = []
  ) throws {
    guard ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"].contains(method), maximumBytes > 0,
      key.profileVersion > 0,
      response == .json
        || (!graphQL && requiredRoots.isEmpty && (action == .read || response == .empty)),
      headers.origins.contains(try NetworkOrigin(baseURL)),
      redirects.allowedOrigins.isSubset(of: headers.origins),
      baseURL.scheme?.lowercased() == "https",
      !sourceDigest.isEmpty
    else { throw RequestFailure.invalidRequest }
    self.key = key
    self.sourceDigest = sourceDigest
    self.baseURL = baseURL
    self.method = method
    self.action = action
    self.idempotent = idempotent
    self.graphQL = graphQL
    self.requiredRoots = requiredRoots
    self.maximumBytes = maximumBytes
    self.timeout = timeout
    self.headers = headers
    self.redirects = redirects
    self.retry = retry
    self.challenge = challenge
    self.response = response
    self.toleratedErrors = toleratedErrors
  }
}

protocol EndpointExecutionGate: Sendable { func validate(_ endpoint: PipelineEndpoint) throws }
private struct BundledExecutionGate: EndpointExecutionGate {
  /// The endpoint must be either the exact reviewed record its key names or a read-only web
  /// GraphQL custom timeline admitted by `CustomTimelineOperationPolicy`.
  func validate(_ endpoint: PipelineEndpoint) throws {
    if endpoint.key.contractID == CustomTimelineOperationPolicy.contractID {
      guard endpoint.key.channel == .web,
        endpoint.key.encoding == .getJSON,
        endpoint.key.profileVersion == 1,
        endpoint.method == "GET",
        endpoint.action == .read,
        endpoint.idempotent,
        endpoint.graphQL,
        endpoint.response == .json,
        endpoint.redirects.maximumHops == 0,
        endpoint.toleratedErrors.isEmpty,
        endpoint.baseURL.query == nil,
        let parsed = CustomTimelineOperationPolicy.parseGraphQLReadURL(endpoint.baseURL),
        endpoint.key.operationID == parsed.operationID,
        endpoint.key.path == "/i/api/graphql/\(parsed.operationID)/\(parsed.operationName)"
      else {
        throw RequestFailure.unavailable
      }
      return
    }
    let record = try EndpointRegistry.bundled.require(endpoint.key)
    guard record.digest == endpoint.sourceDigest, record.method == endpoint.method,
      record.matchesRuntimeURL(endpoint.baseURL), record.response == endpoint.response,
      endpoint.graphQL == (record.response == .json && record.operationID != nil)
    else {
      throw RequestFailure.unavailable
    }
  }
}

public struct PipelineContext: Sendable {
  /// Called once at transport dispatch, never once per coalesced consumer.
  public let beginObservation: (@Sendable () throws -> RequestObservation)?
  public let readNotBefore: ContinuousClock.Instant?
  public let lease: RequestLease?
  public let validate: @Sendable (PipelineCheckpoint, RequestLease?) async throws -> Void
  public let authentication: @Sendable (URL, CredentialRef?) async throws -> AuthenticationMaterial
  /// A Cookie rotation must be persisted before this returns the request's credential.
  public let responseEffects:
    (@Sendable (NetworkResponse, CredentialRef?) async throws -> CredentialRef?)?
  /// Observes a response after ownership validation, including redirects and responses without
  /// Cookie rotations. Debug callers must reduce it to value-free metadata before recording it.
  public let observeResponse: (@Sendable (NetworkResponse) -> Void)?

  public init(
    lease: RequestLease?,
    validate: @escaping @Sendable (PipelineCheckpoint, RequestLease?) async throws -> Void,
    authentication:
      @escaping @Sendable (URL, CredentialRef?) async throws -> AuthenticationMaterial,
    responseEffects: (@Sendable (NetworkResponse, CredentialRef?) async throws -> CredentialRef?)? =
      nil,
    observeResponse: (@Sendable (NetworkResponse) -> Void)? = nil,
    beginObservation: (@Sendable () throws -> RequestObservation)? = nil,
    readNotBefore: ContinuousClock.Instant? = nil
  ) {
    self.lease = lease
    self.validate = validate
    self.authentication = authentication
    self.responseEffects = responseEffects
    self.observeResponse = observeResponse
    self.beginObservation = beginObservation
    self.readNotBefore = readNotBefore
  }
}

/// Executes reviewed requests through a fixed ownership-checked pipeline:
/// validate lease -> execution gate -> encode -> authenticate -> schedule & transport ->
/// apply response effects (e.g. Cookie rotation) -> detect challenges & redirects ->
/// classify & decode -> revalidate ownership -> commit.
///
/// Ownership is checked at every suspension boundary so late responses from an older account,
/// session generation, query generation or credential revision cannot commit. Only independent
/// idempotent reads may recover once after a credential-only rotation within the original overall
/// deadline; writes and file uploads are never replayed automatically.
public struct RequestPipeline: Sendable {
  private let transport: any HTTPTransport
  private let scheduler: RequestScheduler
  private let clock: any RequestClock
  private let gate: any EndpointExecutionGate
  private let coalescer = ReadCoalescer<ReadFlightKey>()
  private let random: @Sendable () -> Double
  private let diagnostics: Diagnostics
  #if DEBUG
    private struct PipelineDebugHooks: Sendable {
      var coalescesReads = true
      var admission: (any DebugRequestAdmission)?
      var responseValidation: (@Sendable (DebugResponseDecision) -> Void)?
      var responseCompletion: (@Sendable (UUID, Bool) -> Void)?
    }
    private var debugHooks = PipelineDebugHooks()
    public func withDebugResponseValidation(
      _ validation: @escaping @Sendable (DebugResponseDecision) -> Void
    ) -> Self {
      var copy = self
      copy.debugHooks.responseValidation = validation
      return copy
    }
    public func withDebugResponseCompletion(
      _ completion: @escaping @Sendable (UUID, Bool) -> Void
    ) -> Self {
      var copy = self
      copy.debugHooks.responseCompletion = completion
      return copy
    }
    public func debugReadFlights() async -> AsyncStream<CoalescerStatistics> {
      await coalescer.observations()
    }
    /// A controlled live run gives each consumer its own transport, decoder and commit permit.
    /// Ordinary Debug and production requests retain their normal read coalescing.
    public func withDebugReadCoalescing(_ enabled: Bool) -> Self {
      var copy = self
      copy.debugHooks.coalescesReads = enabled
      return copy
    }
    public func withDebugAdmission(_ admission: any DebugRequestAdmission) -> Self {
      var copy = self
      copy.debugHooks.admission = admission
      return copy
    }

    private var allowsReadCoalescing: Bool { debugHooks.coalescesReads }

    private func executeAttempt(
      lease: RequestLease?, work: @Sendable () async throws -> NetworkResponse
    ) async throws -> NetworkResponse {
      try await debugHooks.admission?.acquire()
      do {
        let result = try await DebugTransportDispatch.$leaseGeneration.withValue(
          lease.map(DebugLeaseGeneration.init)
        ) {
          try await DebugTransportDispatch.$validatesResponse.withValue(
            debugHooks.responseValidation != nil
          ) { try await work() }
        }
        await debugHooks.admission?.release()
        return result
      } catch {
        await debugHooks.admission?.release()
        throw error
      }
    }

    private func completeResponseObservation(_ response: NetworkResponse, committed: Bool) {
      if let permit = response.debugLiveRunPermit {
        debugHooks.responseCompletion?(permit, committed)
      }
    }

    private func validateDecodedResponse(
      _ response: NetworkResponse, endpoint: PipelineEndpoint, error: ErrorEnvelope,
      accepted: Bool, lease: RequestLease?
    ) -> Bool {
      guard let validation = debugHooks.responseValidation else { return accepted }
      let decision = DebugResponseDecision(
        endpoint: endpoint, response: response, error: error, decoderAccepted: accepted,
        lease: lease)
      validation(decision)
      return decision.allowsContinuation
    }
  #else
    private var allowsReadCoalescing: Bool { true }

    private func executeAttempt(
      lease: RequestLease?, work: @Sendable () async throws -> NetworkResponse
    ) async throws -> NetworkResponse {
      try await work()
    }

    private func completeResponseObservation(_ response: NetworkResponse, committed: Bool) {}

    private func validateDecodedResponse(
      _ response: NetworkResponse, endpoint: PipelineEndpoint, error: ErrorEnvelope,
      accepted: Bool, lease: RequestLease?
    ) -> Bool { accepted }
  #endif

  public init(
    transport: any HTTPTransport, scheduler: RequestScheduler,
    clock: any RequestClock = MonotonicRequestClock()
  ) {
    self.init(
      transport: transport, scheduler: scheduler, clock: clock,
      gate: BundledExecutionGate(), random: { Double.random(in: 0...1) })
  }

  // Injection is internal: fixtures cannot turn on unvalidated production endpoints.
  init(
    transport: any HTTPTransport, scheduler: RequestScheduler,
    clock: any RequestClock, gate: any EndpointExecutionGate,
    random: @escaping @Sendable () -> Double,
    diagnostics: Diagnostics = Diagnostics(category: .networking)
  ) {
    self.transport = transport
    self.scheduler = scheduler
    self.clock = clock
    self.gate = gate
    self.random = random
    self.diagnostics = diagnostics
  }

  /// Whether the gate would let this endpoint run, without sending anything. Callers use it to
  /// skip preparation (such as reading web client material) for requests that cannot be sent.
  public func permits(_ endpoint: PipelineEndpoint) -> Bool {
    (try? gate.validate(endpoint)) != nil
  }

  @concurrent
  public func execute<Value: Sendable>(
    endpoint: PipelineEndpoint, context: PipelineContext, bodyFile: URL? = nil,
    uploadProgress: (@Sendable (Int64) -> Void)? = nil,
    buildRequest: @escaping @Sendable () throws -> URLRequest,
    decode: @escaping @Sendable (DecodedEnvelope) async throws -> Value,
    commit: @escaping @Sendable (Value, RequestLease?) async throws -> Void,
    onTransportDispatch: (@Sendable () -> Void)? = nil
  ) async throws(RequestFailure) -> Value {
    do {
      let started = await clock.now()
      let deadline = endpoint.timeout.overall.map { started + $0 }
      return try await Deadline.run(budget: endpoint.timeout.overall, clock: clock) {
        try await run(
          endpoint: endpoint, context: context, bodyFile: bodyFile, buildRequest: buildRequest,
          decode: decode, commit: commit, onTransportDispatch: onTransportDispatch,
          deadline: deadline, uploadProgress: uploadProgress)
      }
    } catch let failure as RequestFailure { throw recorded(failure) } catch is CancellationError {
      throw recorded(.cancelled)
    } catch CookieError.missingCSRF { throw recorded(.missingCSRF) } catch is OwnershipError {
      throw recorded(.superseded)
    } catch is ContractError {
      throw recorded(.unavailable)
    } catch let error as SchedulingError {
      throw recorded(.scheduling(error))
    } catch is DeadlineError {
      throw recorded(
        .envelope(
          envelope(status: nil, failure: .timeout, reference: context.lease?.credential)))
    } catch { throw recorded(.processing(RequestFailure.category(for: error))) }
  }

  /// Log only the final outcome, so internal retries do not manufacture terminal failures.
  /// Ambiguous cancellation/ownership failures have no inferred stage.
  /// A read the app itself stopped (a page left, a newer read) is not a failure to report.
  private func recorded(_ failure: RequestFailure) -> RequestFailure {
    guard ![.cancelled, .superseded].contains(failure.category) else { return failure }
    let stage: DiagnosticStage?
    var status: DiagnosticHTTPStatus?
    switch failure {
    case .unavailable, .invalidRequest, .missingCSRF: stage = .preflight
    case .processing: stage = nil
    case .scheduling: stage = .transport
    case .responseEffectsUnavailable: stage = .responseEffects
    case .commitFailed: stage = .committing
    case .challenged(let challenge):
      stage = .responseEffects
      status = DiagnosticHTTPStatus(challenge.status)
    case .envelope(let envelope):
      if envelope.transportStatus != nil {
        stage = .decoding
      } else {
        switch envelope.transportFailure {
        case .connection, .offline, .nameResolution, .tls, .tlsClosed: stage = .transport
        default: stage = nil
        }
      }
      status = envelope.transportStatus.map(DiagnosticHTTPStatus.init)
    case .cancelled, .superseded: stage = nil
    }
    diagnostics.record(
      failure.category == .challenged ? .requestChallenged : .requestFailed,
      cause: failure.category, stage: stage, status: status)
    return failure
  }

  private func check(_ point: PipelineCheckpoint, context: PipelineContext, lease: RequestLease?)
    async throws
  {
    try Task.checkCancellation()
    do { try await context.validate(point, lease) } catch is CancellationError {
      throw CancellationError()
    } catch { throw RequestFailure.superseded }
    try Task.checkCancellation()
  }

  private func run<Value: Sendable>(
    endpoint: PipelineEndpoint, context: PipelineContext, bodyFile: URL?,
    buildRequest: @Sendable () throws -> URLRequest,
    decode: @Sendable (DecodedEnvelope) async throws -> Value,
    commit: @Sendable (Value, RequestLease?) async throws -> Void,
    onTransportDispatch: (@Sendable () -> Void)?, deadline: Duration?,
    uploadProgress: (@Sendable (Int64) -> Void)?
  ) async throws -> Value {
    var lease = context.lease
    try await check(.beforeEncoding, context: context, lease: lease)
    try gate.validate(endpoint)
    var unsigned = try prepareRequest(
      endpoint: endpoint, context: context, bodyFile: bodyFile, buildRequest: buildRequest)
    var attempts = 0
    var hops = 0
    var crossOrigin = false
    while true {
      try await check(.beforeAuthentication, context: context, lease: lease)
      guard let url = unsigned.url else { throw RequestFailure.invalidRequest }
      let (signed, reference) = try await authenticate(
        unsigned, url: url, endpoint: endpoint, context: context, lease: lease,
        crossOrigin: crossOrigin)
      attempts += 1
      let response: NetworkResponse
      do {
        response = try await send(
          signed, unsigned: unsigned, url: url, endpoint: endpoint, context: context, lease: lease,
          bodyFile: bodyFile, crossOrigin: crossOrigin,
          onTransportDispatch: onTransportDispatch, deadline: deadline,
          uploadProgress: uploadProgress)
      } catch let error as SchedulingError { throw error } catch let failure as RequestFailure {
        throw failure
      } catch {
        let failure = ResponseDecoder.transportFailure(error)
        if failure == .cancelled { throw CancellationError() }
        let maximumAttempts =
          failure == .tlsClosed
          ? min(endpoint.retry.maximumAttempts, 2) : endpoint.retry.maximumAttempts
        if endpoint.action == .read && endpoint.idempotent
          && attempts < maximumAttempts,
          [.connection, .offline, .nameResolution, .timeout, .tlsClosed].contains(failure)
        {
          try await check(.beforeAuthentication, context: context, lease: lease)
          try await clock.sleep(for: endpoint.retry.delay(after: attempts, random: random()))
          continue
        }
        throw RequestFailure.envelope(envelope(status: nil, failure: failure, reference: reference))
      }
      lease = try await applyResponseEffects(
        response, reference: reference, context: context, lease: lease)
      if let challenge = endpoint.challenge, challenge.matches(response) {
        // Waiting for a person is not a retry, a credential failure or a decoding error.
        throw RequestFailure.challenged(
          ChallengeSignal(
            url: response.url, status: response.status, authMode: reference?.mode ?? .anonymous,
            credentialRevision: reference?.revision))
      }
      switch try endpoint.redirects.evaluate(request: signed, response: response, hops: hops) {
      case .follow(let target, let crossing):
        unsigned = RedirectPolicy.stripCredentials(signed, target: target)
        hops += 1
        crossOrigin = crossOrigin || crossing
        continue
      case .returnResponse: break
      }
      if response.status == 503, endpoint.action == .read, endpoint.idempotent {
        let delay =
          ServerBackoff.delay(
            response.headers["retry-after"], receivedAt: response.responseReceivedAt ?? Date())
          ?? endpoint.retry.delay(after: attempts, random: random())
        await scheduler.deferReads(origin: try NetworkOrigin(url), for: delay)
      }
      if (500...599).contains(response.status), endpoint.action == .read, endpoint.idempotent,
        attempts < endpoint.retry.maximumAttempts
      {
        try await check(.beforeAuthentication, context: context, lease: lease)
        if response.status != 503 {
          try await clock.sleep(for: endpoint.retry.delay(after: attempts, random: random()))
        }
        continue
      }
      return try await decodeAndCommit(
        response, endpoint: endpoint, context: context, lease: lease, reference: reference,
        decode: decode, commit: commit)
    }
  }

  /// Encoding and file-upload admission precede authentication or any transport side effect.
  private func prepareRequest(
    endpoint: PipelineEndpoint, context: PipelineContext, bodyFile: URL?,
    buildRequest: @Sendable () throws -> URLRequest
  ) throws -> URLRequest {
    var unsigned = try buildRequest()
    guard let initialURL = unsigned.url,
      try NetworkOrigin(initialURL) == NetworkOrigin(endpoint.baseURL),
      URLComponents(url: initialURL, resolvingAgainstBaseURL: false)?.percentEncodedPath
        == URLComponents(url: endpoint.baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      unsigned.httpMethod == endpoint.method
    else { throw RequestFailure.invalidRequest }
    if let bodyFile {
      guard bodyFile.isFileURL, endpoint.action == .write, !endpoint.idempotent,
        endpoint.retry.maximumAttempts == 1, endpoint.redirects.maximumHops == 0,
        ["POST", "PUT"].contains(endpoint.method), unsigned.httpBody == nil,
        unsigned.httpBodyStream == nil,
        unsigned.value(forHTTPHeaderField: "Content-Type")?.lowercased()
          .hasPrefix("multipart/form-data;") == true,
        context.lease?.credential.mode == .cookie, context.lease?.credential.audience == .xWeb
      else { throw RequestFailure.invalidRequest }
    }
    unsigned.timeoutInterval = endpoint.timeout.idleSeconds
    return unsigned
  }

  private func authenticate(
    _ unsigned: URLRequest, url: URL, endpoint: PipelineEndpoint, context: PipelineContext,
    lease: RequestLease?, crossOrigin: Bool
  ) async throws -> (URLRequest, CredentialRef?) {
    var reference = lease?.credential
    var signed: URLRequest
    if crossOrigin && reference?.mode != .cookie {
      signed = RedirectPolicy.stripCredentials(unsigned, target: url)
      reference = nil
    } else {
      let material = try await context.authentication(url, reference)
      try await check(.beforeAuthentication, context: context, lease: lease)
      signed = try RequestAuthenticator.apply(
        to: unsigned, profile: endpoint.headers, expected: reference, material: material)
      if crossOrigin {
        signed.setValue(nil, forHTTPHeaderField: "Authorization")
        signed.setValue(nil, forHTTPHeaderField: "x-client-transaction-id")
      }
    }
    return (signed, reference)
  }

  /// Local capacity can suspend; ownership is checked again after admission.
  private func send(
    _ signed: URLRequest, unsigned: URLRequest, url: URL, endpoint: PipelineEndpoint,
    context: PipelineContext, lease: RequestLease?, bodyFile: URL?, crossOrigin: Bool,
    onTransportDispatch: (@Sendable () -> Void)? = nil, deadline: Duration?,
    uploadProgress: (@Sendable (Int64) -> Void)?
  ) async throws -> NetworkResponse {
    let finalRequest = signed
    let finalLease = lease
    let serverWaitBudget: (@Sendable () async throws -> Duration?)? =
      endpoint.action == .read && endpoint.idempotent
      ? { @Sendable in
        try await check(.beforeAuthentication, context: context, lease: finalLease)
        guard let deadline else { return nil }
        let remaining = deadline - (await clock.now())
        guard remaining > .zero else { throw DeadlineError.exceeded }
        return remaining
      } : nil
    let sendAttempt: @Sendable () async throws -> NetworkResponse = {
      let permit = try await scheduler.acquire(
        origin: NetworkOrigin(url), serverWaitBudget: serverWaitBudget)
      let signpost = requestSignposter.beginInterval(
        "Request", id: requestSignposter.makeSignpostID(),
        "\(endpoint.key.contractID, privacy: .public) \(endpoint.key.channel.rawValue, privacy: .public).\(endpoint.key.profileVersion, privacy: .public)"
      )
      do {
        // Acquisition suspends; a once-valid signed request may now belong to an old
        // session or credential revision. Refuse it before any transport side effect.
        try await check(.beforeAuthentication, context: context, lease: finalLease)
        // The caller can now know the request may have reached the transport. Anything that
        // fails after this point is not proof that nothing was sent.
        let observation = try context.beginObservation?()
        onTransportDispatch?()
        let result: NetworkResponse
        if let bodyFile {
          result = try await transport.upload(
            finalRequest, fromFile: bodyFile, maximumBytes: endpoint.maximumBytes,
            progress: uploadProgress)
        } else {
          result = try await transport.send(finalRequest, maximumBytes: endpoint.maximumBytes)
        }
        requestSignposter.endInterval(
          "Request", signpost, "\(result.timingSummary, privacy: .public)")
        await scheduler.release(permit)
        return result.observed(observation)
      } catch {
        requestSignposter.endInterval(
          "Request", signpost, "\(Task.isCancelled ? "cancelled" : "failed", privacy: .public)")
        await scheduler.release(permit)
        throw error
      }
    }
    let operation: @Sendable () async throws -> NetworkResponse = {
      try await executeAttempt(lease: finalLease, work: sendAttempt)
    }
    // Explicit fresh consumers own their HTTP attempt and cancellation. They cannot join
    // either an old ordinary flight or another fresh caller still preparing its request.
    if !allowsReadCoalescing { return try await operation() }
    // A freshness boundary only joins a flight that started after it (see ReadCoalescer).
    if endpoint.action == .read && endpoint.idempotent {
      return try await coalescer.perform(
        key: ReadFlightKey(unsigned, endpoint: endpoint, lease: lease, crossOrigin: crossOrigin),
        notBefore: context.readNotBefore, operation: operation)
    } else {
      return try await operation()
    }
  }

  private func applyResponseEffects(
    _ response: NetworkResponse, reference: CredentialRef?, context: PipelineContext,
    lease: RequestLease?
  ) async throws -> RequestLease? {
    var lease = lease
    try await check(.beforeResponseEffects, context: context, lease: lease)
    context.observeResponse?(response)
    if response.headers["set-cookie"] != nil && reference?.mode == .cookie {
      guard let effects = context.responseEffects else {
        throw RequestFailure.responseEffectsUnavailable
      }
      let updated = try await effects(response, reference)
      if let updated, let previous = reference, let oldLease = lease {
        guard updated.account == previous.account, updated.audience == previous.audience,
          updated.mode == previous.mode, updated.revision >= previous.revision
        else { throw RequestFailure.superseded }
        lease = RequestLease(
          credential: updated, queryGeneration: oldLease.queryGeneration,
          requestID: oldLease.requestID)
      }
    }
    return lease
  }

  private func decodeAndCommit<Value: Sendable>(
    _ response: NetworkResponse, endpoint: PipelineEndpoint, context: PipelineContext,
    lease: RequestLease?, reference: CredentialRef?,
    decode: @Sendable (DecodedEnvelope) async throws -> Value,
    commit: @Sendable (Value, RequestLease?) async throws -> Void
  ) async throws -> Value {
    var didCommit = false
    defer { completeResponseObservation(response, committed: didCommit) }
    try await check(.beforeDecode, context: context, lease: lease)
    let decoded: DecodedEnvelope
    do {
      decoded =
        (endpoint.response == .document || endpoint.response == .jsonLines
          || (endpoint.response == .empty && response.body.isEmpty))
        ? ResponseDecoder.document(
          response, mode: reference?.mode ?? .anonymous, revision: reference?.revision)
        : try await ResponseDecoder.decode(
          response, mode: reference?.mode ?? .anonymous, revision: reference?.revision,
          graphQL: endpoint.graphQL)
    } catch is CancellationError { throw CancellationError() } catch {
      _ = validateDecodedResponse(
        response, endpoint: endpoint,
        error: envelope(status: response.status, failure: .invalidResponse, reference: reference),
        accepted: false, lease: lease)
      throw RequestFailure.envelope(
        envelope(status: response.status, failure: .invalidResponse, reference: reference))
    }
    let tolerated = decoded.error.serviceErrors.allSatisfy { error in
      endpoint.toleratedErrors.contains { $0.matches(error) }
        || Self.isPeripheral(error, in: decoded.data)
    }
    guard (200...299).contains(response.status),
      endpoint.response != .json
        || hasRoots(decoded.data, roots: endpoint.requiredRoots, graphQL: endpoint.graphQL)
        || (response.status == 204 && decoded.data == nil && endpoint.requiredRoots.isEmpty
          && !endpoint.graphQL),
      endpoint.action == .read || tolerated
    else {
      _ = validateDecodedResponse(
        response, endpoint: endpoint, error: decoded.error, accepted: false, lease: lease)
      throw RequestFailure.envelope(decoded.error)
    }
    let value: Value
    do { value = try await decode(decoded) } catch {
      _ = validateDecodedResponse(
        response, endpoint: endpoint, error: decoded.error, accepted: false, lease: lease)
      if error is CancellationError { throw CancellationError() }
      if error is OwnershipError { throw RequestFailure.superseded }
      if let failure = error as? RequestFailure { throw failure }
      throw RequestFailure.envelope(
        envelope(status: response.status, failure: .invalidResponse, reference: reference))
    }
    guard
      validateDecodedResponse(
        response, endpoint: endpoint, error: decoded.error, accepted: true, lease: lease)
    else { throw RequestFailure.envelope(decoded.error) }
    try await check(.beforeCommit, context: context, lease: lease)
    do { try await commit(value, lease) } catch is CancellationError {
      throw CancellationError()
    } catch is OwnershipError { throw RequestFailure.superseded } catch {
      throw RequestFailure.commitFailed(RequestFailure.category(for: error))
    }
    try Task.checkCancellation()
    didCommit = true
    return value
  }

  /// An error on a field nested inside a root that resolved names an omitted detail of the
  /// answer, not a refused request; the decoder confirms what it needs from the data present.
  public static func isPeripheral(_ error: ServiceError, in data: JSONValue?) -> Bool {
    guard error.pathIsValid, error.path.count > 1, case .field(let root)? = error.path.first,
      case .object(let fields)? = data, let value = fields[root], value != .null
    else { return false }
    return true
  }

  private func hasRoots(_ data: JSONValue?, roots: Set<String>, graphQL: Bool) -> Bool {
    guard let data, data != .null else { return false }
    if graphQL { guard case .object = data else { return false } }
    if roots.isEmpty { return true }
    guard case .object(let fields) = data else { return false }
    return roots.allSatisfy { fields[$0] != nil && fields[$0] != .null }
  }

  private func envelope(status: Int?, failure: TransportFailure?, reference: CredentialRef?)
    -> ErrorEnvelope
  {
    ErrorEnvelope(
      transportStatus: status, transportFailure: failure, serviceErrors: [], decodeIssues: [],
      authMode: reference?.mode ?? .anonymous, credentialRevision: reference?.revision,
      partialData: false)
  }
}

/// Identifies one shared read flight: everything that shapes the HTTP request, its handling and
/// its owner. The per-consumer request ID is left out; account, session, credential revision
/// and query generation stay in through the credential and query generation.
struct ReadFlightKey: Hashable, Sendable {
  let url: String
  let method: String
  let body: Data?
  let contract: String
  let digest: String
  let channel: String
  let encoding: String
  let profile: String
  let profileVersion: Int
  let features: Int
  let idleSeconds: Double
  let crossOrigin: Bool
  let maximumBytes: Int
  let response: String
  let headers: [String: String]
  let profileHeaders: [String: String]
  let credential: CredentialRef?
  let queryGeneration: UInt64?

  init(
    _ request: URLRequest, endpoint: PipelineEndpoint, lease: RequestLease?, crossOrigin: Bool
  ) {
    url = request.url?.absoluteString ?? ""
    method = request.httpMethod ?? ""
    body = request.httpBody
    contract = endpoint.key.contractID
    digest = endpoint.sourceDigest
    channel = endpoint.key.channel.rawValue
    encoding = endpoint.key.encoding.rawValue
    profile = endpoint.headers.name
    profileVersion = Int(endpoint.headers.version)
    features = Int(endpoint.key.profileVersion)
    idleSeconds = endpoint.timeout.idleSeconds
    self.crossOrigin = crossOrigin
    maximumBytes = Int(endpoint.maximumBytes)
    response = endpoint.response.rawValue
    headers = request.allHTTPHeaderFields ?? [:]
    profileHeaders = endpoint.headers.headers
    credential = lease?.credential
    queryGeneration = lease?.queryGeneration
  }
}

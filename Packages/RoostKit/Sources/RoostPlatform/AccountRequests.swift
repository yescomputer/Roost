public import Foundation
public import RoostCredentials
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
public import RoostNetworking
import RoostPersistence

/// Transaction headers for one request: the shared material domain and the final HTTP method.
public nonisolated struct TransactionContext: Sendable {
  public let stamping: any TransactionStamping
  public let method: String
  public init(stamping: any TransactionStamping, method: String) {
    self.stamping = stamping
    self.method = method
  }
}

/// The saved web login slot of a restored or newly committed account.
struct WebSessionSlot {
  let contextID: UUID
  var vaultVersion: CredentialVersion
  let profile: BrowserProfile
}

/// Every waiter has its own cancellation-aware stream. Cancelling one waiting request cannot
/// release another request's commit or terminate the other waiters' streams.
@MainActor final class CookieCommitGate {
  private var finished = false
  private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
  func wait() async throws {
    try Task.checkCancellation()
    guard !finished else { return }
    let id = UUID()
    let pair = AsyncStream<Void>.makeStream()
    waiters[id] = pair.continuation
    defer { waiters.removeValue(forKey: id) }
    for await _ in pair.stream {}
    try Task.checkCancellation()
  }
  func finish() {
    finished = true
    let pending = waiters.values
    waiters.removeAll()
    for waiter in pending { waiter.finish() }
  }
}

extension AccountService {
  /// Captures a request owner and aligns its Cookie jar with the registry before any request is
  /// built. Page requests must still belong to the exact session generation the caller observed.
  public func beginRequest(
    owner: AccountRef, scope: RequestScope = .page, queryGeneration: UInt64 = 0
  ) async throws -> SessionRequest {
    guard started, let jar = jars[owner.id] else { throw AccountServiceError.notReady }
    let request = try await registry.beginRequest(
      account: owner.id, scope: scope, queryGeneration: queryGeneration)
    do {
      guard scope == .background || request.lease.credential.account == owner else {
        throw OwnershipError.superseded
      }
      let captured = request.lease.credential
      if await jar.currentReference().account.sessionGeneration
        < captured.account.sessionGeneration
      {
        try await jar.advanceSession(to: captured.account.sessionGeneration)
      }
      guard await jar.currentReference() == request.lease.credential else {
        throw OwnershipError.superseded
      }
      return request
    } catch {
      await registry.finishRequest(request)
      throw error
    }
  }

  public func finishRequest(_ request: SessionRequest) async {
    await registry.finishRequest(request)
  }

  /// Ends a request by identity, for a caller that kept only its lease.
  public func finishRequest(id: UUID, account credential: CredentialRef) async {
    await registry.finishRequest(id: id, account: credential.account.id)
  }

  public func validateRequest(_ request: SessionRequest) async throws {
    do { try await registry.validate(request) } catch SessionError.superseded {
      throw OwnershipError.superseded
    }
  }

  /// The profile captured by the account's own login WebView; requests and challenge pages reuse
  /// it so the server sees one consistent browser.
  public func browserProfile(for owner: AccountRef) -> BrowserProfile? {
    guard current?.accounts.contains(where: { $0.reference == owner }) == true else { return nil }
    return sessions[owner.id]?.profile
  }

  /// Hooks that bind every pipeline stage to the request's own account session. Cookie rotation
  /// keeps the session's credential, so concurrent requests stay valid across it.
  public func pipelineContext(
    for request: SessionRequest, bearer: String?, transactions: TransactionContext? = nil,
    requireCSRF: Bool = true,
    observeResponse: (@Sendable (NetworkResponse) -> Void)? = nil,
    observations: RequestObservationClock? = nil,
    readNotBefore: ContinuousClock.Instant? = nil
  ) -> PipelineContext {
    let observations = observations ?? self.observations
    return PipelineContext(
      lease: request.lease,
      validate: { [self] _, lease in
        guard lease == request.lease else { throw OwnershipError.superseded }
        try await validateRequest(request)
      },
      authentication: { [self] url, reference in
        try await authentication(
          for: url, reference: reference, bearer: bearer, transactions: transactions,
          requireCSRF: requireCSRF)
      },
      responseEffects: { [self] response, reference in
        guard let reference, let header = response.headers["set-cookie"] else { return reference }
        let cookies = CookieRecord.responseCookies(header, for: response.url)
        try await commitCookies(cookies, from: response.url, request: request)
        return reference
      }, observeResponse: observeResponse,
      beginObservation: { try observations.begin(request.lease.credential.account) },
      readNotBefore: readNotBefore)
  }

  private func authentication(
    for url: URL, reference: CredentialRef?, bearer: String?, transactions: TransactionContext?,
    requireCSRF: Bool
  ) async throws -> AuthenticationMaterial {
    guard let reference, let jar = jars[reference.account.id] else {
      throw OwnershipError.superseded
    }
    var transactionID: String?
    if let transactions {
      guard let profile = sessions[reference.account.id]?.profile else {
        throw OwnershipError.superseded
      }
      transactionID = try await transactions.stamping.header(
        method: transactions.method, url: url, owner: reference.account, profile: profile)
    }
    let snapshot = try await jar.authentication(for: url, requireCSRF: requireCSRF)
    guard snapshot.credential == reference else { throw OwnershipError.superseded }
    return AuthenticationMaterial(
      reference: reference, target: url,
      payload: .cookie(snapshot, bearer: bearer, transactionID: transactionID))
  }

  /// Applies a response's Cookies. Routine cookies are absorbed in memory; a changed
  /// authentication or clearance cookie is persisted before any request can observe it. The vault write is the
  /// commit point; metadata that lags behind it is rolled forward on the next launch. Neither
  /// changes the session's credential, so other requests of the session keep their ownership.
  public func commitCookies(
    _ cookies: [CookieRecord], from source: URL, request: SessionRequest
  ) async throws {
    let account = request.lease.credential.account.id
    try await waitForCookieCommit(account)
    let gate = CookieCommitGate()
    cookieCommits[account] = gate
    defer {
      if cookieCommits[account] === gate { cookieCommits.removeValue(forKey: account) }
      gate.finish()
    }
    do { try await persistCookies(cookies, from: source, request: request) } catch {
      Diagnostics(category: .networking).record(
        .cookieCommitFailed, cause: RequestFailure.category(for: error), stage: .responseEffects)
      throw error
    }
  }

  private func waitForCookieCommit(_ account: AccountID) async throws {
    while let pending = cookieCommits[account] { try await pending.wait() }
    try Task.checkCancellation()
  }

  private func persistCookies(
    _ cookies: [CookieRecord], from source: URL, request: SessionRequest
  ) async throws {
    let captured = request.lease.credential
    let account = captured.account.id
    guard let jar = jars[account], let slot = sessions[account] else {
      throw OwnershipError.superseded
    }
    try await validateRequest(request)
    let proposal: CookieJarSnapshot?
    do {
      proposal = try await jar.proposeMerge(cookies, from: source, expected: captured)
    } catch CookieError.superseded { throw OwnershipError.superseded }
    guard let proposal else { return }
    let key = SecretKey(account: account, audience: .xWeb, mode: .cookie, contextID: slot.contextID)
    let stored: StoredCredential
    do {
      stored = try await vault.save(
        JSONEncoder().encode(WebSessionPayload(cookieJar: proposal, profile: slot.profile)),
        for: key, expectedVersion: slot.vaultVersion)
    } catch SecretStoreError.changed {
      Diagnostics(category: .networking).record(
        .cookieRotationConflict, cause: .superseded, stage: .responseEffects)
      throw OwnershipError.superseded
    }
    if sessions[account]?.contextID == slot.contextID {
      sessions[account]?.vaultVersion = stored.version
    }
    guard jars[account] === jar else { throw OwnershipError.superseded }
    do { _ = try await jar.install(proposal) } catch CookieError.superseded {
      throw OwnershipError.superseded
    }
    // Metadata must describe the persisted payload exactly, including its session generation.
    _ = try? await persistence.advanceCredential(
      account: account, contextID: slot.contextID,
      credential: CredentialRef(
        account: proposal.account, audience: .xWeb, mode: .cookie, revision: proposal.revision),
      vaultVersion: stored.version)
  }
}

public import Foundation
public import RoostIdentity

/// One actor owns lifecycle changes across accounts. Network and storage I/O live outside it.
/// AccountRuntime is an actor-owned value to make selection + lease invalidation indivisible.
public actor SessionRegistry {
  private struct AccountRuntime {
    var registration: AccountRegistration
    var reference: AccountRef
    var status: SessionStatus = .initializing
    var credentials: [Audience: CredentialRef] = [:]
    var requests: [UUID: SessionRequest] = [:]
    var diagnostic: SessionDiagnostic?
    var removal: RemovalLease?

    var snapshot: AccountSessionSnapshot {
      AccountSessionSnapshot(
        registration: registration, reference: reference, status: status, diagnostic: diagnostic)
    }

    mutating func cancel(scope: RequestScope? = nil) {
      for (id, request) in requests where scope == nil || request.scope == scope {
        requests.removeValue(forKey: id)
      }
    }
  }

  private var initialized = false
  private var snapshotRevision: UInt64 = 0
  private var accounts: [AccountID: AccountRuntime] = [:]
  private var generations: [AccountID: UInt64] = [:]
  private var activeAccount: AccountID?
  private var windowAccounts: [UUID: AccountID] = [:]
  private var selectionRevision: UInt64 = 0
  private var lifecycleRevision: UInt64 = 0
  private var removedAt: [AccountID: UInt64] = [:]
  private var confirmedRemovals: [AccountID: UInt64] = [:]
  private var chatLockEpochs: [AccountID: UInt64] = [:]
  private var logins: [UUID: LoginLease] = [:]
  private var prepared: [UUID: AccountRef] = [:]
  private var subscribers: [UUID: AsyncStream<SessionSnapshot>.Continuation] = [:]

  public init() {}

  private func secondaryActiveAccounts() -> Set<AccountID> {
    Set(
      windowAccounts.values.filter { id in
        guard let runtime = accounts[id], runtime.status != .signingOut else { return false }
        return true
      })
  }

  private func isAccountVisible(_ account: AccountID) -> Bool {
    activeAccount == account || windowAccounts.values.contains(account)
  }

  public func registerWindowAccount(_ account: AccountID, sceneID: UUID) {
    guard initialized, let runtime = accounts[account], runtime.status == .ready else {
      unregisterWindowAccount(sceneID: sceneID)
      return
    }
    guard windowAccounts[sceneID] != account else { return }
    let previous = windowAccounts.updateValue(account, forKey: sceneID)
    if let previous, previous != account {
      deactivateIfInvisible(previous)
    }
    publish()
  }

  public func unregisterWindowAccount(sceneID: UUID) {
    guard let removed = windowAccounts.removeValue(forKey: sceneID) else { return }
    deactivateIfInvisible(removed)
    publish()
  }

  /// When an account is no longer shown in the main window or any post window, cancel its
  /// page-scoped requests and rotate its session generation so stale responses cannot land.
  private func deactivateIfInvisible(_ account: AccountID) {
    guard !isAccountVisible(account), var runtime = accounts[account],
      runtime.status != .signingOut
    else { return }
    runtime.cancel(scope: .page)
    if let generation = try? nextGeneration(account) {
      runtime.reference = AccountRef(id: account, sessionGeneration: generation)
      runtime.credentials = runtime.credentials.mapValues {
        CredentialRef(
          account: runtime.reference, audience: $0.audience, mode: $0.mode, revision: $0.revision)
      }
    }
    accounts[account] = runtime
  }

  public func snapshot() -> SessionSnapshot {
    SessionSnapshot(
      revision: snapshotRevision, initialized: initialized,
      accounts: accounts.values.map(\.snapshot).sorted { $0.id.userID < $1.id.userID },
      activeAccount: activeAccount,
      logins: logins.values.sorted { $0.contextID.uuidString < $1.contextID.uuidString },
      secondaryActiveAccounts: secondaryActiveAccounts(),
      confirmedRemovals: confirmedRemovals,
      chatLockEpochs: chatLockEpochs)
  }

  /// Records a removal completed during startup journal recovery before `restore(_:active:)`.
  public func recordRecoveredRemoval(_ account: AccountID) {
    if lifecycleRevision < UInt64.max { lifecycleRevision += 1 }
    confirmedRemovals[account] = lifecycleRevision
  }

  public func snapshots() -> AsyncStream<SessionSnapshot> {
    let id = UUID()
    let pair = AsyncStream<SessionSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
    subscribers[id] = pair.continuation
    pair.continuation.yield(snapshot())
    pair.continuation.onTermination = { [weak self] _ in
      Task { await self?.removeSubscriber(id) }
    }
    return pair.stream
  }

  private func removeSubscriber(_ id: UUID) { subscribers.removeValue(forKey: id) }
  private func publish() {
    if snapshotRevision < UInt64.max { snapshotRevision += 1 }
    for continuation in subscribers.values { continuation.yield(snapshot()) }
  }

  /// Restores persisted account registrations once at startup. Accounts with missing or corrupt
  /// credentials are quarantined in `.recoverableInvalidSession` with diagnostic context rather
  /// than dropped or allowed to taint healthy accounts.
  public func restore(_ restored: [RestoredSession], active: AccountID?) throws(SessionError) {
    guard !initialized else { throw .alreadyInitialized }
    var result: [AccountID: AccountRuntime] = [:]
    for entry in restored {
      let id = entry.registration.id
      guard !id.userID.isEmpty, result[id] == nil else { throw .invalidIdentity }
      let credential = entry.credential
      let valid = credential?.account.id == id && (credential?.revision ?? 0) > 0
      let reference =
        valid
        ? (credential?.account ?? AccountRef(id: id, sessionGeneration: 0))
        : AccountRef(id: id, sessionGeneration: 0)
      var runtime = AccountRuntime(registration: entry.registration, reference: reference)
      if let credential, valid, entry.diagnostic == nil {
        runtime.credentials[credential.audience] = credential
      } else {
        runtime.status = .recoverableInvalidSession
        runtime.diagnostic = entry.diagnostic ?? .corruptCredential
      }
      result[id] = runtime
    }
    accounts = result
    generations = result.mapValues { $0.reference.sessionGeneration }
    activeAccount = active.flatMap { result[$0] != nil ? $0 : nil }
    initialized = true
    publish()
  }

  public func beginLogin(target: AccountID? = nil) throws(SessionError) -> LoginLease {
    guard initialized else { throw .notInitialized }
    if let target, accounts[target] == nil { throw .unknownAccount }
    if let target, accounts[target]?.removal != nil { throw .notReady }
    for old in logins.values where old.target == target {
      logins.removeValue(forKey: old.contextID)
      prepared.removeValue(forKey: old.contextID)
    }
    guard lifecycleRevision < UInt64.max else { throw .generationExhausted }
    lifecycleRevision += 1
    let lease = LoginLease(
      contextID: UUID(), target: target, selectionRevision: selectionRevision,
      creationRevision: lifecycleRevision)
    logins[lease.contextID] = lease
    publish()
    return lease
  }

  public func validateLogin(_ lease: LoginLease) throws(SessionError) {
    guard logins[lease.contextID] == lease, lease.selectionRevision == selectionRevision else {
      throw .superseded
    }
  }

  /// Reserve ownership before persisting credentials. A second identity cannot reuse the slot.
  public func prepareLogin(_ lease: LoginLease, account: AccountID) throws(SessionError)
    -> AccountRef
  {
    try validateLogin(lease)
    guard !account.userID.isEmpty, lease.target == nil || lease.target == account else {
      throw .invalidIdentity
    }
    guard accounts[account]?.removal == nil else { throw .notReady }
    guard (removedAt[account] ?? 0) < lease.creationRevision else { throw .superseded }
    if let existing = prepared[lease.contextID] {
      guard existing.id == account else { throw .invalidIdentity }
      return existing
    }
    let reference = AccountRef(id: account, sessionGeneration: try nextGeneration(account))
    prepared[lease.contextID] = reference
    return reference
  }

  public func completeLogin(
    _ lease: LoginLease, registration: AccountRegistration, cookieRevision: UInt64
  ) throws(SessionError) {
    try validateLogin(lease)
    guard let reference = prepared[lease.contextID], reference.id == registration.id,
      registration.loginContextID == lease.contextID, cookieRevision > 0
    else { throw .invalidIdentity }
    if activeAccount != registration.id {
      guard selectionRevision < UInt64.max else { throw .generationExhausted }
    }
    accounts[registration.id]?.cancel()
    windowAccounts = windowAccounts.filter { $0.value != registration.id }
    var runtime = AccountRuntime(registration: registration, reference: reference)
    runtime.credentials[.xWeb] = CredentialRef(
      account: reference, audience: .xWeb, mode: .cookie, revision: cookieRevision)
    accounts[registration.id] = runtime
    logins.removeValue(forKey: lease.contextID)
    prepared.removeValue(forKey: lease.contextID)
    try select(registration.id)
    publish()
  }

  public func cancelLogin(_ lease: LoginLease) {
    guard logins[lease.contextID] == lease else { return }
    logins.removeValue(forKey: lease.contextID)
    prepared.removeValue(forKey: lease.contextID)
    publish()
  }

  private func nextGeneration(_ account: AccountID) throws(SessionError) -> UInt64 {
    let previous = generations[account] ?? 0
    guard previous < UInt64.max else { throw .generationExhausted }
    generations[account] = previous + 1
    return previous + 1
  }

  /// Switches the active account atomically: cancels the outgoing account's page-scoped requests
  /// and invalidates pending login leases so late responses cannot write into the newly selected
  /// account. A routine switch keeps the outgoing account's session generation, so its
  /// `AccountScope` and timelines survive; re-login, removal and quarantine still rotate or end it.
  public func select(_ account: AccountID) throws(SessionError) {
    guard initialized else { throw .notInitialized }
    guard let selected = accounts[account], selected.status != .signingOut else {
      throw .unknownAccount
    }
    guard activeAccount != account else { return }
    guard selectionRevision < UInt64.max else { throw .generationExhausted }
    if let old = activeAccount {
      chatLockEpochs[old, default: 0] &+= 1
      if !windowAccounts.values.contains(old) {
        accounts[old]?.cancel(scope: .page)
      }
    }
    selectionRevision += 1
    logins.removeAll()
    prepared.removeAll()
    activeAccount = account
    publish()
  }

  public func beginRequest(
    account: AccountID, audience: Audience = .xWeb, scope: RequestScope = .page,
    queryGeneration: UInt64 = 0
  ) throws(SessionError) -> SessionRequest {
    guard var runtime = accounts[account], runtime.status == .ready,
      let credential = runtime.credentials[audience]
    else { throw .notReady }
    guard scope == .background || isAccountVisible(account) else { throw .superseded }
    let request = SessionRequest(
      lease: RequestLease(credential: credential, queryGeneration: queryGeneration), scope: scope)
    runtime.requests[request.lease.requestID] = request
    accounts[account] = runtime
    return request
  }

  /// Ownership can be ready while each feature module independently remains pending.
  public func activateLocalSession(_ reference: AccountRef) throws(SessionError) {
    guard var runtime = accounts[reference.id], runtime.reference == reference,
      runtime.status == .initializing, runtime.credentials[.xWeb] != nil
    else { throw .notReady }
    runtime.status = .ready
    accounts[reference.id] = runtime
    publish()
  }

  /// Brings back an account whose saved session the keychain could not give at launch, once its
  /// credential has been read. Only an account still waiting on the keychain changes; it
  /// becomes ready in place under a generation newer than any it has used.
  @discardableResult
  public func recoverUnavailableSession(_ credential: CredentialRef) throws(SessionError)
    -> AccountRef
  {
    let account = credential.account.id
    guard initialized, var runtime = accounts[account],
      runtime.status == .recoverableInvalidSession, runtime.diagnostic == .credentialUnavailable,
      runtime.removal == nil, credential.audience == .xWeb, credential.revision > 0
    else { throw .notReady }
    let generation = max(credential.account.sessionGeneration, generations[account] ?? 0)
    let reference = AccountRef(id: account, sessionGeneration: generation)
    generations[account] = generation
    runtime.reference = reference
    runtime.credentials = [
      .xWeb: CredentialRef(
        account: reference, audience: .xWeb, mode: credential.mode, revision: credential.revision)
    ]
    runtime.status = .ready
    runtime.diagnostic = nil
    accounts[account] = runtime
    publish()
    return reference
  }

  public func quarantine(_ account: AccountID, diagnostic: SessionDiagnostic) {
    guard var runtime = accounts[account] else { return }
    runtime.cancel()
    windowAccounts = windowAccounts.filter { $0.value != account }
    runtime.status = .recoverableInvalidSession
    runtime.diagnostic = diagnostic
    accounts[account] = runtime
    publish()
  }

  /// Updates the cached display name and username on an existing account's registration when newer
  /// profile metadata is observed, keeping its session status and generation untouched.
  public func updateRegistrationIdentity(
    _ account: AccountID, displayName: String?, username: String?
  ) {
    guard var runtime = accounts[account], runtime.status != .signingOut else { return }
    let nextName = displayName ?? runtime.registration.displayName
    let nextHandle = username ?? runtime.registration.username
    guard
      nextName != runtime.registration.displayName || nextHandle != runtime.registration.username
    else { return }
    runtime.registration.displayName = nextName
    runtime.registration.username = nextHandle
    accounts[account] = runtime
    publish()
  }

  public func validate(_ request: SessionRequest) throws(SessionError) {
    let captured = request.lease.credential
    guard let runtime = accounts[captured.account.id],
      runtime.requests[request.lease.requestID] == request,
      let current = runtime.credentials[captured.audience], current.mode == captured.mode,
      current.revision == captured.revision, runtime.status != .signingOut,
      request.scope == .background
        || (runtime.reference == captured.account && isAccountVisible(captured.account.id))
    else { throw .superseded }
  }

  /// Ends a request by identity.
  public func finishRequest(id: UUID, account: AccountID) {
    accounts[account]?.requests.removeValue(forKey: id)
  }

  public func finishRequest(_ request: SessionRequest) {
    let account = request.lease.credential.account.id
    guard accounts[account]?.requests[request.lease.requestID] == request else { return }
    accounts[account]?.requests.removeValue(forKey: request.lease.requestID)
  }

  public func credential(for account: AccountID, audience: Audience = .xWeb) -> CredentialRef? {
    accounts[account]?.credentials[audience]
  }

  /// Call before async Keychain/WebKit/database cleanup. No request survives this transition.
  public func beginRemoval(_ account: AccountID) throws(SessionError) -> RemovalLease {
    guard var runtime = accounts[account] else { throw .unknownAccount }
    if let existing = runtime.removal { return existing }
    guard lifecycleRevision < UInt64.max else { throw .generationExhausted }
    lifecycleRevision += 1
    removedAt[account] = lifecycleRevision
    let lease = RemovalLease(account: account, id: UUID())
    runtime.cancel()
    windowAccounts = windowAccounts.filter { $0.value != account }
    runtime.status = .signingOut
    runtime.removal = lease
    accounts[account] = runtime
    for login in logins.values
    where login.target == account || prepared[login.contextID]?.id == account {
      cancelLogin(login)
    }
    publish()
    return lease
  }

  public func removalFailed(_ lease: RemovalLease) throws(SessionError) {
    guard accounts[lease.account]?.removal == lease else { throw .superseded }
    accounts[lease.account]?.status = .recoverableInvalidSession
    accounts[lease.account]?.diagnostic = .cleanupFailed
    publish()
  }

  public func completeRemoval(_ lease: RemovalLease) throws(SessionError) -> RemovalOutcome {
    guard accounts[lease.account]?.removal == lease else { throw .superseded }
    accounts.removeValue(forKey: lease.account)
    windowAccounts = windowAccounts.filter { $0.value != lease.account }
    if lifecycleRevision < UInt64.max { lifecycleRevision += 1 }
    confirmedRemovals[lease.account] = lifecycleRevision
    if activeAccount == lease.account {
      activeAccount = nil
      if let next = accounts.values.filter({ $0.status == .ready }).map(\.registration.id).sorted(
        by: { $0.userID < $1.userID }).first
      {
        try select(next)
      }
    }
    publish()
    return .localRemoved(lease.account)
  }
}

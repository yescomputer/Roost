public import Foundation
public import Observation
public import RoostCredentials
public import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
public import RoostPersistence

public enum AccountServiceError: Error, Sendable { case notReady, busy, changed, reloadRequired }

/// The step at which a saved session could not be restored at launch. It names the step only and
/// never carries a credential value, so diagnostics can report it.
public enum SessionRestoreFailure: String, Sendable, Codable {
  /// The keychain had no item for the session, or one the vault could not read.
  case vaultMissing, vaultCorrupt
  /// The keychain item belongs to another incarnation or is older than the account's metadata.
  case vaultVersionMismatch
  /// The payload did not decode, or describes another account or revision.
  case payloadUnreadable, payloadMismatch
  /// The saved `auth_token` or `ct0` Cookie is past its expiry.
  case authTokenExpired, csrfTokenExpired
  /// The saved Cookies lack a usable `auth_token` or `ct0`.
  case signInCookiesMissing
  /// The keychain could not be read, for example before the device's first unlock.
  case keychainUnavailable

  /// The same step in the closed diagnostic vocabulary.
  public var diagnosticStage: DiagnosticStage {
    switch self {
    case .vaultMissing: .vaultMissing
    case .vaultCorrupt: .vaultCorrupt
    case .vaultVersionMismatch: .vaultVersionMismatch
    case .payloadUnreadable: .payloadUnreadable
    case .payloadMismatch: .payloadMismatch
    case .authTokenExpired: .authTokenExpired
    case .csrfTokenExpired: .csrfTokenExpired
    case .signInCookiesMissing: .signInCookiesMissing
    case .keychainUnavailable: .keychainUnavailable
    }
  }
}

/// Coordinates multi-account lifecycle across `SessionRegistry`, Keychain `CredentialVault`,
/// per-account `CookieJar` instances, `ActiveAccountPointer`, `PersistenceActor` and isolated
/// WebKit data stores. Serializes Cookie rotations per account (persisting to Keychain before
/// updating in-memory jars and metadata), isolates corrupt accounts with restore diagnostics, and
/// removes only the target account's tasks, credentials and data on sign-out while reporting local
/// removal distinctly from server revocation.
@MainActor @Observable
public final class AccountService {
  public nonisolated let observations = RequestObservationClock()
  public nonisolated let credentialAuthority = CredentialRevisionAuthority()
  public private(set) var isMutating = false
  public private(set) var current: SessionSnapshot?
  public private(set) var hasPendingCleanup = false
  public private(set) var unidentifiedRecordCount = 0
  /// Why each saved session that failed to restore at this launch did so, until it signs in
  /// again or is removed.
  @ObservationIgnored public private(set) var restoreFailures: [AccountID: SessionRestoreFailure] =
    [:]
  @ObservationIgnored let persistence: PersistenceActor
  @ObservationIgnored let vault: CredentialVault
  @ObservationIgnored private let diagnostics: Diagnostics
  @ObservationIgnored private let chatPINStore: ChatPINStore?
  @ObservationIgnored private let attachments: (any AttachmentStoring)?
  @ObservationIgnored private let durableReceipts: (any AccountReceiptRemoving)?
  @ObservationIgnored private let pointer: ActiveAccountPointer
  @ObservationIgnored private let webContexts: any WebContextStore
  @ObservationIgnored private let ownsAllWebContexts: Bool
  @ObservationIgnored let registry = SessionRegistry()
  @ObservationIgnored var jars: [AccountID: CookieJar] = [:]
  @ObservationIgnored var sessions: [AccountID: WebSessionSlot] = [:]
  @ObservationIgnored var cookieCommits: [AccountID: CookieCommitGate] = [:]
  @ObservationIgnored private var activeLogins: Set<UUID> = []
  @ObservationIgnored private var committingContext: UUID?
  @ObservationIgnored private var shouldSweepOrphanWebContexts = false
  @ObservationIgnored private var activeOrphanSweep:
    (id: UUID, task: Task<Void, Never>, cancelled: Bool)?
  @ObservationIgnored private var activeOrphanSweepCallers: Set<UUID> = []
  @ObservationIgnored private var registeredReceiptFences: [DurableAccountReceipts] = []
  @ObservationIgnored private var registeredCacheRoots: Set<URL> = []
  @ObservationIgnored private var observation: Task<Void, Never>?
  @ObservationIgnored private(set) var started = false
  /// Invoked synchronously on `@MainActor` (and awaited before `select`/`completeLogin`/`remove`
  /// returns) when the main window switches away from an account or removes one.
  @ObservationIgnored public var onMainAccountDeparted: (@MainActor (AccountID) async -> Void)?
  @ObservationIgnored private var mainAccountDepartureObservers:
    [UUID: @MainActor (AccountID) async -> Void] = [:]

  @discardableResult
  public func addMainAccountDepartureObserver(
    _ observer: @escaping @MainActor (AccountID) async -> Void
  ) -> UUID {
    let id = UUID()
    mainAccountDepartureObservers[id] = observer
    return id
  }

  public func removeMainAccountDepartureObserver(_ id: UUID) {
    mainAccountDepartureObservers.removeValue(forKey: id)
  }

  func notifyMainAccountDeparted(_ account: AccountID) async {
    await onMainAccountDeparted?(account)
    for observer in Array(mainAccountDepartureObservers.values) {
      await observer(account)
    }
  }

  package var sharedAttachments: (any AttachmentStoring)? { attachments }
  package var sharedAttachmentStore: AttachmentStore? { attachments as? AttachmentStore }
  package var sharedDurableReceipts: DurableAccountReceipts? {
    durableReceipts as? DurableAccountReceipts
  }
  package var sharedChatPINStore: ChatPINStore? { chatPINStore }

  /// Scoped to the exact SwiftData store file URL so two independent account databases living in
  /// the same parent directory NEVER share cleanup manifests or delete each other's files.
  private var serviceRootsManifestURL: URL? {
    persistence.databaseFileURL.map { URL(fileURLWithPath: $0.path + ".roost-roots-v1.json") }
  }

  /// Atomically registers both the receipt root and timeline cache root across `fence` and the
  /// database-scoped manifest so a failed `ReadingEnvironment.init` leaves zero partial cleanup
  /// authorization, while cold-restarted services (including protocol-wrapped
  /// `AccountReceiptRemoving` and startup pending-removal recovery) clean both receipts and cache
  /// snapshots cleanly.
  package func registerDurableRoots(
    receiptRoot: ApplicationSupportRoot, cacheRoot: URL, fence: DurableAccountReceipts
  ) throws {
    let allowTemp =
      serviceRootsManifestURL.map {
        AdditionalRootManifest.isUnderTemporaryDirectory($0.deletingLastPathComponent())
      } ?? false
    try AdditionalRootManifest.registerTransactional(
      receiptRoot: receiptRoot,
      cacheRoot: cacheRoot,
      durableReceipts: fence,
      serviceManifestURL: serviceRootsManifestURL,
      serviceAllowTemporaryForTesting: allowTemp)
    registeredCacheRoots.insert(
      URL(fileURLWithPath: cacheRoot.standardizedFileURL.path, isDirectory: true))
    registerReceiptFence(fence)
  }

  /// Registers a fallback receipt fence (used when `AccountService` was initialized with a
  /// protocol-wrapped `any AccountReceiptRemoving`) so `synchronize`, `beginRemoval`, and
  /// `drainAndRemoveAccount` enforce the same barrier across all active and previously-created
  /// receipt stores.
  package func registerReceiptFence(_ fence: DurableAccountReceipts) {
    if sharedDurableReceipts === fence { return }
    if registeredReceiptFences.contains(where: { $0 === fence }) { return }
    registeredReceiptFences.append(fence)
    if let snapshot = current {
      let activeOwners = Set(
        snapshot.accounts
          .filter { $0.status != .signingOut && $0.diagnostic != .cleanupFailed }
          .map(\.reference))
      fence.synchronize(activeOwners, revision: snapshot.revision)
    }
  }

  public init(
    persistence: PersistenceActor, vault: CredentialVault, pointer: ActiveAccountPointer,
    webContexts: any WebContextStore, ownsAllWebContexts: Bool = false,
    chatPINStore: ChatPINStore? = nil, attachments: any AttachmentStoring,
    durableReceipts: any AccountReceiptRemoving, defaultCacheRoot: URL? = nil
  ) {
    self.persistence = persistence
    self.vault = vault
    diagnostics = Diagnostics(category: .persistence)
    self.chatPINStore = chatPINStore
    self.attachments = attachments
    self.durableReceipts = durableReceipts
    self.pointer = pointer
    self.webContexts = webContexts
    self.ownsAllWebContexts = ownsAllWebContexts
    if let defaultCacheRoot {
      registeredCacheRoots.insert(defaultCacheRoot.standardizedFileURL)
    }
  }

  /// Package-scoped test initializer for isolated unit tests that do not own a draft or durable
  /// receipt lifecycle. Production code must use the public initializer requiring both stores.
  package init(
    persistence: PersistenceActor, vault: CredentialVault, pointer: ActiveAccountPointer,
    webContexts: any WebContextStore, ownsAllWebContexts: Bool = false,
    chatPINStore: ChatPINStore? = nil, defaultCacheRoot: URL? = nil,
    diagnostics: Diagnostics = Diagnostics(category: .persistence)
  ) {
    self.persistence = persistence
    self.vault = vault
    self.diagnostics = diagnostics
    self.chatPINStore = chatPINStore
    self.attachments = nil
    self.durableReceipts = nil
    self.pointer = pointer
    self.webContexts = webContexts
    self.ownsAllWebContexts = ownsAllWebContexts
    if let defaultCacheRoot {
      registeredCacheRoots.insert(defaultCacheRoot.standardizedFileURL)
    }
  }

  deinit { observation?.cancel() }

  /// Streams committed session snapshots from `SessionRegistry` for the single process-level
  /// account lifecycle coordinator.
  public func snapshots() async -> AsyncStream<SessionSnapshot> {
    await registry.snapshots()
  }

  func accept(_ snapshot: SessionSnapshot) {
    guard current.map({ $0.revision <= snapshot.revision }) ?? true else { return }
    current = snapshot
    // Synchronize EVERY account's session generation into `credentialAuthority` (including
    // departed accounts whose generation advanced when leaving their last visible window),
    // preserving higher same-generation credential revisions and removal tombstones.
    for account in snapshot.accounts {
      if account.status == .signingOut || account.diagnostic == .cleanupFailed {
        credentialAuthority.removeAccount(account.id)
      } else {
        credentialAuthority.advanceGeneration(account.reference)
      }
    }
    let activeOwners = Set(
      snapshot.accounts
        .filter { $0.status != .signingOut && $0.diagnostic != .cleanupFailed }
        .map(\.reference))
    attachments?.synchronize(activeOwners, revision: snapshot.revision)
    durableReceipts?.synchronize(activeOwners, revision: snapshot.revision)
    for fence in registeredReceiptFences {
      fence.synchronize(activeOwners, revision: snapshot.revision)
    }
    chatPINStore?.synchronize(activeOwners, revision: snapshot.revision)
  }

  private func lockDepartedMainAccount(previous: AccountID?, next: AccountID?) async {
    if let previous, previous != next {
      await notifyMainAccountDeparted(previous)
    }
  }

  private func key(_ account: AccountID, context: UUID) -> SecretKey {
    SecretKey(account: account, audience: .xWeb, mode: .cookie, contextID: context)
  }

  /// The step to report if the saved Cookies cannot restore a sign-in: an `auth_token` that
  /// exists only past its expiry, otherwise missing sign-in Cookies. An expired or missing `ct0`
  /// is recovered from the web home response at runtime rather than blocking launch.
  private static func signInFailure(_ jar: CookieJarSnapshot, now: Date = Date())
    -> SessionRestoreFailure
  {
    func expired(_ name: String) -> Bool {
      let named = jar.cookies.filter { $0.name == name }
      return !named.isEmpty && named.allSatisfy { $0.expires.map { $0 <= now } ?? false }
    }
    if expired("auth_token") { return .authTokenExpired }
    return .signInCookiesMissing
  }

  /// Reads one saved session back from the keychain and checks it; on success the account's
  /// Cookie jar and session slot are installed and its credential is returned.
  private enum RestoreOutcome {
    case restored(CredentialRef)
    case failed(SessionRestoreFailure)
  }

  private func restoreSession(_ metadata: AccountMetadata, origin: URL) async -> RestoreOutcome {
    let account = metadata.registration.id
    // Each step names itself before it runs, so a failure reports where it stopped.
    var failure: SessionRestoreFailure = .vaultCorrupt
    do {
      switch try await vault.load(key(account, context: metadata.registration.loginContextID)) {
      case .missing: return .failed(.vaultMissing)
      case .corrupt: return .failed(.vaultCorrupt)
      case .available(let stored):
        let expected = metadata.vaultVersion
        failure = .vaultVersionMismatch
        guard stored.version.incarnation == expected.incarnation,
          stored.version.revision >= expected.revision
        else { throw WebIdentityError.invalidPayload }
        failure = .payloadUnreadable
        let payload = try JSONDecoder().decode(WebSessionPayload.self, from: stored.payload)
        let newer = stored.version.revision > expected.revision
        failure = .payloadMismatch
        let jar = try payload.validated(for: metadata, newerVault: newer)
        failure = Self.signInFailure(payload.cookieJar)
        _ = try await jar.authentication(for: origin, requireCSRF: false)
        let restored = await jar.currentReference()
        if newer {
          // The vault commits Cookie rotations; metadata that lagged behind catches up here.
          // A failed catch-up is retried on the next launch and does not block this session.
          _ = try? await persistence.advanceCredential(
            account: account, contextID: metadata.registration.loginContextID,
            credential: restored, vaultVersion: stored.version)
        }
        jars[account] = jar
        sessions[account] = WebSessionSlot(
          contextID: metadata.registration.loginContextID, vaultVersion: stored.version,
          profile: payload.profile)
        credentialAuthority.record(restored)
        return .restored(restored)
      }
    } catch is SecretStoreError {
      return .failed(.keychainUnavailable)
    } catch {
      return .failed(failure)
    }
  }

  /// Reads again the saved sessions the keychain could not give at launch, for example before
  /// the device's first unlock. A session that now reads becomes ready in place; one that
  /// fails another way asks to sign in again; one still unreadable waits for the next try.
  public func retryUnavailableSessions() async {
    guard started, !isMutating, let origin = URL(string: "https://x.com/") else { return }
    let waiting = Set(
      (current?.accounts ?? []).filter {
        $0.status == .recoverableInvalidSession && $0.diagnostic == .credentialUnavailable
      }.map(\.id))
    guard !waiting.isEmpty else { return }
    isMutating = true
    defer { isMutating = false }
    guard let batch = try? await persistence.loadAccounts() else { return }
    for metadata in batch.accounts where waiting.contains(metadata.registration.id) {
      let account = metadata.registration.id
      switch await restoreSession(metadata, origin: origin) {
      case .restored(let credential):
        if (try? await registry.recoverUnavailableSession(credential)) != nil {
          restoreFailures[account] = nil
        }
      case .failed(.keychainUnavailable): continue
      case .failed(let failure):
        restoreFailures[account] = failure
        diagnostics.record(.sessionRestoreFailed, stage: failure.diagnosticStage)
        await registry.quarantine(account, diagnostic: .corruptCredential)
      }
    }
    accept(await registry.snapshot())
  }

  /// Current session status of a known account, if loaded.
  public func sessionStatus(for account: AccountID) -> SessionStatus? {
    current?.accounts.first { $0.id == account }?.status
  }

  /// Whether the account's jar currently holds a non-expired `auth_token` and `ct0` for `origin`.
  public func hasUsableCSRF(for owner: AccountRef, origin: URL) async -> Bool {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true,
      let jar = jars[owner.id]
    else { return false }
    return (try? await jar.authentication(for: origin, requireCSRF: true)) != nil
  }

  /// Current stored Cookie jar revision for `owner`, used to avoid redundant back-to-back CSRF
  /// refreshes after another request already rotated Cookies.
  public func cookieRevision(for owner: AccountRef) async -> UInt64? {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true,
      let jar = jars[owner.id]
    else { return nil }
    return await jar.snapshot().revision
  }

  /// Active cookies for a matching ready account session, used to keep the account's isolated
  /// WebKit container aligned with native rotated cookies before opening in-app web flows.
  public func webSessionCookies(for owner: AccountRef) async -> [CookieRecord] {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true,
      let jar = jars[owner.id]
    else { return [] }
    return await jar.activeCookies()
  }

  /// Numeric user ID reported by the account's active `twid` cookie for `origin`, if present.
  public func cookieUserID(for owner: AccountRef, origin: URL) async -> String? {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true,
      let jar = jars[owner.id]
    else { return nil }
    return await jar.twidUserID(for: origin)
  }

  /// Records a value-free session recovery lifecycle event in the service's diagnostics.
  public func recordSessionRecovery(started: Bool, reason: SessionAuthReason) {
    if started {
      diagnostics.record(.sessionRecoveryStarted, stage: reason.diagnosticStage)
    } else {
      diagnostics.record(.sessionRecoverySucceeded, stage: reason.diagnosticStage)
    }
  }

  /// Persists the account's latest observed display name and username onto its registration so
  /// account panels and recovery screens still name the account when timeline caches are empty.
  public func updateAccountIdentity(
    for owner: AccountRef, displayName: String?, username: String?
  ) async {
    guard started,
      let existing = current?.accounts.first(where: {
        $0.reference == owner && $0.status != .signingOut
      })
    else { return }
    let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedHandle = username?.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
    let nextName =
      (trimmedName?.isEmpty == false ? trimmedName : nil) ?? existing.registration.displayName
    let nextHandle =
      (trimmedHandle?.isEmpty == false ? trimmedHandle : nil) ?? existing.registration.username
    guard
      nextName != existing.registration.displayName || nextHandle != existing.registration.username
    else { return }
    _ = try? await persistence.updateAccountIdentity(
      account: owner.id, displayName: nextName, username: nextHandle)
    await registry.updateRegistrationIdentity(
      owner.id, displayName: nextName, username: nextHandle)
    accept(await registry.snapshot())
  }

  /// Moves a session into `.recoverableInvalidSession` after runtime validation or recovery
  /// confirms the server rejected its credentials. Stale generations or sessions already replaced
  /// are ignored so late failures never disturb a newer sign-in. Returns true when this call
  /// performed the transition.
  @discardableResult
  public func markSessionExpired(
    _ owner: AccountRef, failure: SessionRestoreFailure = .authTokenExpired,
    reason: SessionAuthReason = .expiredToken
  ) async -> Bool {
    guard
      current?.accounts.contains(where: { $0.reference == owner && $0.status == .ready }) == true
    else { return false }
    restoreFailures[owner.id] = failure
    await registry.quarantine(owner.id, diagnostic: .corruptCredential)
    accept(await registry.snapshot())
    diagnostics.record(
      .sessionRecoveryFailed, cause: .authentication, stage: reason.diagnosticStage)
    return true
  }

  public func start() async throws {
    if started { return }
    guard !isMutating else { throw AccountServiceError.busy }
    isMutating = true
    defer { isMutating = false }
    let failures = try await recoverJournals()
    var removalFailures = failures
    for plan in try await persistence.pendingRemovals() {
      do {
        try await cleanupRemoval(plan)
        await registry.recordRecoveredRemoval(plan.account)
      } catch {
        removalFailures.insert(plan.account)
        hasPendingCleanup = true
      }
    }
    let batch = try await persistence.loadAccounts()
    var restored: [RestoredSession] = []
    guard let origin = URL(string: "https://x.com/") else { throw AccountServiceError.notReady }
    for metadata in batch.accounts {
      let account = metadata.registration.id
      var diagnostic: SessionDiagnostic?
      var credential: CredentialRef?
      if metadata.pendingRemoval || removalFailures.contains(account) {
        diagnostic = .cleanupFailed
      } else {
        switch await restoreSession(metadata, origin: origin) {
        case .restored(let read): credential = read
        case .failed(let failure):
          restoreFailures[account] = failure
          diagnostics.record(.sessionRestoreFailed, stage: failure.diagnosticStage)
          diagnostic = failure == .keychainUnavailable ? .credentialUnavailable : .corruptCredential
        }
      }
      restored.append(
        RestoredSession(
          registration: metadata.registration, credential: credential, diagnostic: diagnostic))
    }
    for invalid in batch.invalid {
      if let account = invalid.account {
        restored.append(
          RestoredSession(
            registration: AccountRegistration(id: account, loginContextID: invalid.contextID),
            credential: nil, diagnostic: .corruptAccount))
      } else {
        unidentifiedRecordCount += 1
      }
    }
    try await registry.restore(restored, active: pointer.read())
    for session in restored where session.diagnostic == nil {
      if let credential = session.credential {
        try await registry.activateLocalSession(credential.account)
      }
    }
    accept(await registry.snapshot())
    try pointer.write(current?.activeAccount)
    started = true
    observation = Task { [weak self, registry] in
      let stream = await registry.snapshots()
      for await snapshot in stream {
        guard !Task.isCancelled, let self else { return }
        self.accept(snapshot)
      }
    }
    // Defer non-critical global orphan WebKit store sweeping until after `.ready` so normal
    // Release cold start never stalls first paint waiting on WebKit store enumeration/deletion.
    shouldSweepOrphanWebContexts =
      ownsAllWebContexts && batch.invalid.isEmpty && removalFailures.isEmpty
  }

  /// Post-ready maintenance sweep removing orphaned WebKit data stores not owned by any
  /// registered account, invalid record, or in-flight login. Re-checks live ownership right before
  /// deleting each store so concurrent logins are never disturbed. Coalesces concurrent callers
  /// onto a single active sweep task and leaves the sweep pending when cancelled, when persistence
  /// read fails transiently, or when any removal fails so later retries reclaim orphaned stores.
  public func sweepOrphanWebContextsIfNeeded() async {
    while started, shouldSweepOrphanWebContexts, ownsAllWebContexts, unidentifiedRecordCount == 0,
      !Task.isCancelled
    {
      if let existing = activeOrphanSweep, existing.cancelled {
        // Never join an already-cancelled worker that is still unwinding; wait for it to finish
        // and loop so this fresh caller performs the sweep cleanly.
        await existing.task.value
        continue
      }
      let callerID = UUID()
      activeOrphanSweepCallers.insert(callerID)
      let sweepID: UUID
      let task: Task<Void, Never>
      if let running = activeOrphanSweep, !running.cancelled {
        sweepID = running.id
        task = running.task
      } else {
        let newID = UUID()
        let created = Task { @MainActor [weak self] in
          guard let self else { return }
          defer {
            if self.activeOrphanSweep?.id == newID {
              self.activeOrphanSweep = nil
            }
          }
          let existing = await self.webContexts.identifiers()
          guard !Task.isCancelled else { return }
          if existing.isEmpty {
            self.shouldSweepOrphanWebContexts = false
            return
          }
          // Registrations are read once; a login that commits during the sweep is still
          // protected by the in-memory sessions, logins and snapshot re-checked per store.
          guard let batch = try? await self.persistence.loadAccounts(), batch.invalid.isEmpty
          else {
            return
          }
          let registered = Set(batch.accounts.map(\.registration.loginContextID))
          var hadRemovalFailure = false
          for context in existing {
            guard !Task.isCancelled else { return }
            var protected = registered
            protected.formUnion(self.sessions.values.map(\.contextID))
            protected.formUnion(self.activeLogins)
            if let committingContext = self.committingContext {
              protected.insert(committingContext)
            }
            if let snapshot = self.current {
              protected.formUnion(snapshot.accounts.map(\.registration.loginContextID))
              protected.formUnion(snapshot.logins.map(\.contextID))
            }
            guard !protected.contains(context) else { continue }
            guard !Task.isCancelled else { return }
            do {
              try await self.webContexts.remove(context)
            } catch {
              self.hasPendingCleanup = true
              hadRemovalFailure = true
            }
          }
          if !Task.isCancelled && !hadRemovalFailure {
            self.shouldSweepOrphanWebContexts = false
          }
        }
        activeOrphanSweep = (id: newID, task: created, cancelled: false)
        sweepID = newID
        task = created
      }
      defer { activeOrphanSweepCallers.remove(callerID) }
      await withTaskCancellationHandler {
        await task.value
      } onCancel: {
        Task { @MainActor [weak self] in
          guard let self else { return }
          self.activeOrphanSweepCallers.remove(callerID)
          if self.activeOrphanSweep?.id == sweepID, self.activeOrphanSweepCallers.isEmpty {
            self.activeOrphanSweep?.cancelled = true
            self.activeOrphanSweep?.task.cancel()
          }
        }
      }
      return
    }
  }

  private func imageOwner(_ owner: AccountRef) throws -> AccountSessionSnapshot {
    guard started, let account = current?.accounts.first(where: { $0.reference == owner }),
      current?.isAccountVisible(owner.id) == true, account.status != .signingOut
    else { throw OwnershipError.superseded }
    return account
  }
  public func registerWindowAccount(_ account: AccountID, sceneID: UUID) async {
    guard started else { return }
    await registry.registerWindowAccount(account, sceneID: sceneID)
    accept(await registry.snapshot())
    if let reference = current?.accounts.first(where: { $0.id == account })?.reference,
      let jar = jars[account]
    {
      let captured = await jar.currentReference()
      if reference.sessionGeneration > captured.account.sessionGeneration {
        try? await jar.advanceSession(to: reference.sessionGeneration)
        credentialAuthority.record(await jar.currentReference())
      }
    }
  }
  public func unregisterWindowAccount(sceneID: UUID) async {
    guard started else { return }
    await registry.unregisterWindowAccount(sceneID: sceneID)
    accept(await registry.snapshot())
  }
  /// The owner is a visible, signed-in account session. Account-owned local work (image cache,
  /// media saving, profile reads) checks this before and after it suspends.
  public func validateImageAccess(_ owner: AccountRef) async throws {
    try Task.checkCancellation()
    _ = try imageOwner(owner)
  }

  public func beginLogin(target: AccountID? = nil) async throws -> LoginLease {
    guard started else { throw AccountServiceError.notReady }
    guard !isMutating else { throw AccountServiceError.busy }
    let lease = try await registry.beginLogin(target: target)
    activeLogins.insert(lease.contextID)
    accept(await registry.snapshot())
    return lease
  }

  public func endLogin(_ lease: LoginLease) async {
    // Once local commit begins it owns completion, even if a scene disappears.
    guard committingContext != lease.contextID else { return }
    await registry.cancelLogin(lease)
    activeLogins.remove(lease.contextID)
    do {
      if let pending = try await persistence.pendingLogins().first(where: {
        $0.contextID == lease.contextID
      }) {
        try await recover(pending)
      } else {
        let batch = try await persistence.loadAccounts()
        let retained =
          batch.accounts.contains { $0.registration.loginContextID == lease.contextID }
          || batch.invalid.contains { $0.contextID == lease.contextID }
        if !retained { try await webContexts.remove(lease.contextID) }
      }
    } catch { hasPendingCleanup = true }
    accept(await registry.snapshot())
  }

  public func completeLogin(_ candidate: WebLoginCandidate, lease: LoginLease) async throws {
    guard started else { throw AccountServiceError.notReady }
    guard !isMutating else { throw AccountServiceError.busy }
    try await registry.validateLogin(lease)
    isMutating = true
    committingContext = lease.contextID
    defer {
      isMutating = false
      committingContext = nil
      activeLogins.remove(lease.contextID)
    }
    let previousActive = current?.activeAccount
    var journalCreated = false
    var committed = false
    do {
      _ = try await recoverJournals()
      let reference = try await registry.prepareLogin(lease, account: candidate.account)
      let jar = CookieJar(account: reference)
      let credential = try await jar.merge(
        candidate.cookies, from: candidate.sourceURL, expected: jar.currentReference())
      _ = try await jar.authentication(for: candidate.sourceURL)
      let payload = WebSessionPayload(cookieJar: await jar.snapshot(), profile: candidate.profile)
      try await persistence.beginLogin(account: candidate.account, contextID: lease.contextID)
      journalCreated = true
      let stored = try await vault.save(
        JSONEncoder().encode(payload), for: key(candidate.account, context: lease.contextID),
        expectedVersion: nil)
      let priorRegistration = current?.accounts.first { $0.id == candidate.account }?.registration
      let metadata = AccountMetadata(
        registration: AccountRegistration(
          id: candidate.account, loginContextID: lease.contextID,
          displayName: priorRegistration?.displayName, username: priorRegistration?.username),
        credential: credential, vaultVersion: stored.version)
      try await persistence.installLogin(metadata)
      await persistence.clearReadingFence(
        account: metadata.registration.id,
        installedGeneration: metadata.credential.account.sessionGeneration)
      for cacheRoot in registeredCacheRoots {
        try? RoostCacheDatabase.clearAccountFence(
          root: cacheRoot, account: metadata.registration.id)
      }
      try Task.checkCancellation()
      try await registry.validateLogin(lease)
      // User lifecycle mutations are excluded across these awaits by isMutating.
      try await persistence.commitLogin(contextID: lease.contextID)
      committed = true
      try await registry.completeLogin(
        lease, registration: metadata.registration, cookieRevision: credential.revision)
      try await registry.activateLocalSession(reference)
      jars[candidate.account] = jar
      sessions[candidate.account] = WebSessionSlot(
        contextID: lease.contextID, vaultVersion: stored.version, profile: candidate.profile)
      credentialAuthority.record(credential)
      restoreFailures[candidate.account] = nil
      try pointer.write(candidate.account)
      accept(await registry.snapshot())
      await lockDepartedMainAccount(previous: previousActive, next: current?.activeAccount)
      if let journal = try await persistence.pendingLogins().first(where: {
        $0.contextID == lease.contextID
      }) {
        do { try await recover(journal) } catch { hasPendingCleanup = true }
      }
    } catch {
      if committed {
        await registry.quarantine(candidate.account, diagnostic: .cleanupFailed)
        accept(await registry.snapshot())
        throw AccountServiceError.reloadRequired
      }
      if journalCreated {
        // Cleanup must survive cancellation of the originating view task.
        let cleanup = Task { @MainActor in
          if let journal = try await self.persistence.pendingLogins().first(where: {
            $0.contextID == lease.contextID
          }) {
            try await self.recover(journal)
          }
        }
        do { try await cleanup.value } catch {
          hasPendingCleanup = true
          await registry.quarantine(candidate.account, diagnostic: .cleanupFailed)
        }
      }
      await registry.cancelLogin(lease)
      accept(await registry.snapshot())
      throw error
    }
  }

  public func select(_ account: AccountID) async throws {
    guard started else { throw AccountServiceError.notReady }
    guard !isMutating else { throw AccountServiceError.busy }
    isMutating = true
    defer { isMutating = false }
    let previousActive = current?.activeAccount
    try await registry.select(account)
    try pointer.write(account)
    accept(await registry.snapshot())
    await lockDepartedMainAccount(previous: previousActive, next: current?.activeAccount)
    if let reference = current?.accounts.first(where: { $0.id == account })?.reference,
      let jar = jars[account]
    {
      let captured = await jar.currentReference()
      if reference.sessionGeneration > captured.account.sessionGeneration {
        try await jar.advanceSession(to: reference.sessionGeneration)
        credentialAuthority.record(await jar.currentReference())
      }
    }
  }

  public func remove(_ account: AccountID) async throws {
    guard started else { throw AccountServiceError.notReady }
    guard !isMutating else { throw AccountServiceError.busy }
    isMutating = true
    defer { isMutating = false }
    _ = try await recoverJournals()
    let batch = try await persistence.loadAccounts()
    let revision =
      batch.accounts.first(where: { $0.registration.id == account })?.revision
      ?? batch.invalid.first(where: { $0.account == account })?.revision
    guard let revision else { throw AccountServiceError.changed }
    // Close local write gates BEFORE registry emits `signingOut` so concurrent snapshot observers
    // can never clear the admitted generation before `beginRemoval` retires it.
    credentialAuthority.removeAccount(account)
    attachments?.beginRemoval(account)
    durableReceipts?.beginRemoval(account)
    for fence in registeredReceiptFences {
      fence.beginRemoval(account)
    }
    chatPINStore?.beginRemoval(account)
    let lease = try await registry.beginRemoval(account)
    await notifyMainAccountDeparted(account)
    do {
      let plan = try await persistence.beginRemoval(account: account, expected: revision)
      try await cleanupRemoval(plan)
      _ = try await registry.completeRemoval(lease)
      restoreFailures.removeValue(forKey: account)
      jars.removeValue(forKey: account)
      sessions.removeValue(forKey: account)
      accept(await registry.snapshot())
      try pointer.write(current?.activeAccount)
    } catch {
      try? await registry.removalFailed(lease)
      accept(await registry.snapshot())
      throw error
    }
  }

  /// Every step can run again: a removal interrupted anywhere stays pending and resumes here.
  /// Support contract: only the per-database `<db>.roost-roots-v1.json` manifest format is
  /// supported; no compatibility bridge is kept for unpublished intermediate directory-level files.
  private func cleanupRemoval(_ plan: AccountRemovalPlan) async throws {
    credentialAuthority.removeAccount(plan.account)
    await credentialAuthority.drainActivePublishes(for: plan.account)
    var cacheRoots = registeredCacheRoots
    var persistedReceiptRoots: Set<ApplicationSupportRoot> = []
    if let manifestURL = serviceRootsManifestURL {
      let dbDirectory = manifestURL.deletingLastPathComponent()
      let allowTemp = AdditionalRootManifest.isUnderTemporaryDirectory(dbDirectory)
      let persisted = try AdditionalRootManifest.loadServiceRootsStrict(
        manifestURL: manifestURL, allowTemporaryForTesting: allowTemp)
      cacheRoots.formUnion(persisted.cacheRoots)
      persistedReceiptRoots = persisted.receiptRoots
    }
    let sortedCacheRoots = cacheRoots.sorted(by: { $0.path < $1.path })
    for cacheRoot in sortedCacheRoots {
      // Step 2: direct-open cache SQLite DB, record temporary removal fence, purge all account rows,
      // and truncate the WAL so deleted plaintext does not remain in main DB or WAL.
      try RoostCacheDatabase.removeAccount(
        root: cacheRoot, account: plan.account, retiredGeneration: plan.generation)
      // Step 3: stage and remove on-disk media, timeline, and any legacy cache directories.
      try await MediaDiskCache.removeAccountDirectoryOnDisk(root: cacheRoot, account: plan.account)
      try TimelineFileCache.removeAccountDirectoryOnDisk(root: cacheRoot, account: plan.account)
      try MediaLayoutLockStore.removeAccountFileOnDisk(root: cacheRoot, account: plan.account)
      try RoostCacheDatabase.removeLegacyDirectoryIfPresent(
        cacheRoot.appendingPathComponent("translations-v1", isDirectory: true))
    }
    // Step 2 (reading DB): purge seen + reading history rows and truncate WAL; throws on
    // corruption so `pendingRemoval` stays preserved.
    try await persistence.removeReadingData(
      account: plan.account, retiredGeneration: plan.generation)
    try await vault.discardLoginSlot(key(plan.account, context: plan.contextID))
    try await chatPINStore?.drainAndClear(plan.account)
    try await webContexts.remove(plan.contextID)
    try await attachments?.drainAndRemoveAccount(plan.account)
    try await durableReceipts?.drainAndRemoveAccount(plan.account)
    for fence in registeredReceiptFences {
      try await fence.drainAndRemoveAccount(plan.account)
    }
    for extraRoot in persistedReceiptRoots.sorted(by: { $0.url.path < $1.url.path }) {
      try DurableAccountReceipts(root: extraRoot).removeAccount(plan.account)
    }
    try await persistence.completeRemoval(account: plan.account, expected: plan.revision)
    // Clear temporary removal fences only after the main account row is deleted so a returning
    // same-ID user starting at sessionGeneration 1 is never blocked.
    await persistence.clearReadingFence(account: plan.account)
    for cacheRoot in sortedCacheRoots {
      try? RoostCacheDatabase.clearAccountFence(root: cacheRoot, account: plan.account)
    }
  }

  private func recoverJournals() async throws -> Set<AccountID> {
    var failures: Set<AccountID> = []
    for journal in try await persistence.pendingLogins() {
      do { try await recover(journal) } catch {
        hasPendingCleanup = true
        if journal.phase != .committed { failures.insert(journal.account) }
      }
    }
    return failures
  }

  private func recover(_ journal: PendingLoginCommit) async throws {
    if journal.phase == .committed {
      if let previous = journal.previousContextID {
        let batch = try await persistence.loadAccounts()
        let retained =
          batch.accounts.contains { $0.registration.loginContextID == previous }
          || batch.invalid.contains { $0.contextID == previous }
        if !retained {
          try await vault.discardLoginSlot(key(journal.account, context: previous))
          try await webContexts.remove(previous)
        }
      }
      try await persistence.finishLoginCleanup(contextID: journal.contextID)
    } else {
      try await vault.discardLoginSlot(key(journal.account, context: journal.contextID))
      try await webContexts.remove(journal.contextID)
      try await persistence.rollbackLogin(contextID: journal.contextID)
    }
  }
}

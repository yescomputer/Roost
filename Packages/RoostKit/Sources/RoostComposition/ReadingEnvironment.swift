public import Foundation
public import Observation
import RoostApplication
import RoostCredentials
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
public import RoostPersistence
public import RoostPlatform
public import RoostShare
public import RoostUI

/// Composition and account lifecycle; pages receive per-account immutable `AccountScope` bundles.
@MainActor @Observable public final class ReadingEnvironment: ReadingFeaturesProviding {
  public let tabCustomizationKey: String
  public let availability: ServiceCapabilities
  public let drafts: DraftResources
  @ObservationIgnored let core: ReadingAssemblyCore
  @ObservationIgnored private let sharedReading: SharedReadingResources
  @ObservationIgnored private let sharedSettings: SharedSettingsResources
  @ObservationIgnored private let sharedActions: SharedActionResources
  @ObservationIgnored private let sharedCollections: SharedCollectionResources
  @ObservationIgnored private let sharedMediaSaving: SharedMediaSavingResources
  @ObservationIgnored let sessions: AccountSessionCoordinator
  @ObservationIgnored private let fallbackScope: AccountScope
  public private(set) var activeScope: AccountScope?
  public private(set) var cachedPublishing: PublishingServices?
  @ObservationIgnored private let makePublishing: () -> PublishingServices
  @ObservationIgnored private var sensitiveMediaSyncTask: Task<Void, Never>?
  @ObservationIgnored private var memoryWarningObserver: MemoryWarningObserver?
  @ObservationIgnored private var didWaitForInitialActiveAccountRead = false

  deinit {
    sensitiveMediaSyncTask?.cancel()
  }

  public var reading: ReadingServices { (activeScope ?? fallbackScope).reading }
  public var settings: SettingsServices { (activeScope ?? fallbackScope).settings }
  public var actions: PostActionServices { (activeScope ?? fallbackScope).actions }
  public var collections: CollectionServices { (activeScope ?? fallbackScope).collections }
  public var mediaSaving: MediaSavingServices { (activeScope ?? fallbackScope).mediaSaving }

  public var publishing: PublishingServices {
    if let cachedPublishing { return cachedPublishing }
    let created = makePublishing()
    cachedPublishing = created
    return created
  }

  /// Read-only lookup for an already-created `AccountScope` (safe inside SwiftUI `body`).
  public func scope(ifPresentFor owner: AccountRef) -> AccountScope? {
    sessions.scope(ifPresentFor: owner)
  }

  /// Returns the immutable `AccountScope` bound to `owner`, preserving independent scopes across
  /// all signed-in accounts so multiple iPad windows never overwrite one another's state.
  public func scope(for owner: AccountRef) -> AccountScope {
    sessions.scope(for: owner)
  }

  /// Drops decoded images from in-memory caches on system memory pressure without disturbing disk
  /// cache entries or cancelling in-flight image loads.
  public func handleMemoryWarning() async {
    await sharedReading.images.clearMemory(cancelInFlight: false)
    if let gifLoader = sharedReading.gifImages as? ImageLoader {
      await gifLoader.clearMemory(cancelInFlight: false)
    }
  }

  /// Fast, purely in-memory binding of initial scopes before startup transitions to `.ready`.
  /// Never performs network calls or disk sweeps; full background reconciliation follows in
  /// `synchronize(_:)`.
  public func bindInitialSnapshot(_ snapshot: SessionSnapshot) {
    let active = snapshot.accounts.first { $0.id == snapshot.activeAccount }?.reference
    sharedSettings.preferences.withInitialAccountLoadSharing {
      sharedSettings.preferences.select(active)
      sessions.synchronize(snapshot)
    }
    activeScope = sessions.activeScope
  }

  // Limit the wait to one 60 Hz frame. Slower stores continue loading after initial layout.
  static let initialActiveAccountReadBudget: Duration = .milliseconds(16)

  /// First layout can use local settings that finish as the account is bound. Watch the
  /// active account only. Never wait for a save, a network refresh or another account.
  func waitForInitialActiveAccountRead(
    budget: Duration = initialActiveAccountReadBudget,
    sleep: @escaping @Sendable (Duration) async throws -> Void = {
      try await ContinuousClock().sleep(for: $0)
    }
  ) async throws {
    try Task.checkCancellation()
    guard !didWaitForInitialActiveAccountRead else { return }
    didWaitForInitialActiveAccountRead = true
    guard let scope = activeScope, let active = scope.owner else { return }

    let rootPreferences = sharedSettings.preferences
    let scopedPreferences = scope.settings.preferences
    let filters = scope.settings.filters

    func pending() -> Bool {
      (rootPreferences.account == active && rootPreferences.accountState == .loading)
        || (scopedPreferences.account == active && scopedPreferences.accountState == .loading)
        || (filters.owner == active && filters.hasPendingInitialLoad)
    }
    guard pending() else { return }

    // Every transition is published on the main actor. One buffered signal suffices even
    // when both preferences share a single read and finish on the same pass.
    let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let deadline = Task {
      try? await sleep(budget)
      signal.finish()
    }
    defer {
      deadline.cancel()
      signal.finish()
    }
    var iterator = events.makeAsyncIterator()
    while withObservationTracking(pending, onChange: { signal.yield(()) }) {
      guard await iterator.next() != nil else { break }
    }
    try Task.checkCancellation()
  }

  /// Tears down bound scopes when a startup attempt is cancelled before publishing `.ready`.
  func invalidateScopes() {
    sharedSettings.preferences.select(nil)
    for scope in sessions.scopes.values {
      scope.invalidate()
    }
    activeScope = nil
  }

  /// Immediately locks decrypted chat UI, coordinator cache, and crypto keyring for a departing
  /// account when the main window switches away or signs it out, without waiting for asynchronous
  /// maintenance synchronization.
  public func lockAccountChatImmediately(_ accountID: AccountID) async {
    for scope in sessions.scopes.values where scope.owner?.id == accountID {
      scope.reading.chat.lockAccountMemory()
    }
    await core.chatCoordinator.lockMemory(account: accountID)
    if let epoch = core.service.current?.chatLockEpochs[accountID] {
      core.scope.processedChatLockEpochs[accountID] = max(
        core.scope.processedChatLockEpochs[accountID] ?? 0, epoch)
    }
  }

  /// Retries deferred list-banner file cleanup off the main actor after startup becomes ready,
  /// coalescing concurrent callers, propagating parent cancellation to the detached worker, and
  /// keeping failed entries retriable on subsequent maintenance passes without blocking cold launch.
  public func retryPendingListBannerCleanupIfNeeded() async {
    guard !core.didRetryListBannerCleanup else { return }
    if let running = core.activeListBannerCleanupTask {
      await running.value
      return
    }
    let files = core.listBannerFiles
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.core.activeListBannerCleanupTask = nil }
      let worker = Task.detached(priority: .utility) { () -> (cancelled: Bool, failed: Bool) in
        if Task.isCancelled { return (true, false) }
        do {
          let remaining = try files.retryPending()
          return (Task.isCancelled, remaining != 0)
        } catch is CancellationError {
          return (true, false)
        } catch {
          return (false, true)
        }
      }
      let outcome = await withTaskCancellationHandler {
        await worker.value
      } onCancel: {
        worker.cancel()
      }
      guard !outcome.cancelled, !Task.isCancelled else { return }
      self.core.listBannerCleanupFailed = outcome.failed
      if !outcome.failed {
        self.core.didRetryListBannerCleanup = true
      }
      for scope in self.sessions.scopes.values {
        scope.collections.listAppearance.fileCleanupFailed = outcome.failed
      }
      self.fallbackScope.collections.listAppearance.fileCleanupFailed = outcome.failed
    }
    core.activeListBannerCleanupTask = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  public convenience init(
    persistence: PersistenceActor, service: AccountService, root: URL,
    preferences: PreferencesModel, attachmentsRoot: URL? = nil,
    shareInbox: ShareInbox? = nil, shareItemIDs: Set<UUID>? = nil,
    configuration: ReadingConfiguration = .production
  ) throws {
    let options = ReadingAssemblyOptions(
      attachmentsRoot: attachmentsRoot, shareInbox: shareInbox,
      shareItemIDs: shareItemIDs, configuration: configuration)
    try self.init(
      persistence: persistence, service: service, root: root,
      preferences: preferences, options: options)
  }

  init(
    persistence: PersistenceActor, service: AccountService, root: URL,
    preferences: PreferencesModel, options: ReadingAssemblyOptions,
    requestAssembly: ReadingAssemblyRequests? = nil,
    constructed: @escaping (ReadingAssemblyEvent) -> Void = { _ in },
    publishingFactory: ((ReadingAssemblyCore) -> PublishingServices)? = nil,
    memoryWarningCenter: NotificationCenter = .default
  ) throws {
    let core = try ReadingAssemblyCore(
      persistence: persistence, service: service, root: root,
      preferences: preferences, options: options,
      requestAssembly: requestAssembly, constructed: constructed)
    self.core = core
    let resolvedPublishing: () -> PublishingServices = {
      publishingFactory?(core) ?? core.makePublishing()
    }
    makePublishing = resolvedPublishing
    let tabKey = "roost-tab-layout:" + root.path
    tabCustomizationKey = tabKey
    availability = core.availability
    drafts = core.drafts
    let sharedReading = try core.makeSharedReading()
    let sharedSettings = core.makeSharedSettings(reading: sharedReading)
    let sharedActions = core.makeSharedActions(reading: sharedReading)
    let sharedCollections = core.makeSharedCollections(reading: sharedReading)
    let sharedMediaSaving = core.makeSharedMediaSaving()
    self.sharedReading = sharedReading
    self.sharedSettings = sharedSettings
    self.sharedActions = sharedActions
    self.sharedCollections = sharedCollections
    self.sharedMediaSaving = sharedMediaSaving

    var resolvePublishingRef: (() -> PublishingServices)?
    var resolveCachedPublishingRef: (() -> PublishingServices?)?
    var importSharesRef: (@MainActor (AccountRef, Bool) async -> ShareImportReport?)?
    var maintainCachesRef: (@MainActor () async -> Void)?
    let makeScope: (AccountRef?) -> AccountScope = { owner in
      let scopedPreferences = owner.map { sharedSettings.preferences.scoped(for: $0) }
      return AccountScope(
        owner: owner,
        tabCustomizationKey: tabKey,
        availability: core.availability,
        reading: sharedReading.makeServices(owner: owner, preferences: scopedPreferences),
        settings: sharedSettings.makeServices(owner: owner, preferences: scopedPreferences),
        actions: sharedActions.makeServices(owner: owner),
        collections: sharedCollections.makeServices(owner: owner),
        drafts: core.drafts,
        mediaSaving: sharedMediaSaving.makeServices(owner: owner),
        publishing: { resolvePublishingRef!() },
        cachedPublishing: { resolveCachedPublishingRef?() },
        importShares: { account, includeMessages in
          await importSharesRef?(account, includeMessages)
        },
        maintainCaches: { await maintainCachesRef?() })
    }
    let sessions = AccountSessionCoordinator(makeScope: makeScope)
    self.sessions = sessions
    fallbackScope = makeScope(nil)

    resolvePublishingRef = { [weak self] in
      guard let self else { return resolvedPublishing() }
      return self.publishing
    }
    resolveCachedPublishingRef = { [weak self] in
      self?.cachedPublishing
    }
    importSharesRef = { [weak self] account, includeMessages in
      await self?.importShares(into: account, includeMessages: includeMessages)
    }
    maintainCachesRef = { [weak self] in
      await self?.maintainCaches()
    }
    core.sensitiveMediaLookup = { [weak sessions] owner in
      sessions?.scope(ifPresentFor: owner)?.settings.sensitiveMedia.settings(for: owner)
    }
    core.relationshipChanged = { [weak sessions] target in
      sessions?.scope(ifPresentFor: target.owner)?.actions.profileRelations.relationshipChanged(
        target)
    }
    core.serviceDepartureObserverToken = service.addMainAccountDepartureObserver {
      [weak self] departedAccount in
      await self?.lockAccountChatImmediately(departedAccount)
    }
    memoryWarningObserver = MemoryWarningObserver(center: memoryWarningCenter) { [weak self] in
      await self?.handleMemoryWarning()
    }
  }

  /// Turns what the share extension left into drafts of `account`, the account active now.
  /// Nil without an inbox or while another import runs.
  public func importShares(into account: AccountRef, includeMessages: Bool = true) async
    -> ShareImportReport?
  {
    guard let shares = core.shares, !core.scope.importingShares else { return nil }
    core.scope.importingShares = true
    defer { core.scope.importingShares = false }
    return await shares.importPending(into: account, includeMessages: includeMessages)
  }
  /// Applies the retention of pages, media and reading history for the accounts on this device.
  /// Each cache skips a pass within a day of its last one.
  public func maintainCaches() async {
    await core.maintenance.run(accounts: Array(core.scope.accounts.values))
  }
  /// Flush approximate media recency and pending layout ratios on background entry; errors also
  /// emit a controlled event.
  func flushMediaAccesses() async -> Bool {
    await core.mediaLayouts.flush()
    do {
      try await core.media.flushAccesses()
      return true
    } catch { return false }
  }
  private func applyPendingChatLocks(_ snapshot: SessionSnapshot) async {
    for (accountID, epoch) in snapshot.chatLockEpochs
    where epoch > (core.scope.processedChatLockEpochs[accountID] ?? 0) {
      core.scope.processedChatLockEpochs[accountID] = epoch
      for scope in sessions.scopes.values where scope.owner?.id == accountID {
        scope.reading.chat.lockAccountMemory()
      }
      await core.chatCoordinator.lockMemory(account: accountID)
    }
  }

  public func synchronize(_ snapshot: SessionSnapshot) async {
    await applyPendingChatLocks(snapshot)
    guard snapshot.revision >= core.scope.revision else { return }
    if snapshot.revision == core.scope.completedRevision, core.scope.failedSteps.isEmpty,
      core.scope.swept, core.scope.inFlightSync == nil
    {
      return
    }
    if snapshot.revision > core.scope.revision {
      core.scope.revision = snapshot.revision
    }
    if let running = core.scope.inFlightSync {
      if core.scope.pendingSnapshot.map({ snapshot.revision >= $0.revision }) ?? true {
        core.scope.pendingSnapshot = snapshot
      }
      await withTaskCancellationHandler {
        await running.value
      } onCancel: {
        running.cancel()
      }
      return
    }
    core.scope.pendingSnapshot = snapshot
    let task = Task { @MainActor in
      while let next = core.scope.pendingSnapshot {
        core.scope.pendingSnapshot = nil
        await applyPendingChatLocks(next)
        guard !Task.isCancelled else { return }
        if next.revision < core.scope.revision { continue }
        if next.revision == core.scope.completedRevision, core.scope.failedSteps.isEmpty,
          core.scope.swept
        {
          continue
        }
        await performSynchronize(next)
      }
    }
    core.scope.inFlightSync = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
    core.scope.inFlightSync = nil
  }

  private func performSynchronize(_ snapshot: SessionSnapshot) async {
    guard snapshot.revision >= core.scope.revision else { return }
    let isRetrySameRevision =
      core.scope.completedRevision == snapshot.revision && !core.scope.failedSteps.isEmpty
    core.scope.revision = snapshot.revision
    var nextFailedSteps: Set<String> = []

    func shouldRun(_ step: String) -> Bool {
      !isRetrySameRevision || core.scope.failedSteps.contains(step)
    }

    func recordStep(_ step: String, _ event: DiagnosticEvent, operation: () async throws -> Void)
      async -> Bool
    {
      guard shouldRun(step) else { return true }
      let ok = await observe(event, operation: operation)
      if !ok { nextFailedSteps.insert(step) }
      return ok
    }

    await core.requestAssembly.synchronize(snapshot)
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    let previous = core.scope.accounts
    let next = Dictionary(uniqueKeysWithValues: snapshot.accounts.map { ($0.id, $0.reference) })
    let newlyRemovedFromStream = snapshot.confirmedRemovals.filter { id, rev in
      rev > (core.scope.processedRemovals[id] ?? 0)
    }
    let safeToSweepComplements = core.service.unidentifiedRecordCount == 0
    // A window opening or closing, a routine switch or a credential rotation leaves the account
    // set alone; only the selection and visibility work needs to run for it.
    let accountSetUnchanged =
      !isRetrySameRevision && core.scope.maintainedAccounts == next
      && newlyRemovedFromStream.isEmpty && core.scope.failedSteps.isEmpty
      && (core.scope.swept || !safeToSweepComplements)
    if accountSetUnchanged {
      guard await applySelection(snapshot) else { return }
      core.scope.completedRevision = snapshot.revision
      return
    }
    core.scope.maintenancePasses &+= 1
    core.scope.maintainedAccounts = nil
    let owners = Set(snapshot.accounts.map(\.reference))
    let pollJournalAvailable = await recordStep(
      "pollVoteJournal", .pollVoteJournalSynchronizationFailed
    ) {
      try await core.pollVoteJournal.synchronize(owners)
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    await sharedActions.pollVoting.synchronize(owners, journalAvailable: pollJournalAvailable)
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    await sharedActions.interactions.synchronize(owners)
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }

    guard await applySelection(snapshot) else { return }

    core.scope.accounts = next
    sharedReading.communityUpdates.retain(Set(next.values))
    sharedReading.postDetailPreheat.retain(Set(next.values))
    sharedReading.articlePositions.retain(Set(next.values))
    sharedReading.mediaLayout.synchronize(Set(next.values))
    if core.usesIndependentChatPINStore {
      let retainedPINs = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
      await core.chatPINStore.retainAccounts(retainedPINs, previous: Set(previous.keys))
    }
    sharedActions.managementUpdates.retain(Set(next.values))

    // Each retention and journal synchronization step runs independently with its own
    // diagnostic event so a failure in one never blocks or mislabels subsequent steps.
    if safeToSweepComplements {
      let retainedNow = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
      _ = await recordStep("historyRetention", .historyRetentionFailed) {
        try await sharedReading.history.retainAccounts(retainedNow)
      }
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
      let retainedCustom = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
      _ = await recordStep("customTimelineRetention", .customTimelineRetentionFailed) {
        try await core.customTimelineSources.retainAccounts(retainedCustom)
      }
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    }
    _ = await recordStep("listCreationJournal", .listCreationJournalSynchronizationFailed) {
      try await core.listCreationJournal.synchronize(Set(next.values))
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    _ = await recordStep("listDeletionJournal", .listDeletionJournalSynchronizationFailed) {
      try await core.listDeletionJournal.synchronize(Set(next.values))
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    _ = await recordStep("listBannerJournal", .listBannerJournalSynchronizationFailed) {
      try core.listBannerJournal.synchronize(Set(next.values))
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    _ = await recordStep("mutedKeywordJournal", .mutedKeywordJournalSynchronizationFailed) {
      try core.mutedKeywordJournal.synchronize(Set(next.values))
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    _ = await recordStep("profileEditJournal", .profileEditJournalSynchronizationFailed) {
      try await core.profileEditJournal.synchronize(Set(next.values))
    }
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    _ = await recordStep("chatOutboxJournal", .chatOutboxJournalSynchronizationFailed) {
      try await core.chatCoordinator.synchronize(Set(next.values))
    }
    // A sheet closing does not stop work. A replaced session or removed account does stop
    // pre-publication work; an already-issued create keeps its original, isolated outcome.
    guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
    if let existing = cachedPublishing {
      existing.retainUnsent(Set(next.values))
      await existing.coordinator.cancelSuperseded(keeping: Set(next.values))
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
      await existing.threads.stopSuperseded(keeping: Set(next.values))
    }
    for account in next.values {
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
      await sharedReading.reader.synchronizeAccount(account)
      await core.media.synchronizeAccount(account)
      await core.mediaLayouts.synchronizeAccount(account)
      await sharedReading.mediaLayout.warm(account: account.id)
      await sharedReading.audioSpaces.synchronizeAccount(account)
      await core.seen.synchronizeAccount(account)
      await core.history.synchronize(account)
      await sharedSettings.preferences.synchronize(account)
      await core.draftStore.synchronize(account)
      await sharedReading.searchHistory.synchronize(account)
    }
    await sharedReading.mediaLayout.warm(account: nil)
    var purgeIDs = Set(previous.keys.filter { next[$0] == nil })
    purgeIDs.formUnion(newlyRemovedFromStream.keys)
    for id in purgeIDs {
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
      if let reloggedOwner = next[id] {
        // Account was removed and ALREADY re-logged in before this snapshot arrived.
        // `AccountService.remove` synchronously wiped the old account's disk partition prior to
        // re-login, and `synchronizeAccount(reloggedOwner)` invalidates pre-removal in-memory
        // store/LRU/overlay/viewport state via `removalEpoch`. Never delete the new session's
        // freshly written disk snapshots or store state on a late removal notification.
        await core.store.synchronizeAccount(reloggedOwner)
        await core.cache.synchronizeAccount(reloggedOwner)
        if let rev = newlyRemovedFromStream[id] {
          core.scope.processedRemovals[id] = rev
        }
        continue
      }
      if core.service.credentialAuthority.hasActiveAccount(id) {
        // Stale removal snapshot delivered AFTER `id` has already re-logged in on `AccountService`.
        // Do NOT delete the re-logged-in session's newly written disk snapshots or live state.
        if let rev = newlyRemovedFromStream[id] {
          core.scope.processedRemovals[id] = rev
        }
        continue
      }
      await core.webClient.discard(id)
      if core.service.credentialAuthority.hasActiveAccount(id) {
        if let rev = newlyRemovedFromStream[id] { core.scope.processedRemovals[id] = rev }
        continue
      }
      await core.transactions.discard(id)
      if core.service.credentialAuthority.hasActiveAccount(id) {
        if let rev = newlyRemovedFromStream[id] { core.scope.processedRemovals[id] = rev }
        continue
      }
      await core.store.removeAccountIfNotActive(id)
      if core.service.credentialAuthority.hasActiveAccount(id) {
        if let rev = newlyRemovedFromStream[id] { core.scope.processedRemovals[id] = rev }
        continue
      }
      await sharedReading.images.clearMemory(scope: .account(id))
      let clearedPage = await recordStep("pageClear:\(id.userID)", .pageRetentionFailed) {
        try await core.cache.clearIfNotActive(account: id)
      }
      let clearedLayouts = await recordStep("mediaLayoutClear:\(id.userID)", .mediaRetentionFailed)
      {
        try await core.mediaLayouts.clearIfNotActive(account: id)
      }
      if clearedPage && clearedLayouts,
        let rev = newlyRemovedFromStream[id]
      {
        core.scope.processedRemovals[id] = rev
      }
    }
    // Sweep rebuildable caches whenever accounts changed and no unidentifiable corrupt registry
    // record exists. Drafts and local attachments are NEVER complement-swept here: they are
    // authoritatively removed by AccountService.cleanupRemoval / PersistenceActor.completeRemoval.
    let accountsChanged = previous != next
    if safeToSweepComplements && (!core.scope.swept || accountsChanged || !nextFailedSteps.isEmpty)
    {
      if !core.scope.swept || accountsChanged {
        // A newer snapshot must retry if this pass loses ownership while a cache is suspended.
        core.scope.swept = false
        let pages = await recordStep("pageRetention", .pageRetentionFailed) {
          let known = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
          try await sharedReading.reader.retainAccounts(known)
        }
        guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
        let media = await recordStep("mediaRetention", .mediaRetentionFailed) {
          let known = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
          try await core.media.retainAccounts(known)
        }
        guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
        let mediaLayouts = await recordStep("mediaLayoutRetention", .mediaRetentionFailed) {
          let known = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
          try await core.mediaLayouts.retainAccounts(known)
        }
        await sharedReading.audioSpaces.retainAccounts(
          Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs()))
        guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
        let translations = await recordStep("translationRetention", .mediaRetentionFailed) {
          let known = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
          try await core.translationCache.retainAccounts(known)
          let pending = Set((try await core.persistence.pendingRemovals()).map(\.account))
          try RoostCacheDatabase.retainAccounts(
            root: core.root, retainedAccounts: known, pendingRemovalAccounts: pending)
        }
        guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
        let seen = await recordStep("seenRetention", .seenRetentionFailed) {
          let known = Set(next.keys).union(core.service.credentialAuthority.activeAccountIDs())
          try await core.seen.retainAccounts(known)
          if let dbDir = core.persistence.databaseFileURL?.deletingLastPathComponent() {
            let pending = Set((try await core.persistence.pendingRemovals()).map(\.account))
            try RoostReadingDatabase.retainAccounts(
              root: dbDir, retainedAccounts: known, pendingRemovalAccounts: pending)
          }
        }
        guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return }
        core.scope.swept = pages && media && mediaLayouts && translations && seen
      }
    }
    core.scope.failedSteps = nextFailedSteps
    core.scope.completedRevision = snapshot.revision
    core.scope.maintainedAccounts = next
  }

  /// Publishes the selected account, locks the departing account's chat and refreshes visible
  /// scopes. Returns false when a newer snapshot or cancellation superseded this pass.
  private func applySelection(_ snapshot: SessionSnapshot) async -> Bool {
    let previousActive = activeScope?.owner
    let active = snapshot.accounts.first { $0.id == snapshot.activeAccount }?.reference
    sharedSettings.preferences.select(active)
    sessions.synchronize(snapshot)
    activeScope = sessions.activeScope
    if let previousActive, previousActive != active {
      sessions.scope(ifPresentFor: previousActive)?.reading.chat.lockAccountMemory()
      await core.chatCoordinator.lockMemory(account: previousActive.id)
      guard core.scope.revision == snapshot.revision, !Task.isCancelled else { return false }
    }

    // Refresh sensitive media settings asynchronously for visible scopes without blocking
    // startup readiness or synchronization maintenance steps on live network reads.
    let visibleScopes = snapshot.accounts.compactMap { account -> AccountScope? in
      guard account.status == .ready, snapshot.isAccountVisible(account.id) else { return nil }
      return sessions.scope(ifPresentFor: account.reference)
    }
    sensitiveMediaSyncTask?.cancel()
    if !visibleScopes.isEmpty {
      sensitiveMediaSyncTask = Task { @MainActor in
        for accountScope in visibleScopes {
          guard !Task.isCancelled else { return }
          await accountScope.settings.sensitiveMedia.loadIfNeeded()
        }
      }
    } else {
      sensitiveMediaSyncTask = nil
    }
    return true
  }

  private func observe(
    _ event: DiagnosticEvent, operation: () async throws -> Void
  ) async -> Bool {
    do {
      try await operation()
      return true
    } catch {
      Diagnostics(category: .persistence).record(event, cause: RequestFailure.category(for: error))
      return false
    }
  }
}

#if DEBUG
  extension ReadingEnvironment {
    public func unsentJournalForDebugProbe() -> UnsentPublicationStore {
      UnsentPublicationStore(persistence: core.persistence)
    }
  }
#endif

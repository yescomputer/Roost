public import Foundation
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import Synchronization

public struct TimelineCachePolicy: Sendable {
  public let readFreshness: TimeInterval
  public let retention: TimeInterval
  public let cleanupInterval: TimeInterval
  public let byteCapacity: Int
  public let maximumEntryBytes: Int
  public let memoryEntries: Int
  /// Encoded-byte accounting bounds the resident page set; this is not a decoded RSS limit.
  public let memoryBytes: Int
  /// Product cache policy, independent of any remote response TTL or seen window.
  public static let standard = TimelineCachePolicy(
    readFreshness: 300, retention: 60 * 86_400, cleanupInterval: 86_400,
    byteCapacity: 64 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 8)
  public init(
    readFreshness: TimeInterval, retention: TimeInterval, cleanupInterval: TimeInterval,
    byteCapacity: Int, maximumEntryBytes: Int, memoryEntries: Int,
    memoryBytes: Int = 16 * 1_024 * 1_024
  ) {
    self.readFreshness = readFreshness
    self.retention = retention
    self.cleanupInterval = cleanupInterval
    self.byteCapacity = byteCapacity
    self.maximumEntryBytes = maximumEntryBytes
    self.memoryEntries = memoryEntries
    self.memoryBytes = memoryBytes
  }
  func validate() throws {
    guard [readFreshness, retention, cleanupInterval].allSatisfy({ $0.isFinite && $0 >= 0 }),
      byteCapacity >= 0, maximumEntryBytes > 0, maximumEntryBytes < Int.max, memoryEntries >= 0,
      memoryBytes >= 0
    else { throw TimelineCacheError.invalidPolicy }
  }
}

public enum TimelineCacheError: Error, Sendable {
  case invalidPolicy, wrongOwner, superseded, oversized, unsafePath, rootAlreadyOpen
}
public enum CacheFreshness: Sendable, Equatable { case fresh, stale }
public enum CacheMiss: Sendable, Equatable {
  case absent, unreadable, corrupt, incompatible, oversized
}
public enum TimelineCacheRead: Sendable {
  case hit(TimelineArchive, CacheFreshness)
  case miss(CacheMiss)
}
public struct TimelineCacheWrite: Sendable {
  public let owner: AccountRef
  public let query: QueryIdentity
  let id: UUID
}
public struct CacheCleanup: Sendable, Equatable {
  public let removedFiles: Int
  public let remainingBytes: Int
  public let skipped: Bool
}

/// Owns only `root/roost-timelines-v1`, partitioned per account under Caches (excluded from backup).
/// Page bodies and sidecar viewports are disposable caches written atomically without forced fsync;
/// confirmed facts (deletions, interactions, profile/list updates) live in account overlays and
/// checksummed, synced append journals so reads immediately apply confirmed removals. A corrupt
/// journal or a missing baseline resets that account's partition, so stale snapshots are never
/// served and later reads recover. Disk eviction is oldest-write by byte capacity; in-memory
/// caching is bounded LRU by entry count and encoded bytes.
///
/// Support contract:
/// - At most one active `TimelineFileCache` per cache root directory may exist in a process at a
///   time; opening a second live instance on the same root throws `TimelineCacheError.rootAlreadyOpen`.
///   Call `close()` (or allow the prior instance to deallocate) before reopening the same root.
/// - Production assembly always injects a shared `CredentialRevisionAuthority`.
/// - No compatibility readers are retained for unpublished intermediate disk formats.
public actor TimelineFileCache: RepostRemovalSaving, PostDeletionSaving, PostInteractionSaving {
  struct Header: Decodable { let formatVersion: Int }
  struct Envelope: Codable, Sendable {
    let formatVersion: Int
    let storedAt: Date
    let archive: TimelineArchive
    var overlayRevision: UInt64? = nil
  }
  /// Pages in any other format are misses and age out. Bump it whenever the archive's shape or
  /// the normalizer's output changes, so old pages are reread instead of reused.
  /// 9 adds sensitive and per-media download restrictions. Earlier pages cannot establish
  /// the new permissions; old cached pages are disposable and require a fresh read.
  /// 10 removes promoted/opaque discovery rows and adds server discovery descriptors.
  static let formatVersion = 10
  private static let activeRoots = Mutex<[String: UUID]>([:])

  private static func claimActiveRoot(for directory: URL) throws -> (key: String, token: UUID) {
    let key = directory.standardizedFileURL.resolvingSymlinksInPath().path
    let token = UUID()
    let claimed = activeRoots.withLock { roots -> Bool in
      if roots[key] != nil { return false }
      roots[key] = token
      return true
    }
    guard claimed else { throw TimelineCacheError.rootAlreadyOpen }
    return (key, token)
  }

  private static func releaseActiveRoot(key: String, token: UUID) {
    activeRoots.withLock { roots in
      if roots[key] == token {
        roots.removeValue(forKey: key)
      }
    }
  }
  private final class LocalAccountPublishLock: Sendable {
    let mutex = Mutex<Void>(())
  }
  private struct LocalPublishLockKey: Hashable, Sendable {
    let directoryPath: String
    let partitionDigest: String
  }
  private static let localPublishLocks = Mutex<[LocalPublishLockKey: LocalAccountPublishLock]>([:])

  /// Process-wide per-(directory, partitionDigest) publish lock used when a standalone
  /// `TimelineFileCache` or `ConfirmedFactsStore` does not have a shared
  /// `CredentialRevisionAuthority`, linearizing compare-and-replace across independent cache
  /// instances sharing the same directory on disk (including corrupt-file cleanup where the file
  /// cannot be decoded to an `AccountID`).
  static func withLocalPartitionPublishLock<Value>(
    directory: URL, partitionDigest: String, _ operation: () throws -> Value
  ) throws -> Value {
    let key = LocalPublishLockKey(
      directoryPath: directory.standardizedFileURL.path, partitionDigest: partitionDigest)
    let lock: LocalAccountPublishLock = localPublishLocks.withLock { locks in
      if let existing = locks[key] { return existing }
      let created = LocalAccountPublishLock()
      locks[key] = created
      return created
    }
    return try lock.mutex.withLock { _ in try operation() }
  }

  func withLocalPartitionPublishLock<Value>(
    partitionDigest: String, _ operation: () throws -> Value
  ) throws -> Value {
    try Self.withLocalPartitionPublishLock(
      directory: directory, partitionDigest: partitionDigest, operation)
  }

  func withLocalPublishLock<Value>(account: AccountID, _ operation: () throws -> Value) throws
    -> Value
  {
    try Self.withLocalPartitionPublishLock(
      directory: directory, partitionDigest: try digest(account), operation)
  }

  /// Runs a synchronous disk publish for `owner` under its partition publish lock, mapping a
  /// superseded session to `TimelineCacheError.superseded`.
  func withPublishLock<Value>(owner: AccountRef, _ publish: () throws -> Value) throws -> Value {
    if let authority = credentialAuthority {
      do {
        return try authority.withAuthorizedSessionPublish(account: owner, publish)
      } catch OwnershipError.superseded {
        throw TimelineCacheError.superseded
      }
    } else {
      return try withLocalPublishLock(account: owner.id, publish)
    }
  }

  private let activeRootKey: String
  private let activeRootToken: UUID
  var isClosed = false
  let directory: URL
  public let policy: TimelineCachePolicy
  let writer: AtomicCacheFile
  private let diagnostics: Diagnostics
  let credentialAuthority: CredentialRevisionAuthority?
  var generations: [AccountID: UInt64] = [:]
  private var observedRemovalEpochs: [AccountID: UInt64] = [:]
  private var credentialRevisions: [AccountID: UInt64] = [:]
  private var writes: [QueryIdentity: UUID] = [:]
  private struct EntityWriteRegistration: Sendable {
    let account: AccountID
    let query: QueryIdentity
    let targetUser: UserIdentity?
    let baselineOverlayRevision: UInt64
  }
  private var entityWrites: [UUID: EntityWriteRegistration] = [:]
  private var relationshipFieldOrders: [AccountID: [UserIdentity: [RelationshipField: UInt64]]] =
    [:]
  private var confirmedRelationshipRevisions:
    [AccountID: [UserIdentity: [RelationshipField: UInt64]]] = [:]
  private var profileArchiveOrders: [AccountID: [QueryIdentity: UInt64]] = [:]
  struct LatestViewport: Equatable, Sendable { let anchor: ViewportAnchor? }
  var latestViewports: [QueryIdentity: LatestViewport] = [:]
  private typealias PageReadFlights = CoalescedReadFlights<
    QueryIdentity, SnapshotFileStamp, PageRead
  >
  private typealias OverlayLoadFlights = CoalescedReadFlights<
    AccountID, ConfirmedFactsStore.DiskStamps, ConfirmedFactsStore.PreparedColdOverlayLoad
  >
  private var pageReads = PageReadFlights()
  @TaskLocal static var pageReadTaskDidFinish: (@Sendable (QueryIdentity) -> Void)?
  var activePageReadCountForTesting: Int { pageReads.count }
  private var pageWriteEpochs: [AccountID: UInt64] = [:]
  enum OverlayLoadStep: Sendable {
    case afterLoad(AccountID)
    case joinedLoad(AccountID)
  }
  @TaskLocal static var overlayLoadStep: (@Sendable (OverlayLoadStep) async -> Void)?
  private var overlayLoads = OverlayLoadFlights()
  var memory: LRUCache<QueryIdentity, Envelope>
  /// Recently inserted queries that may still be resident in `memory` (a bounded hint, oldest
  /// first), so lookups can scan resident pages before the disk.
  var memoryQueries: [QueryIdentity] = []
  var lastCleanup: Date?
  var cleanupState = CleanupState()
  var confirmedFacts: ConfirmedFactsStore
  let names = TimelineCacheNames()
  struct MentionIndex {
    let overlayRevision: UInt64
    let builtAt: Date
    let users: [UserIdentity: (ValidatedMentionUser, Date)]
  }
  /// Recent saved users per account, rebuilt after a page write, clear or overlay change.
  var mentionIndexes: [AccountID: MentionIndex] = [:]
  /// Bounded per-snapshot lookup summaries, invalidated by live on-disk file identity.
  var lookupIndex = TimelineLookupIndex()

  public init(
    root: URL, policy: TimelineCachePolicy = .standard,
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) throws {
    try policy.validate()
    let dir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    let claim = try Self.claimActiveRoot(for: dir)
    activeRootKey = claim.key
    activeRootToken = claim.token
    directory = dir
    self.policy = policy
    writer = AtomicCacheFile()
    diagnostics = Diagnostics(category: .persistence)
    self.credentialAuthority = credentialAuthority
    memory = LRUCache(capacity: policy.memoryEntries, maximumCost: policy.memoryBytes)
    confirmedFacts = ConfirmedFactsStore(
      directory: directory, writer: writer, diagnostics: diagnostics,
      credentialAuthority: credentialAuthority, names: names)
  }
  init(
    root: URL, policy: TimelineCachePolicy, writer: AtomicCacheFile,
    diagnostics: Diagnostics = Diagnostics(category: .persistence),
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) throws {
    try policy.validate()
    let dir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    let claim = try Self.claimActiveRoot(for: dir)
    activeRootKey = claim.key
    activeRootToken = claim.token
    directory = dir
    self.policy = policy
    self.writer = writer
    self.diagnostics = diagnostics
    self.credentialAuthority = credentialAuthority
    memory = LRUCache(capacity: policy.memoryEntries, maximumCost: policy.memoryBytes)
    confirmedFacts = ConfirmedFactsStore(
      directory: directory, writer: writer, diagnostics: diagnostics,
      credentialAuthority: credentialAuthority, names: names)
  }

  deinit {
    Self.releaseActiveRoot(key: activeRootKey, token: activeRootToken)
  }

  /// Releases this instance's process-wide claim on its cache root so a subsequent cold restart
  /// instance may open the same directory. Subsequent operations on a closed instance throw
  /// `TimelineCacheError.superseded`.
  public func close() {
    guard !isClosed else { return }
    isClosed = true
    cleanupState.markClosed()
    overlayLoads.invalidateAll()
    pageReads.invalidateAll()
    Self.releaseActiveRoot(key: activeRootKey, token: activeRootToken)
    memory.removeAll()
    memoryQueries.removeAll()
    mentionIndexes.removeAll()
    lookupIndex = TimelineLookupIndex()
    confirmedFacts.retainAccounts([])
    relationshipFieldOrders.removeAll()
    confirmedRelationshipRevisions.removeAll()
    profileArchiveOrders.removeAll()
    latestViewports.removeAll()
    pageWriteEpochs.removeAll()
    writes.removeAll()
    entityWrites.removeAll()
  }

  func invalidateRemovedInMemoryStateIfNeeded(for account: AccountID) {
    let currentEpoch = credentialAuthority?.removalEpoch(for: account) ?? 0
    guard currentEpoch > (observedRemovalEpochs[account] ?? 0) else { return }
    observedRemovalEpochs[account] = currentEpoch
    forgetAccount(account)
  }

  /// Drops every in-memory trace of `account` (pages, overlay, viewports, tickets, ordering).
  func forgetAccount(_ account: AccountID) {
    cleanupState.markAccountCleared(account)
    forgetPages(for: account) { $0.account == account }
    pageReads.invalidate { $0.account == account }
    pageWriteEpochs.removeValue(forKey: account)
    invalidateOverlayLoads(for: account)
    confirmedFacts.clear(account: account)
    for query in writes.keys where query.account == account { writes.removeValue(forKey: query) }
    entityWrites = entityWrites.filter { $0.value.account != account }
    credentialRevisions.removeValue(forKey: account)
    relationshipFieldOrders.removeValue(forKey: account)
    confirmedRelationshipRevisions.removeValue(forKey: account)
    profileArchiveOrders.removeValue(forKey: account)
    mentionIndexes.removeValue(forKey: account)
  }

  public func synchronizeAccount(_ owner: AccountRef) {
    invalidateRemovedInMemoryStateIfNeeded(for: owner.id)
    guard owner.sessionGeneration > (generations[owner.id] ?? 0) else { return }
    generations[owner.id] = owner.sessionGeneration
    credentialRevisions.removeValue(forKey: owner.id)
    relationshipFieldOrders.removeValue(forKey: owner.id)
    confirmedRelationshipRevisions.removeValue(forKey: owner.id)
    profileArchiveOrders.removeValue(forKey: owner.id)
    for query in writes.keys where query.account == owner.id { writes.removeValue(forKey: query) }
    entityWrites = entityWrites.filter { $0.value.account != owner.id }
  }
  public func validateOwner(_ owner: AccountRef) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    if let generation = generations[owner.id], generation > owner.sessionGeneration {
      throw TimelineCacheError.superseded
    }
    if let authority = credentialAuthority, !authority.isSessionCurrent(account: owner) {
      throw TimelineCacheError.superseded
    }
    synchronizeAccount(owner)
  }
  func validate(_ owner: AccountRef, query: QueryIdentity) throws {
    guard query.account == owner.id else { throw TimelineCacheError.wrongOwner }
    try validateOwner(owner)
  }
  public func prepareWrite(query: QueryIdentity, owner: AccountRef) throws -> TimelineCacheWrite {
    try validate(owner, query: query)
    let id = UUID()
    writes[query] = id
    return TimelineCacheWrite(owner: owner, query: query, id: id)
  }

  /// Prepares a slotless entity lookup write ticket bound to the current account session, target
  /// query/user, and overlay revision, invalidated immediately by `clear(account:)` or session
  /// advancement.
  public func prepareEntityWrite(query: QueryIdentity, owner: AccountRef) throws
    -> TimelineCacheWrite
  {
    try validate(owner, query: query)
    let id = UUID()
    let baseline = confirmedFacts.revision(for: owner.id)
    let targetUser: UserIdentity? =
      query.timeline == .userLookupID
      ? query.owner.map { UserIdentity(provider: owner.id.provider, userID: $0) }
      : nil
    entityWrites[id] = EntityWriteRegistration(
      account: owner.id, query: query, targetUser: targetUser, baselineOverlayRevision: baseline)
    return TimelineCacheWrite(owner: owner, query: query, id: id)
  }

  public func cancelEntityWrite(_ ticket: TimelineCacheWrite) {
    if let removed = entityWrites.removeValue(forKey: ticket.id) {
      pruneTrackedEntityMetadataIfNeeded(for: removed.account)
    }
  }

  /// Records a higher credential revision for `owner` so deliveries fetched under superseded
  /// revisions cannot commit to disk.
  public func recordCredentialRevision(_ revision: UInt64, for owner: AccountRef) {
    guard (generations[owner.id] ?? 0) == owner.sessionGeneration else { return }
    credentialRevisions[owner.id] = max(credentialRevisions[owner.id] ?? 0, revision)
  }

  package var activeEntityWriteCount: Int { entityWrites.count }
  private static let maximumTrackedEntityMetadata = 128

  package var trackedEntityMetadataCount: Int {
    relationshipFieldOrders.values.reduce(0) { $0 + $1.count }
      + confirmedRelationshipRevisions.values.reduce(0) { $0 + $1.count }
      + profileArchiveOrders.values.reduce(0) { $0 + $1.count }
  }

  /// Bounds per-account entity ordering metadata while NEVER evicting any user or query that
  /// still has an in-flight `entityWrites` ticket. Metadata stays strictly per-target and
  /// per-field so evicting unrelated users can never mask a valid cold-start or first-time update
  /// for another target.
  private func pruneTrackedEntityMetadataIfNeeded(for account: AccountID) {
    let limit = Self.maximumTrackedEntityMetadata
    var protectedUsers: Set<UserIdentity> = []
    var protectedQueries: Set<QueryIdentity> = []
    for reg in entityWrites.values where reg.account == account {
      protectedQueries.insert(reg.query)
      if let user = reg.targetUser { protectedUsers.insert(user) }
    }
    if var perUser = relationshipFieldOrders[account], perUser.count > limit {
      let candidates = perUser.filter { !protectedUsers.contains($0.key) }
      let dropCount = min(perUser.count - limit, candidates.count)
      if dropCount > 0 {
        let oldest = candidates.sorted {
          ($0.value.values.max() ?? 0) < ($1.value.values.max() ?? 0)
        }.prefix(dropCount)
        for (user, _) in oldest {
          perUser.removeValue(forKey: user)
        }
        relationshipFieldOrders[account] = perUser
      }
    }
    if var confirmed = confirmedRelationshipRevisions[account], confirmed.count > limit {
      let candidates = confirmed.filter { !protectedUsers.contains($0.key) }
      let dropCount = min(confirmed.count - limit, candidates.count)
      if dropCount > 0 {
        let oldest = candidates.sorted {
          ($0.value.values.max() ?? 0) < ($1.value.values.max() ?? 0)
        }.prefix(dropCount)
        for (user, _) in oldest {
          confirmed.removeValue(forKey: user)
        }
        confirmedRelationshipRevisions[account] = confirmed
      }
    }
    if var archives = profileArchiveOrders[account], archives.count > limit {
      let candidates = archives.filter { !protectedQueries.contains($0.key) }
      let dropCount = min(archives.count - limit, candidates.count)
      if dropCount > 0 {
        let oldest = candidates.sorted { $0.value < $1.value }.prefix(dropCount)
        for (query, _) in oldest {
          archives.removeValue(forKey: query)
        }
        profileArchiveOrders[account] = archives
      }
    }
  }

  private static let offActorReadMinimumBytes = 16 * 1_024
  private static let offActorWriteMinimumItems = 16
  private static let maxOffActorAttempts = 3

  private func pageStamp(_ path: URL) throws -> SnapshotFileStamp? {
    try rejectSymlink(directory)
    try rejectSymlink(path.deletingLastPathComponent())
    if let stamp = try SnapshotFileStamp.read(path) { return stamp }
    // A dangling link or a non-regular node is never a valid page.
    try rejectSymlink(path)
    if FileManager.default.fileExists(atPath: path.path) { throw TimelineCacheError.unsafePath }
    return nil
  }

  private func validateWrite(_ ticket: TimelineCacheWrite, query: QueryIdentity) throws {
    try Task.checkCancellation()
    try validate(ticket.owner, query: ticket.query)
    guard ticket.query == query else { throw TimelineCacheError.wrongOwner }
    guard writes[query] == ticket.id else { throw TimelineCacheError.superseded }
  }

  public func write(_ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date = Date())
    async throws
  {
    try await performWrite(archive, ticket: ticket, now: now, stepHook: nil)
  }

  func writeForTesting(
    _ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date = Date(),
    stepHook: (@Sendable (WriteStep) async -> Void)? = nil
  ) async throws {
    try await performWrite(archive, ticket: ticket, now: now, stepHook: stepHook)
  }

  private func performWrite(
    _ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date,
    stepHook: (@Sendable (WriteStep) async -> Void)?
  ) async throws {
    try await diagnostics.measureAsync(
      .cachePageWrite, failure: .cacheWriteFailed, stage: .cacheWrite,
      classify: classifyPersistenceFailure
    ) {
      try await self.executeWrite(
        archive, ticket: ticket, now: now, stepHook: stepHook)
    }
  }

  private func executeWrite(
    _ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date,
    stepHook: (@Sendable (WriteStep) async -> Void)?
  ) async throws {
    let account = ticket.owner.id
    let query = archive.query
    // Small operations and the last resort under persistent churn use the exact same
    // preparation and publication logic, with no suspension inside the actor.
    for attempt in 0...Self.maxOffActorAttempts {
      try validateWrite(ticket, query: query)
      try await ensureConfirmedFactsAsync(
        owner: ticket.owner, persistBase: false, abortOnInvalidation: true)
      try validateWrite(ticket, query: query)
      guard let overlay = confirmedFacts.overlay(for: account) else {
        throw TimelineCacheError.superseded
      }
      let path = try location(query)
      let stamp = try pageStamp(path)
      let input = PageWriteInput(
        archive: archive, cached: memory.value(for: query), path: path, stamp: stamp,
        overlay: overlay, latestViewport: latestViewports[query], now: now, policy: policy)
      let itemCount = archive.entries.count + archive.posts.count + archive.users.count
      let large =
        itemCount >= Self.offActorWriteMinimumItems
        || (stamp?.size ?? 0) >= Int64(Self.offActorReadMinimumBytes)
      let prepared: PreparedPageWrite
      if attempt < Self.maxOffActorAttempts && (large || stepHook != nil) {
        let observations = pageWriteEpochs[account]
        let version = confirmedFacts.diskVersion(for: account)
        prepared = try await input.prepareInBackground()
        await stepHook?(.afterPrepare(query))

        try validateWrite(ticket, query: query)
        let didReset = try await ensureConfirmedFactsAsync(
          owner: ticket.owner, persistBase: false, abortOnInvalidation: true)
        try validateWrite(ticket, query: query)
        guard !didReset,
          confirmedFacts.diskVersion(for: account) == version,
          confirmedFacts.revision(for: account) == overlay.revision,
          latestViewports[query] == input.latestViewport,
          try pageStamp(path) == stamp
        else { continue }
        if observations != pageWriteEpochs[account] {
          // Observed versions only change page contents when they arbitrate a confirmation.
          // Independent writes of other pages must not repeatedly encode each other.
          guard !confirmedFacts.needsObservationRetry(for: prepared.incoming) else { continue }
        }
      } else {
        prepared = try input.prepare()
      }

      try Task.checkCancellation()
      if let failure = prepared.coldReadFailure {
        diagnostics.record(.cacheReadFailed, cause: failure, stage: .cacheRead)
      }
      try ensureSafeDirectory(path.deletingLastPathComponent())
      try rejectSymlink(path)
      try ensureConfirmedFacts(owner: ticket.owner, persistBase: true, pollDisk: false)
      // Keep the pre-existing write order. A page can reference only a base that has
      // already been published, including any tombstones learned from this archive.
      confirmedFacts.observe(prepared.incoming, account: account)
      pageWriteEpochs[account, default: 0] &+= 1
      cleanupState.markOverlayMutated(account)
      try confirmedFacts.persistOverlay(owner: ticket.owner, durable: false)
      try writer.write(
        prepared.data, to: path, durable: false, stagingDirectory: directory,
        publishGate: { publish in try self.withPublishLock(owner: ticket.owner, publish) })
      remember(prepared.envelope, for: query, cost: prepared.data.count)
      mentionIndexes.removeValue(forKey: account)
      lookupIndex.invalidateScans(for: account)
      writes.removeValue(forKey: query)
      return
    }
  }

  /// Ensures `owner`'s confirmed-facts overlay is resident, offloading large initial cold disk
  /// loads to a bounded read-only `@concurrent` worker coalesced by `(account, diskStamps)` so
  /// already-loaded accounts do not wait behind another account's cold overlay decode. Small
  /// overlays and already-loaded accounts complete synchronously without suspending.
  @discardableResult
  func ensureConfirmedFactsAsync(
    owner: AccountRef,
    persistBase: Bool = true,
    credentialRevision: UInt64? = nil,
    pollDisk: Bool = true,
    abortOnInvalidation: Bool = false
  ) async throws -> Bool {
    let account = owner.id
    if confirmedFacts.overlay(for: account) != nil {
      return try ensureConfirmedFacts(
        owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
        pollDisk: pollDisk)
    }
    for _ in 0..<Self.maxOffActorAttempts {
      try Task.checkCancellation()
      guard !isClosed else { throw TimelineCacheError.superseded }
      invalidateRemovedInMemoryStateIfNeeded(for: account)
      if let generation = generations[account], generation > owner.sessionGeneration {
        throw TimelineCacheError.superseded
      }
      try confirmedFacts.ensureAuthorized(owner: owner, credentialRevision: credentialRevision)

      guard
        let request = try confirmedFacts.coldOverlayLoadRequest(
          for: account, forceOffActor: Self.overlayLoadStep != nil)
      else {
        return try ensureConfirmedFacts(
          owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
          pollDisk: pollDisk)
      }

      let initialGeneration = generations[account] ?? 0
      let initialRemovalEpoch = credentialAuthority?.removalEpoch(for: account) ?? 0
      let subscription = startOverlayLoad(request)
      defer { overlayLoads.leave(subscription) }
      let onJoined: (@Sendable () async -> Void)?
      if let stepHook = Self.overlayLoadStep {
        onJoined = { await stepHook(.joinedLoad(account)) }
      } else {
        onJoined = nil
      }
      let outcome = try await awaitFlight(subscription, onJoined: onJoined)
      guard !isClosed else { throw TimelineCacheError.superseded }
      invalidateRemovedInMemoryStateIfNeeded(for: account)
      guard (credentialAuthority?.removalEpoch(for: account) ?? 0) == initialRemovalEpoch,
        (generations[account] ?? 0) == initialGeneration
      else {
        throw TimelineCacheError.superseded
      }
      try confirmedFacts.ensureAuthorized(owner: owner, credentialRevision: credentialRevision)

      let prepared: ConfirmedFactsStore.PreparedColdOverlayLoad
      switch outcome {
      case .invalidated:
        if abortOnInvalidation { throw TimelineCacheError.superseded }
        continue
      case .failed(let error):
        if (try? confirmedFacts.currentDiskStamps(for: account)) != request.stamps {
          continue
        }
        throw error
      case .value(let value):
        prepared = value
      }

      switch try confirmedFacts.installPreparedColdOverlayLoad(
        prepared, request: request, owner: owner,
        credentialRevision: credentialRevision)
      {
      case .alreadyLoaded:
        return try ensureConfirmedFacts(
          owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
          pollDisk: pollDisk)
      case .staleDisk:
        continue
      case .installed(let reset):
        if reset {
          forgetPages(for: account) { $0.account == account }
          mentionIndexes.removeValue(forKey: account)
          cleanupState.markAccountCleared(account)
          invalidateOverlayLoads(for: account)
        }
        guard persistBase else { return reset }
        _ = try ensureConfirmedFacts(
          owner: owner, persistBase: true, credentialRevision: credentialRevision, pollDisk: false)
        return reset
      }
    }

    try Task.checkCancellation()
    guard !isClosed else { throw TimelineCacheError.superseded }
    invalidateRemovedInMemoryStateIfNeeded(for: account)
    if let generation = generations[account], generation > owner.sessionGeneration {
      throw TimelineCacheError.superseded
    }
    try confirmedFacts.ensureAuthorized(owner: owner, credentialRevision: credentialRevision)
    return try ensureConfirmedFacts(
      owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
      pollDisk: pollDisk)
  }

  private func awaitFlight<Key, Stamp, Value>(
    _ subscription: CoalescedReadFlights<Key, Stamp, Value>.Subscription,
    onJoined: (@Sendable () async -> Void)? = nil
  ) async throws -> CoalescedReadFlights<Key, Stamp, Value>.Outcome {
    if subscription.joined, let onJoined {
      await onJoined()
      try Task.checkCancellation()
    }
    if subscription.flight.result == nil {
      // Cancelling this caller ends only its stream. The last subscriber cancels the read.
      var iterator = subscription.stream.makeAsyncIterator()
      _ = await iterator.next()
    }
    try Task.checkCancellation()
    return subscription.flight.result ?? .invalidated
  }

  /// Only the disk version is shared. Each caller rechecks the session and authority after waiting.
  private func startOverlayLoad(
    _ request: ConfirmedFactsStore.ColdOverlayLoadRequest
  ) -> OverlayLoadFlights.Subscription {
    let account = request.account
    let subscription = overlayLoads.subscribe(for: account, stamp: request.stamps)
    guard !subscription.joined else { return subscription }
    let id = subscription.flight.id
    subscription.flight.task = Task { [weak self] in
      let outcome: OverlayLoadFlights.Outcome
      do {
        let prepared = try await ConfirmedFactsStore.prepareColdOverlayLoad(request) {
          await Self.overlayLoadStep?(.afterLoad(account))
        }
        outcome = .value(prepared)
      } catch {
        outcome = .failed(error)
      }
      await self?.finishOverlayLoad(for: account, id: id, outcome: outcome)
    }
    return subscription
  }

  private func finishOverlayLoad(
    for account: AccountID, id: UUID, outcome: OverlayLoadFlights.Outcome
  ) {
    overlayLoads.finish(for: account, id: id, outcome: outcome)
  }

  func invalidateOverlayLoads(for account: AccountID) {
    overlayLoads.invalidate(for: account)
  }

  private func invalidateOverlayLoads(retaining retained: Set<AccountID>) {
    overlayLoads.invalidate { !retained.contains($0) }
  }

  private func readOverlayAvailable(
    _ owner: AccountRef
  ) async throws -> Bool {
    do {
      return try await !ensureConfirmedFactsAsync(
        owner: owner, persistBase: false, pollDisk: false)
    } catch is CancellationError {
      throw CancellationError()
    } catch TimelineCacheError.superseded {
      throw TimelineCacheError.superseded
    } catch {
      diagnostics.record(
        .cacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheOverlay)
      return false
    }
  }

  private func startPageRead(
    path: URL, query: QueryIdentity, stamp: SnapshotFileStamp,
    stepHook: (@Sendable (ReadStep) async -> Void)?
  ) -> PageReadFlights.Subscription {
    let subscription = pageReads.subscribe(for: query, stamp: stamp)
    guard !subscription.joined else { return subscription }
    let id = subscription.flight.id
    let limit = policy.maximumEntryBytes
    let afterDecode: (@Sendable () async -> Void)?
    if let stepHook {
      afterDecode = { await stepHook(.afterDecode(query)) }
    } else {
      afterDecode = nil
    }
    subscription.flight.task = Task { [weak self] in
      let outcome: PageReadFlights.Outcome
      do {
        let decoded = try await Self.decodeLargePage(
          path, query: query, maximumEntryBytes: limit, afterDecode: afterDecode)
        outcome = .value(decoded)
      } catch {
        outcome = .failed(error)
      }
      await self?.finishPageRead(for: query, id: id, outcome: outcome)
    }
    return subscription
  }

  private func finishPageRead(
    for query: QueryIdentity, id: UUID, outcome: PageReadFlights.Outcome
  ) {
    pageReads.finish(for: query, id: id, outcome: outcome)
    Self.pageReadTaskDidFinish?(query)
  }

  /// Concurrent windows share only the file decode. Each waiter still revalidates the account,
  /// disk identity, current facts and viewport independently before returning anything.
  private func loadPage(
    path: URL, query: QueryIdentity, stamp: SnapshotFileStamp,
    stepHook: (@Sendable (ReadStep) async -> Void)?
  ) async throws -> PageRead? {
    try Task.checkCancellation()
    let subscription = startPageRead(path: path, query: query, stamp: stamp, stepHook: stepHook)
    defer { pageReads.leave(subscription) }
    let onJoined: (@Sendable () async -> Void)?
    if let stepHook {
      onJoined = { await stepHook(.joinedDecode(query)) }
    } else {
      onJoined = nil
    }
    switch try await awaitFlight(subscription, onJoined: onJoined) {
    case .value(let decoded):
      return decoded
    case .invalidated:
      return nil
    case .failed(let error):
      if error is CancellationError || isClosed || (try? pageStamp(path)) != stamp {
        return nil
      }
      throw error
    }
  }

  public func read(query: QueryIdentity, owner: AccountRef, now: Date = Date()) async throws
    -> TimelineCacheRead
  {
    try await performRead(query: query, owner: owner, now: now, stepHook: nil)
  }

  func readForTesting(
    query: QueryIdentity, owner: AccountRef, now: Date = Date(),
    stepHook: (@Sendable (ReadStep) async -> Void)? = nil
  ) async throws -> TimelineCacheRead {
    try await performRead(query: query, owner: owner, now: now, stepHook: stepHook)
  }

  private func performRead(
    query: QueryIdentity, owner: AccountRef, now: Date,
    stepHook: (@Sendable (ReadStep) async -> Void)?
  ) async throws -> TimelineCacheRead {
    for attempt in 0...Self.maxOffActorAttempts {
      try Task.checkCancellation()
      try validate(owner, query: query)
      guard try await readOverlayAvailable(owner) else {
        return .miss(.unreadable)
      }
      if let cached = memory.value(for: query) {
        return try deletionAwareHit(cached, now: now)
      }
      let path = try location(query)
      let decoded: PageRead
      do {
        guard let stamp = try pageStamp(path) else { return .miss(.absent) }
        if stamp.size > Int64(policy.maximumEntryBytes) {
          let handle = try FileHandle(forReadingFrom: path)
          defer { try? handle.close() }
          _ = try handle.read(upToCount: 1)
          return .miss(.oversized)
        }
        if attempt < Self.maxOffActorAttempts,
          stepHook != nil || stamp.size >= Int64(Self.offActorReadMinimumBytes)
        {
          let epoch = credentialAuthority?.removalEpoch(for: owner.id)
          let loaded = try await loadPage(
            path: path, query: query, stamp: stamp, stepHook: stepHook)
          try Task.checkCancellation()
          try validate(owner, query: query)
          guard credentialAuthority?.removalEpoch(for: owner.id) == epoch else {
            throw TimelineCacheError.superseded
          }
          guard let loaded else { continue }
          guard try await readOverlayAvailable(owner) else { return .miss(.unreadable) }
          if let cached = memory.value(for: query) {
            return try deletionAwareHit(cached, now: now)
          }
          guard try pageStamp(path) == stamp else { continue }
          if case .decoded(_, _, let viewportStamp) = loaded,
            latestViewports[query] == nil,
            (try? SnapshotFileStamp.read(TimelineViewportFile.location(path))) != viewportStamp
          {
            continue
          }
          decoded = loaded
        } else {
          decoded = try Self.decodePage(
            path, query: query, maximumEntryBytes: policy.maximumEntryBytes, includeViewport: true)
        }
      } catch is CancellationError {
        throw CancellationError()
      } catch TimelineCacheError.superseded {
        throw TimelineCacheError.superseded
      } catch {
        diagnostics.record(
          .cacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheRead)
        return .miss(.unreadable)
      }
      switch decoded {
      case .unreadable(let cause):
        diagnostics.record(.cacheReadFailed, cause: cause, stage: .cacheRead)
        return .miss(.unreadable)
      case .miss(let reason): return .miss(reason)
      case .decoded(let envelope, let cost, _):
        let hit = try deletionAwareHit(envelope, now: now)
        if case .hit = hit { remember(envelope, for: query, cost: cost) }
        return hit
      }
    }
    return .miss(.absent)
  }

  private func deletionAwareHit(_ envelope: Envelope, now: Date) throws -> TimelineCacheRead {
    let account = envelope.archive.query.account
    guard
      let archive = try confirmedFacts.apply(
        envelope.archive, account: account, pageRevision: envelope.overlayRevision ?? 0)
    else { return .miss(.absent) }
    let positioned =
      latestViewports[archive.query].map { archive.replacingViewport($0.anchor) }
      ?? archive
    return hit(
      Envelope(
        formatVersion: envelope.formatVersion, storedAt: envelope.storedAt, archive: positioned),
      now: now)
  }
  private func hit(_ envelope: Envelope, now: Date) -> TimelineCacheRead {
    let age = envelope.archive.fetchedAt.map { now.timeIntervalSince($0) }
    let fresh = age.map { $0 >= 0 && $0 <= policy.readFreshness } ?? false
    let bounded = envelope.archive.boundedWindow()
    return .hit(bounded, fresh && bounded.fetchedAt != nil ? .fresh : .stale)
  }

  private enum ViewportSidecarStatus: Sendable {
    case current, snapshotChanged, needsWrite
  }

  public func updateViewport(_ anchor: ViewportAnchor?, query: QueryIdentity, owner: AccountRef)
    throws
  {
    try Task.checkCancellation()
    try validate(owner, query: query)
    let path = try location(query)
    try rejectSymlink(directory)
    try rejectSymlink(path.deletingLastPathComponent())
    try rejectSymlink(path)
    guard FileManager.default.fileExists(atPath: path.path) else {
      latestViewports[query] = LatestViewport(anchor: anchor)
      return
    }
    let content = try TimelineViewportFile.ContentIdentity(
      path, maximumBytes: policy.maximumEntryBytes)
    let sidecar = TimelineViewportFile(
      formatVersion: TimelineViewportFile.currentFormat, query: query, content: content,
      anchor: anchor)
    let data = try JSONEncoder().encode(sidecar)
    guard data.count <= TimelineViewportFile.maximumBytes else {
      throw TimelineCacheError.oversized
    }
    let position = TimelineViewportFile.location(path)
    try rejectSymlink(position)
    let maxBytes = policy.maximumEntryBytes
    let status: ViewportSidecarStatus = try withPublishLock(owner: owner) {
      guard FileManager.default.fileExists(atPath: path.path),
        (try? TimelineViewportFile.ContentIdentity(path, maximumBytes: maxBytes)) == content
      else { return .snapshotChanged }
      let freshPosition = URL(fileURLWithPath: position.path)
      try self.rejectSymlink(freshPosition)
      return self.sidecarMatches(freshPosition, expected: sidecar, encoded: data)
        ? .current : .needsWrite
    }
    switch status {
    case .current:
      latestViewports[query] = LatestViewport(anchor: anchor)
      return
    case .snapshotChanged:
      return
    case .needsWrite:
      break
    }
    try Task.checkCancellation()
    let beforeStage: (() throws -> Void)? = credentialAuthority.map { authority in
      {
        guard authority.isSessionCurrent(account: owner) else {
          throw TimelineCacheError.superseded
        }
      }
    }
    let publishedSidecar = Mutex(false)
    try writer.write(
      data, to: position, durable: false, createDirectoryIfMissing: false,
      beforeStage: beforeStage,
      publishGate: { publish in
        try self.withPublishLock(owner: owner) {
          guard FileManager.default.fileExists(atPath: path.path),
            (try? TimelineViewportFile.ContentIdentity(path, maximumBytes: maxBytes)) == content
          else { return }
          try self.rejectSymlink(URL(fileURLWithPath: position.path))
          try publish()
          publishedSidecar.withLock { $0 = true }
        }
      })
    if publishedSidecar.withLock({ $0 }) {
      latestViewports[query] = LatestViewport(anchor: anchor)
    }
    // Viewport changes do not supersede a pending content write, which adopts the latest anchor.
  }

  private func sidecarMatches(
    _ position: URL, expected: TimelineViewportFile, encoded: Data
  ) -> Bool {
    guard FileManager.default.fileExists(atPath: position.path) else { return false }
    guard
      let values = try? position.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
      values.isSymbolicLink != true,
      values.isRegularFile == true
    else { return false }
    guard
      let existing = try? boundedRead(position, maximumBytes: TimelineViewportFile.maximumBytes),
      existing.count <= TimelineViewportFile.maximumBytes
    else { return false }
    if existing == encoded { return true }
    guard let decoded = try? JSONDecoder().decode(TimelineViewportFile.self, from: existing) else {
      return false
    }
    return decoded.formatVersion == expected.formatVersion
      && decoded.query == expected.query
      && decoded.content == expected.content
      && decoded.anchor == expected.anchor
  }

  static func viewportAware(
    _ archive: TimelineArchive, snapshotIdentity: TimelineViewportFile.ContentIdentity,
    viewportData: Data?
  ) -> TimelineArchive {
    guard let data = viewportData, data.count <= TimelineViewportFile.maximumBytes else {
      return archive
    }
    do {
      let value = try JSONDecoder().decode(TimelineViewportFile.self, from: data)
      guard value.formatVersion == TimelineViewportFile.currentFormat, value.query == archive.query,
        value.content == snapshotIdentity
      else { return archive }
      return archive.replacingViewport(value.anchor)
    } catch { return archive }
  }

  func removeViewport(for snapshot: URL) throws {
    let path = TimelineViewportFile.location(snapshot)
    try rejectSymlink(path)
    if FileManager.default.fileExists(atPath: path.path) {
      do {
        try FileManager.default.removeItem(at: path)
      } catch CocoaError.fileNoSuchFile {}
    }
  }

  func viewportBytes(for snapshot: URL) throws -> Int {
    let path = TimelineViewportFile.location(snapshot)
    try rejectSymlink(path)
    guard FileManager.default.fileExists(atPath: path.path) else { return 0 }
    let value = try path.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard value.isRegularFile == true else { throw TimelineCacheError.unsafePath }
    return value.fileSize ?? 0
  }

  /// Disk space taken by saved pages of every account.
  public func storedBytes() throws -> Int {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try rejectSymlink(directory)
    return try RoostPersistence.storedBytes(under: directory)
  }
  /// Confirmations change one compact account overlay; they never decode unrelated pages.
  public func saveOwnProfile(_ value: UserRecord, owner: AccountRef) throws {
    try validateOwner(owner)
    guard value.id == UserIdentity(provider: owner.id.provider, userID: owner.id.userID) else {
      throw TimelineCacheError.wrongOwner
    }
    try changeOverlay(owner: owner) { _ in .ownProfile(value) }
  }

  public func saveRelationship(_ value: UserRelationship, owner: AccountRef) throws {
    try validateOwner(owner)
    guard value.account == owner.id else { throw TimelineCacheError.wrongOwner }
    try changeOverlay(owner: owner) { overlay in
      var adjusted = value
      if let existingDate = overlay.relationships[value.user]?.fetchedAt,
        let candidateDate = adjusted.fetchedAt, candidateDate < existingDate
      {
        adjusted.fetchedAt = existingDate
      }
      return .relationship(adjusted)
    }
    let rev = confirmedFacts.revision(for: owner.id)
    for field in value.fields.keys {
      confirmedRelationshipRevisions[owner.id, default: [:]][value.user, default: [:]][field] = rev
    }
    pruneTrackedEntityMetadataIfNeeded(for: owner.id)
  }

  /// Persists a slotless relationship read together with its bounded single-user profile snapshot
  /// under the pre-registered `ticket`, enforcing cancellation cleanup, credential revision,
  /// per-field request-start ordering (`fieldOrders` / `order`), monotonic post-merge archive
  /// revision (`archiveRevision`), and confirmed-write precedence so delayed or partial lookups
  /// cannot overwrite newer relationship fields, drop newly completed user profile fields, or
  /// resurrect removed accounts on disk.
  public func saveEntityLookup(
    relationship value: UserRelationship, profileArchive: TimelineArchive?,
    ticket: TimelineCacheWrite, order: UInt64,
    fieldOrders: [RelationshipField: UInt64] = [:], archiveRevision: UInt64? = nil,
    credentialRevision: UInt64 = 0, now: Date = Date()
  ) throws -> Bool {
    // Always consume the ticket on entry and prune on EVERY exit path (including cancellation,
    // superseded credentials, or write errors) so protected metadata never stays above steady cap
    // once in-flight tickets drain to zero.
    let registration = entityWrites.removeValue(forKey: ticket.id)
    defer {
      if let registration {
        pruneTrackedEntityMetadataIfNeeded(for: registration.account)
      }
    }
    try Task.checkCancellation()
    guard let registration, registration.account == ticket.owner.id else {
      throw TimelineCacheError.superseded
    }
    try validate(ticket.owner, query: ticket.query)
    guard
      credentialAuthority?.isCurrent(account: ticket.owner, revision: credentialRevision) ?? true
    else {
      throw TimelineCacheError.superseded
    }
    if let known = credentialRevisions[ticket.owner.id] {
      guard credentialRevision >= known else {
        throw TimelineCacheError.superseded
      }
    }
    if credentialRevision > 0 {
      credentialRevisions[ticket.owner.id] = max(
        credentialRevisions[ticket.owner.id] ?? 0, credentialRevision)
    }
    guard value.account == ticket.owner.id else { throw TimelineCacheError.wrongOwner }

    // Filter fields strictly by THIS target user's per-field request-start order and confirmed
    // overlay revision so neither a delayed lookup nor a partial response inheriting older fields
    // can regress unrelated fields on disk, while unrelated users never mask this target's write.
    let account = ticket.owner.id
    var acceptedFields: [RelationshipField: Bool] = [:]
    var acceptedOrders: [RelationshipField: UInt64] = [:]
    for (field, flag) in value.fields {
      let fieldOrder = fieldOrders[field] ?? order
      if let existingOrder = relationshipFieldOrders[account]?[value.user]?[field],
        fieldOrder < existingOrder
      {
        continue
      }
      if let confirmedRev = confirmedRelationshipRevisions[account]?[value.user]?[field],
        confirmedRev > registration.baselineOverlayRevision
      {
        continue
      }
      acceptedFields[field] = flag
      acceptedOrders[field] = fieldOrder
    }
    if !acceptedFields.isEmpty {
      var filtered = UserRelationship(account: value.account, user: value.user)
      filtered.fields = acceptedFields
      filtered.fetchedAt = value.fetchedAt ?? now
      filtered.revision = value.revision
      try changeOverlay(owner: ticket.owner, credentialRevision: credentialRevision) { overlay in
        // Keep monotonic fetchedAt relative to the overlay so TimelineCacheOverlayChange.apply
        // always accepts the winning higher-order field across cold reopen.
        if let existingDate = overlay.relationships[value.user]?.fetchedAt,
          let candidateDate = filtered.fetchedAt, candidateDate < existingDate
        {
          filtered.fetchedAt = existingDate
        }
        return .relationship(filtered)
      }
      for (field, fieldOrder) in acceptedOrders {
        relationshipFieldOrders[account, default: [:]][value.user, default: [:]][field] = max(
          fieldOrder, relationshipFieldOrders[account]?[value.user]?[field] ?? 0)
      }
    }

    guard let archive = profileArchive, !archive.users.isEmpty else { return true }
    guard archive.query == ticket.query else { throw TimelineCacheError.wrongOwner }
    // Use post-merge `archiveRevision` (monotonic EntityStore revision) when supplied so a delayed
    // response that newly completes previously unknown profile fields (e.g. username) still updates
    // the offline snapshot while out-of-order stale commits never overwrite newer post-merge state.
    let effectiveArchiveOrder = archiveRevision ?? order
    if let existingArchiveOrder = profileArchiveOrders[account]?[archive.query],
      effectiveArchiveOrder < existingArchiveOrder
    {
      return true
    }
    do {
      try archive.validate()
      try ensureConfirmedFacts(owner: ticket.owner, credentialRevision: credentialRevision)
      let revision = confirmedFacts.revision(for: ticket.owner.id)
      guard
        let body = try confirmedFacts.apply(
          archive, account: ticket.owner.id, pageRevision: revision, includingConfirmedFacts: true)
      else { return false }
      var envelope = Envelope(
        formatVersion: Self.formatVersion, storedAt: now, archive: body)
      envelope.overlayRevision = revision
      let data = try JSONEncoder().encode(envelope)
      guard data.count <= policy.maximumEntryBytes, data.count <= policy.byteCapacity else {
        return false
      }
      let path = try location(archive.query)
      try ensureSafeDirectory(path.deletingLastPathComponent())
      try rejectSymlink(path)
      let publishGate: ((() throws -> Void) throws -> Void) = { publish in
        if let authority = self.credentialAuthority {
          do {
            try authority.withAuthorizedPublish(
              account: ticket.owner, revision: credentialRevision, publish)
          } catch OwnershipError.superseded {
            throw TimelineCacheError.superseded
          }
        } else {
          try self.withLocalPublishLock(account: account, publish)
        }
      }
      try writer.write(
        data, to: path, durable: false, stagingDirectory: directory, publishGate: publishGate)
      remember(envelope, for: archive.query, cost: data.count)
      mentionIndexes.removeValue(forKey: account)
      lookupIndex.invalidateScans(for: account)
      profileArchiveOrders[account, default: [:]][archive.query] = effectiveArchiveOrder
      return true
    } catch is CancellationError {
      throw CancellationError()
    } catch TimelineCacheError.superseded {
      throw TimelineCacheError.superseded
    } catch {
      return false
    }
  }

  public func savePostInteraction(_ confirmation: ConfirmedPostInteraction, owner: AccountRef)
    throws
  {
    try validateOwner(owner)
    let value = confirmation.projection
    guard value.viewer.account == owner.id, value.post.id.provider == owner.id.provider,
      !value.post.id.postID.isEmpty, value.viewer.fields[confirmation.action.field] != nil
    else { throw TimelineCacheError.wrongOwner }
    try changeOverlay(owner: owner) { _ in
      .interaction(
        TimelineCacheOverlay.Interaction(
          action: confirmation.action, projection: TimelineCacheOverlay.compact(value)))
    }
  }

  public func saveRepostRemoval(_ removal: ConfirmedRepostRemoval, owner: AccountRef) throws
    -> Set<PostIdentity>
  {
    try validateOwner(owner)
    guard removal.original.provider == owner.id.provider, !removal.original.postID.isEmpty,
      removal.outerPosts.allSatisfy({ $0.provider == owner.id.provider && !$0.postID.isEmpty })
    else { throw TimelineCacheError.wrongOwner }
    try changeOverlay(owner: owner) { overlay in
      let retired = removal.outerPosts
        .union(overlay.ownReposts[removal.original] ?? [])
        .union(overlay.removals[removal.original]?.outerPosts ?? [])
      return .removal(
        TimelineCacheOverlay.Removal(
          original: removal.original, outerPosts: retired, repostCount: removal.repostCount,
          version: removal.version))
    }
    return confirmedFacts.removedReposts(for: owner.id)
  }

  public func savePostDeletion(_ post: PostIdentity, owner: AccountRef) throws {
    try validateOwner(owner)
    guard post.provider == owner.id.provider, !post.postID.isEmpty else {
      throw TimelineCacheError.wrongOwner
    }
    try changeOverlay(owner: owner) { _ in .deletion(post) }
  }

  public func saveListSummary(_ list: ListSummary, owner: AccountRef) throws {
    guard list.ownerID == owner.id.userID else { throw TimelineCacheError.wrongOwner }
    try saveListChange(list.id, summary: list, owner: owner)
  }

  public func saveListDeletion(_ list: String, owner: AccountRef) throws {
    try saveListChange(list, summary: nil, owner: owner)
  }

  private func saveListChange(_ list: String, summary: ListSummary?, owner: AccountRef) throws {
    try validateOwner(owner)
    guard !list.isEmpty, list.utf8.count <= 1024 else { throw TimelineCacheError.wrongOwner }
    try changeOverlay(owner: owner) { overlay in
      if let summary {
        return .listUpdate(
          TimelineCacheOverlay.ListUpdate(
            summary: summary, confirmedAt: Date(), revision: overlay.revision + 1))
      } else {
        return .listDeletion(list)
      }
    }
  }

  public func invalidatePostManagement(
    _ post: PostIdentity, owner: AccountRef, profileChanged: Bool
  ) throws {
    try validateOwner(owner)
    guard post.provider == owner.id.provider, !post.postID.isEmpty else {
      throw TimelineCacheError.wrongOwner
    }
    try changeOverlay(owner: owner) { overlay in
      return .management(
        post,
        TimelineCacheOverlay.Management(
          profileRevision: profileChanged
            ? overlay.revision + 1 : overlay.management[post]?.profileRevision,
          revision: overlay.revision + 1))
    }
  }

  private func changeOverlay(
    owner: AccountRef, credentialRevision: UInt64? = nil,
    _ makeChange: (TimelineCacheOverlay) -> TimelineCacheOverlayChange
  ) throws {
    try ensureConfirmedFacts(owner: owner, credentialRevision: credentialRevision)
    mentionIndexes.removeValue(forKey: owner.id)
    lookupIndex.invalidateScans(for: owner.id)
    try confirmedFacts.changeOverlay(
      owner: owner,
      credentialRevision: credentialRevision,
      onMutated: {
        cleanupState.markOverlayMutated(owner.id)
        for query in writes.keys where query.account == owner.id {
          writes.removeValue(forKey: query)
        }
      },
      makeChange)
  }

  /// Nonisolated disk wipe for `account`'s timeline cache directory used during authoritative
  /// account removal after `CredentialRevisionAuthority.drainActivePublishes(for:)` completes,
  /// avoiding actor-hop deadlocks if an in-flight writer is paused in staging.
  public nonisolated static func removeAccountDirectoryOnDisk(root: URL, account: AccountID) throws
  {
    let dir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    if (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
    let accountDigest = try Data.sortedJSON(account).sha256Hex
    let target = dir.appendingPathComponent(accountDigest, isDirectory: true)
    if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
    if FileManager.default.fileExists(atPath: target.path) {
      try FileManager.default.removeItem(at: target)
    }
  }

  /// Clears `account`'s disk and in-memory cache ONLY IF `account` does not currently have a live
  /// active session in `credentialAuthority` (checked atomically under the account's publish lock),
  /// preventing late removal notifications from wiping a re-logged-in session's fresh snapshots.
  public func clearIfNotActive(account: AccountID) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    if let authority = credentialAuthority {
      let didClear: Bool? = try authority.withInactiveAccountDiskCleanup(account: account) {
        try rejectSymlink(directory)
        let target = directory.appendingPathComponent(try digest(account), isDirectory: true)
        try rejectSymlink(target)
        if FileManager.default.fileExists(atPath: target.path) {
          try FileManager.default.removeItem(at: target)
        }
        return true
      }
      if didClear == true { forgetAccount(account) }
      return
    }
    try clear(account: account)
  }

  public func clear(account: AccountID) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try rejectSymlink(directory)
    let target = directory.appendingPathComponent(try digest(account), isDirectory: true)
    try rejectSymlink(target)
    if FileManager.default.fileExists(atPath: target.path) {
      try FileManager.default.removeItem(at: target)
    }
    // Other accounts' resident pages stay; only this account's state goes.
    forgetAccount(account)
  }

  /// Deletes the snapshots of every account not in `accounts` (nor currently live in the shared
  /// `credentialAuthority`, preventing a stale removal snapshot from sweeping a re-logged-in
  /// account's newly written partition).
  public func retainAccounts(_ accounts: Set<AccountID>) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try rejectSymlink(directory)
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path) else { return }
    let liveAccounts = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    let kept = Set(try liveAccounts.map { try digest($0) })
    for folder in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    where Self.isDigest(folder.lastPathComponent) && !kept.contains(folder.lastPathComponent) {
      if let authority = credentialAuthority {
        try authority.withInactivePartitionDigestCleanup(
          partitionDigest: folder.lastPathComponent,
          digestOf: { try self.digest($0) },
          operation: {
            try rejectSymlink(folder)
            if FileManager.default.fileExists(atPath: folder.path) {
              try FileManager.default.removeItem(at: folder)
            }
          })
      } else {
        try rejectSymlink(folder)
        try manager.removeItem(at: folder)
      }
    }
    let retained = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    cleanupState.markAccountsRetained(retained)
    forgetPages { !retained.contains($0.account) }
    pageReads.invalidate { !retained.contains($0.account) }
    pageWriteEpochs = pageWriteEpochs.filter { retained.contains($0.key) }
    mentionIndexes = mentionIndexes.filter { retained.contains($0.key) }
    invalidateOverlayLoads(retaining: retained)
    confirmedFacts.retainAccounts(retained)
    for query in writes.keys where !retained.contains(query.account) {
      writes.removeValue(forKey: query)
    }
    entityWrites = entityWrites.filter { retained.contains($0.value.account) }
    credentialRevisions = credentialRevisions.filter { retained.contains($0.key) }
    relationshipFieldOrders = relationshipFieldOrders.filter { retained.contains($0.key) }
    confirmedRelationshipRevisions = confirmedRelationshipRevisions.filter {
      retained.contains($0.key)
    }
    profileArchiveOrders = profileArchiveOrders.filter { retained.contains($0.key) }
  }

  func boundedRead(_ url: URL, maximumBytes: Int? = nil) throws -> Data {
    try TimelineCacheNames.boundedRead(url, maximumBytes: maximumBytes ?? policy.maximumEntryBytes)
  }

  func location(_ query: QueryIdentity) throws -> URL {
    directory.appendingPathComponent(try digest(query.account), isDirectory: true)
      .appendingPathComponent(try digest(query) + ".snapshot")
  }
  func digest(_ account: AccountID) throws -> String { try names.account(account) }
  func digest(_ query: QueryIdentity) throws -> String { try names.query(query) }
  static func isDigest(_ value: String) -> Bool {
    value.utf8.count == 64
      && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  func rejectSymlink(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
  }
  private func ensureSafeDirectory(_ url: URL) throws {
    try rejectSymlink(directory)
    try rejectSymlink(url)
    try names.createDirectory(url, root: directory)
  }
}

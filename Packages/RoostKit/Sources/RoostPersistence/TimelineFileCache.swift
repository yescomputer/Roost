public import Foundation
internal import GRDB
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

/// Hybrid timeline cache: stores immutable content-addressed page bodies under
/// `root/roost-timeline-pages-v1/<accountDigest>/<bodyDigest>.page` (excluded from backup) and
/// stores page metadata, viewport anchors, entity lookup indices, and confirmed facts inside
/// `root/roost-cache.sqlite` (`timeline_page`, `timeline_page_entity`, `timeline_fact`).
///
/// The SQLite transaction commit is the sole publish boundary: `.page` files are written atomically
/// before commit and never overwritten in place; old `.page` files are deleted only after commit
/// confirms no remaining row references them. Legacy `roost-timelines-v1` directories are removed
/// on cutover.
///
/// Support contract:
/// - At most one active `TimelineFileCache` per cache root directory may exist in a process at a
///   time; opening a second live instance on the same root throws `TimelineCacheError.rootAlreadyOpen`.
/// - Production assembly always injects a shared `CredentialRevisionAuthority`.
/// - Lock order is always `CredentialRevisionAuthority` (or local partition lock) before SQLite.
public actor TimelineFileCache: RepostRemovalSaving, PostDeletionSaving, PostInteractionSaving {
  struct Header: Decodable { let formatVersion: Int }
  struct Envelope: Codable, Sendable {
    let formatVersion: Int
    let storedAt: Date
    let archive: TimelineArchive
    var overlayRevision: UInt64? = nil
  }
  /// Pages in any other format are misses and age out.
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

  func withLocalPublishLock<Value>(account: AccountID, _ operation: () throws -> Value) throws
    -> Value
  {
    try Self.withLocalPartitionPublishLock(
      directory: directory, partitionDigest: try digest(account), operation)
  }

  func withPublishLock<Value>(
    owner: AccountRef, credentialRevision: UInt64? = nil, _ publish: () throws -> Value
  ) throws -> Value {
    if let authority = credentialAuthority {
      do {
        if let credentialRevision {
          return try authority.withAuthorizedPublish(
            account: owner, revision: credentialRevision, publish)
        }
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
  let cacheRoot: URL
  let directory: URL
  private let legacyDirectory: URL
  private var legacyCleaned = false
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
  /// Bodies currently staged between `.page` file write and SQLite commit (or post-commit GC).
  var inFlightBodies: Set<String> = []
  private typealias PageReadFlights = CoalescedReadFlights<QueryIdentity, String, PageBodyRead>
  private var pageReads = PageReadFlights()
  @TaskLocal static var pageReadTaskDidFinish: (@Sendable (QueryIdentity) -> Void)?
  var activePageReadCountForTesting: Int { pageReads.count }
  private var pageWriteEpochs: [AccountID: UInt64] = [:]
  var memory: LRUCache<QueryIdentity, Envelope>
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
  var mentionIndexes: [AccountID: MentionIndex] = [:]

  public init(
    root: URL, policy: TimelineCachePolicy = .standard,
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) throws {
    try self.init(
      root: root, policy: policy, writer: AtomicCacheFile(),
      diagnostics: Diagnostics(category: .persistence), credentialAuthority: credentialAuthority)
  }

  init(
    root: URL, policy: TimelineCachePolicy, writer: AtomicCacheFile,
    diagnostics: Diagnostics = Diagnostics(category: .persistence),
    credentialAuthority: CredentialRevisionAuthority? = nil
  ) throws {
    try policy.validate()
    let standardized = root.standardizedFileURL
    let dir = standardized.appendingPathComponent(
      RoostCacheDatabase.timelinePagesDirectory, isDirectory: true)
    let claim = try Self.claimActiveRoot(for: dir)
    activeRootKey = claim.key
    activeRootToken = claim.token
    cacheRoot = standardized
    directory = dir
    legacyDirectory = standardized.appendingPathComponent(
      RoostCacheDatabase.legacyTimelineDirectory, isDirectory: true)
    self.policy = policy
    self.writer = writer
    self.diagnostics = diagnostics
    self.credentialAuthority = credentialAuthority
    memory = LRUCache(capacity: policy.memoryEntries, maximumCost: policy.memoryBytes)
    confirmedFacts = ConfirmedFactsStore(
      cacheRoot: standardized, pagesDirectory: dir, diagnostics: diagnostics,
      credentialAuthority: credentialAuthority, names: names)
  }

  deinit {
    Self.releaseActiveRoot(key: activeRootKey, token: activeRootToken)
  }

  public func close() {
    guard !isClosed else { return }
    isClosed = true
    cleanupState.markClosed()
    pageReads.invalidateAll()
    Self.releaseActiveRoot(key: activeRootKey, token: activeRootToken)
    memory.removeAll()
    memoryQueries.removeAll()
    mentionIndexes.removeAll()
    confirmedFacts.retainAccounts([])
    relationshipFieldOrders.removeAll()
    confirmedRelationshipRevisions.removeAll()
    profileArchiveOrders.removeAll()
    latestViewports.removeAll()
    pageWriteEpochs.removeAll()
    writes.removeAll()
    entityWrites.removeAll()
    inFlightBodies.removeAll()
  }

  func removeLegacyDirectoryIfNeeded() {
    guard !legacyCleaned else { return }
    do {
      try RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDirectory)
      legacyCleaned = true
    } catch {
      // Retry on the next access if removal fails (e.g. symlink or transient I/O).
    }
  }

  func openExistingDatabase() throws -> RoostCacheDatabase? {
    removeLegacyDirectoryIfNeeded()
    return try RoostCacheDatabase.existing(root: cacheRoot)
  }

  func openDatabase() throws -> RoostCacheDatabase {
    removeLegacyDirectoryIfNeeded()
    return try RoostCacheDatabase.shared(root: cacheRoot)
  }

  func invalidateRemovedInMemoryStateIfNeeded(for account: AccountID) {
    let currentEpoch = credentialAuthority?.removalEpoch(for: account) ?? 0
    guard currentEpoch > (observedRemovalEpochs[account] ?? 0) else { return }
    observedRemovalEpochs[account] = currentEpoch
    forgetAccount(account)
  }

  func forgetAccount(_ account: AccountID) {
    forgetPages { $0.account == account }
    pageReads.invalidate { $0.account == account }
    pageWriteEpochs.removeValue(forKey: account)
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
        for (user, _) in candidates.sorted(by: {
          ($0.value.values.max() ?? 0) < ($1.value.values.max() ?? 0)
        }).prefix(dropCount) {
          perUser.removeValue(forKey: user)
        }
        relationshipFieldOrders[account] = perUser
      }
    }
    if var confirmed = confirmedRelationshipRevisions[account], confirmed.count > limit {
      let candidates = confirmed.filter { !protectedUsers.contains($0.key) }
      let dropCount = min(confirmed.count - limit, candidates.count)
      if dropCount > 0 {
        for (user, _) in candidates.sorted(by: {
          ($0.value.values.max() ?? 0) < ($1.value.values.max() ?? 0)
        }).prefix(dropCount) {
          confirmed.removeValue(forKey: user)
        }
        confirmedRelationshipRevisions[account] = confirmed
      }
    }
    if var archives = profileArchiveOrders[account], archives.count > limit {
      let candidates = archives.filter { !protectedQueries.contains($0.key) }
      let dropCount = min(archives.count - limit, candidates.count)
      if dropCount > 0 {
        for (query, _) in candidates.sorted(by: { $0.value < $1.value }).prefix(dropCount) {
          archives.removeValue(forKey: query)
        }
        profileArchiveOrders[account] = archives
      }
    }
  }

  private static let offActorReadMinimumBytes = 16 * 1_024
  private static let offActorWriteMinimumItems = 16
  private static let maxOffActorAttempts = 3

  static func pageRow(from row: Row) -> PageRow {
    let savedTs: Double = row["saved_at"]
    let rev: Int64 = row["overlay_revision"]
    return PageRow(
      accountKey: row["account_key"],
      queryDigest: row["query_digest"],
      bodyDigest: row["body_digest"],
      byteCount: row["byte_count"],
      formatVersion: row["format_version"],
      savedAt: Date(timeIntervalSince1970: savedTs),
      overlayRevision: UInt64(bitPattern: rev),
      viewportPayload: row["viewport_payload"],
      metaPayload: row["meta_payload"])
  }

  private func fetchPageRow(
    db: RoostCacheDatabase, accountKey: String, queryDigest: String
  ) throws -> PageRow? {
    try db.read { conn in
      try Row.fetchOne(
        conn,
        sql: """
          SELECT account_key, query_digest, body_digest, byte_count, format_version,
                 saved_at, overlay_revision, viewport_payload, meta_payload
          FROM timeline_page
          WHERE account_key = ? AND query_digest = ?
          """,
        arguments: [accountKey, queryDigest]
      ).map(Self.pageRow(from:))
    }
  }

  func removeCorruptRowIfMatching(db: RoostCacheDatabase, row: PageRow) {
    _ = try? db.write { conn in
      try conn.execute(
        sql: """
          DELETE FROM timeline_page
          WHERE account_key = ? AND query_digest = ? AND body_digest = ?
          """,
        arguments: [row.accountKey, row.queryDigest, row.bodyDigest])
      if conn.changesCount > 0 {
        try conn.execute(
          sql: "DELETE FROM timeline_page_entity WHERE account_key = ? AND query_digest = ?",
          arguments: [row.accountKey, row.queryDigest])
      }
    }
  }

  /// Stages `data` outside the publish lock into `directory/.staging-*`, then atomically moves it
  /// into `directory/<accountDigest>/<bodyDigest>.page` (unless an equal-size regular file already
  /// exists) and invokes `commit` inside `withPublishLock`. This guarantees a concurrent
  /// `removeAccountDirectoryOnDisk` can never delete a re-logged-in session's newly staged body.
  private func publishBodyAndCommit<T: Sendable>(
    _ data: Data, accountDigest: String, bodyDigest: String,
    owner: AccountRef, credentialRevision: UInt64? = nil,
    commit: () throws -> T
  ) throws -> T {
    let accountDir = directory.appendingPathComponent(accountDigest, isDirectory: true)
    let target = accountDir.appendingPathComponent(bodyDigest + ".page", isDirectory: false)
    try rejectSymlink(directory)
    try names.createDirectory(directory, root: directory)
    if FileManager.default.fileExists(atPath: target.path),
      let values = try? target.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ]),
      values.isSymbolicLink != true, values.isRegularFile == true, values.fileSize == data.count
    {
      return try withPublishLock(owner: owner, credentialRevision: credentialRevision) {
        if !FileManager.default.fileExists(atPath: target.path) {
          try self.ensureSafeDirectory(accountDir)
          try AtomicCacheFile.writeStage(data, target, synchronize: nil)
        }
        return try commit()
      }
    }
    let result = Mutex<T?>(nil)
    try withoutActuallyEscaping(commit) { escapingCommit in
      try writer.write(
        data, to: target, durable: false, createDirectoryIfMissing: true,
        stagingDirectory: directory,
        publishGate: { publish in
          let value = try self.withPublishLock(
            owner: owner, credentialRevision: credentialRevision
          ) {
            try self.ensureSafeDirectory(accountDir)
            try self.rejectSymlink(target)
            if !(FileManager.default.fileExists(atPath: target.path)
              && (try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]))
                .map({ $0.isRegularFile == true && $0.fileSize == data.count }) == true)
            {
              try publish()
            }
            return try escapingCommit()
          }
          result.withLock { $0 = value }
        })
    }
    guard let value = result.withLock({ $0 }) else { throw TimelineCacheError.superseded }
    return value
  }

  private func gcOldBodyIfUnreferenced(
    db: RoostCacheDatabase, accountKey: String, accountDigest: String, oldBodyDigest: String
  ) {
    let inFlightKey = "\(accountDigest)/\(oldBodyDigest)"
    guard !inFlightBodies.contains(inFlightKey) else { return }
    let stillReferenced: Bool =
      (try? db.read { conn in
        try Int.fetchOne(
          conn,
          sql: "SELECT 1 FROM timeline_page WHERE account_key = ? AND body_digest = ? LIMIT 1",
          arguments: [accountKey, oldBodyDigest]) != nil
      }) ?? true
    guard !stillReferenced else { return }
    let url = pageFileURL(accountDigest: accountDigest, bodyDigest: oldBodyDigest)
    try? rejectSymlink(url)
    try? FileManager.default.removeItem(at: url)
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
      try await self.executeWrite(archive, ticket: ticket, now: now, stepHook: stepHook)
    }
  }

  private func executeWrite(
    _ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date,
    stepHook: (@Sendable (WriteStep) async -> Void)?
  ) async throws {
    let account = ticket.owner.id
    let query = archive.query
    let accountKey = account.storageKey
    let accountDigest = try digest(account)
    let queryDigest = try digest(query)

    for attempt in 0...Self.maxOffActorAttempts {
      try validateWrite(ticket, query: query)
      _ = try ensureConfirmedFacts(owner: ticket.owner)
      guard let overlay = confirmedFacts.overlay(for: account) else {
        throw TimelineCacheError.superseded
      }
      let existingRow: PageRow?
      if memory.value(for: query) == nil, let existingDB = try openExistingDatabase() {
        existingRow = try fetchPageRow(
          db: existingDB, accountKey: accountKey, queryDigest: queryDigest)
      } else {
        existingRow = nil
      }
      let existingBodyURL = existingRow.map {
        pageFileURL(accountDigest: accountDigest, bodyDigest: $0.bodyDigest)
      }
      let input = PageWriteInput(
        archive: archive,
        cached: memory.value(for: query),
        existingRow: existingRow,
        existingBodyURL: existingBodyURL,
        overlay: overlay,
        latestViewport: latestViewports[query],
        now: now,
        policy: policy)
      let itemCount = archive.entries.count + archive.posts.count + archive.users.count
      let large =
        itemCount >= Self.offActorWriteMinimumItems
        || (existingRow?.byteCount ?? 0) >= Self.offActorReadMinimumBytes

      let prepared: PreparedPageWrite
      if attempt < Self.maxOffActorAttempts && (large || stepHook != nil) {
        let observations = pageWriteEpochs[account]
        let prevBodyDigest = existingRow?.bodyDigest
        prepared = try await input.prepareInBackground()
        await stepHook?(.afterPrepare(query))

        try validateWrite(ticket, query: query)
        _ = try ensureConfirmedFacts(owner: ticket.owner)
        let currentBodyDigest = try openExistingDatabase().flatMap {
          try fetchPageRow(db: $0, accountKey: accountKey, queryDigest: queryDigest)?.bodyDigest
        }
        guard confirmedFacts.revision(for: account) == overlay.revision,
          latestViewports[query] == input.latestViewport,
          currentBodyDigest == prevBodyDigest
        else { continue }
        if observations != pageWriteEpochs[account],
          confirmedFacts.needsObservationRetry(for: prepared.incoming)
        {
          continue
        }
      } else {
        prepared = try input.prepare()
      }

      try Task.checkCancellation()
      if let failure = prepared.coldReadFailure {
        diagnostics.record(.cacheReadFailed, cause: failure, stage: .cacheRead)
      }

      let db = try openDatabase()
      confirmedFacts.syncRebuildGeneration(db)
      let inFlightKey = "\(accountDigest)/\(prepared.bodyDigest)"
      inFlightBodies.insert(inFlightKey)
      defer { inFlightBodies.remove(inFlightKey) }

      // Step 1 & 2: Stage immutable `.page` outside publish lock, then place & commit atomically.
      let nowTs = now.timeIntervalSince1970
      let revInt64 = Int64(bitPattern: prepared.updatedOverlay.revision)
      let generation = ticket.owner.sessionGeneration
      let oldBodyDigest: String? = try publishBodyAndCommit(
        prepared.bodyData, accountDigest: accountDigest, bodyDigest: prepared.bodyDigest,
        owner: ticket.owner
      ) {
        try db.write { conn in
          if try RoostCacheDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
            throw TimelineCacheError.superseded
          }
          if prepared.overlayChanged {
            try ConfirmedFactsStore.persistObservedDiff(
              from: overlay, to: prepared.updatedOverlay, accountKey: accountKey,
              nowTs: nowTs, in: conn)
          }
          let previousDigest: String? = try String.fetchOne(
            conn,
            sql: "SELECT body_digest FROM timeline_page WHERE account_key = ? AND query_digest = ?",
            arguments: [accountKey, queryDigest])
          try conn.execute(
            sql: """
              INSERT INTO timeline_page (
                account_key, query_digest, body_digest, byte_count, format_version,
                saved_at, accessed_at, overlay_revision, viewport_payload, meta_payload
              ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT(account_key, query_digest) DO UPDATE SET
                body_digest = excluded.body_digest,
                byte_count = excluded.byte_count,
                format_version = excluded.format_version,
                saved_at = excluded.saved_at,
                accessed_at = excluded.accessed_at,
                overlay_revision = excluded.overlay_revision,
                viewport_payload = excluded.viewport_payload,
                meta_payload = excluded.meta_payload
              """,
            arguments: [
              accountKey, queryDigest, prepared.bodyDigest, prepared.bodyData.count,
              Self.formatVersion, nowTs, nowTs, revInt64, prepared.viewportData, prepared.metaData,
            ])
          try conn.execute(
            sql: "DELETE FROM timeline_page_entity WHERE account_key = ? AND query_digest = ?",
            arguments: [accountKey, queryDigest])
          for entity in prepared.entityKeys {
            try conn.execute(
              sql: """
                INSERT OR IGNORE INTO timeline_page_entity
                  (account_key, query_digest, entity_kind, entity_key)
                VALUES (?, ?, ?, ?)
                """,
              arguments: [accountKey, queryDigest, entity.kind, entity.key])
          }
          return previousDigest
        }
      }

      if prepared.overlayChanged || !prepared.updatedOverlay.observedPosts.isEmpty {
        confirmedFacts.setOverlay(prepared.updatedOverlay, for: account)
      }
      pageWriteEpochs[account, default: 0] &+= 1
      remember(prepared.envelope, for: query, cost: prepared.bodyData.count)
      mentionIndexes.removeValue(forKey: account)
      writes.removeValue(forKey: query)

      // Step 3: Post-commit GC of replaced `.page` file if no row references it.
      if let oldBodyDigest, oldBodyDigest != prepared.bodyDigest {
        gcOldBodyIfUnreferenced(
          db: db, accountKey: accountKey, accountDigest: accountDigest,
          oldBodyDigest: oldBodyDigest)
      }
      return
    }
  }

  private func readOverlayAvailable(_ owner: AccountRef) throws -> Bool {
    do {
      return try !ensureConfirmedFacts(owner: owner)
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
    path: URL, query: QueryIdentity, bodyDigest: String, expectedBytes: Int,
    stepHook: (@Sendable (ReadStep) async -> Void)?
  ) -> PageReadFlights.Subscription {
    let subscription = pageReads.subscribe(for: query, stamp: bodyDigest)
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
        let decoded = try await Self.decodeLargePageBody(
          path, expectedBytes: expectedBytes, query: query, maximumEntryBytes: limit,
          afterDecode: afterDecode)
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

  private func loadPageBody(
    path: URL, query: QueryIdentity, bodyDigest: String, expectedBytes: Int,
    stepHook: (@Sendable (ReadStep) async -> Void)?
  ) async throws -> PageBodyRead? {
    try Task.checkCancellation()
    let subscription = startPageRead(
      path: path, query: query, bodyDigest: bodyDigest, expectedBytes: expectedBytes,
      stepHook: stepHook)
    defer { pageReads.leave(subscription) }
    if subscription.joined, let stepHook {
      await stepHook(.joinedDecode(query))
      try Task.checkCancellation()
    }
    if subscription.flight.result == nil {
      var iterator = subscription.stream.makeAsyncIterator()
      _ = await iterator.next()
    }
    try Task.checkCancellation()
    switch subscription.flight.result ?? .invalidated {
    case .value(let decoded): return decoded
    case .invalidated: return nil
    case .failed(let error):
      if error is CancellationError || isClosed { return nil }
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
    let accountKey = owner.id.storageKey
    let accountDigest = try digest(owner.id)
    let queryDigest = try digest(query)

    for attempt in 0...Self.maxOffActorAttempts {
      try Task.checkCancellation()
      try validate(owner, query: query)
      guard try readOverlayAvailable(owner) else { return .miss(.unreadable) }
      if let cached = memory.value(for: query) {
        return try deletionAwareHit(cached, now: now)
      }
      guard let db = try openExistingDatabase() else { return .miss(.absent) }
      guard
        let row = try fetchPageRow(db: db, accountKey: accountKey, queryDigest: queryDigest)
      else { return .miss(.absent) }
      if row.formatVersion != Self.formatVersion { return .miss(.incompatible) }
      if row.byteCount > policy.maximumEntryBytes { return .miss(.oversized) }

      let path = pageFileURL(accountDigest: accountDigest, bodyDigest: row.bodyDigest)
      let decoded: PageBodyRead
      do {
        try rejectSymlink(directory)
        try rejectSymlink(path.deletingLastPathComponent())
        try rejectSymlink(path)
        if attempt < Self.maxOffActorAttempts,
          stepHook != nil || row.byteCount >= Self.offActorReadMinimumBytes
        {
          let epoch = credentialAuthority?.removalEpoch(for: owner.id)
          guard
            let loaded = try await loadPageBody(
              path: path, query: query, bodyDigest: row.bodyDigest, expectedBytes: row.byteCount,
              stepHook: stepHook)
          else { continue }
          try Task.checkCancellation()
          try validate(owner, query: query)
          guard credentialAuthority?.removalEpoch(for: owner.id) == epoch else {
            throw TimelineCacheError.superseded
          }
          guard try readOverlayAvailable(owner) else { return .miss(.unreadable) }
          if let cached = memory.value(for: query) {
            return try deletionAwareHit(cached, now: now)
          }
          let latestRow = try fetchPageRow(db: db, accountKey: accountKey, queryDigest: queryDigest)
          guard latestRow?.bodyDigest == row.bodyDigest else { continue }
          decoded = loaded
        } else {
          decoded = try Self.decodePageBody(
            path, expectedBytes: row.byteCount, query: query,
            maximumEntryBytes: policy.maximumEntryBytes)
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
      case .miss(.absent):
        let latestRow = try fetchPageRow(db: db, accountKey: accountKey, queryDigest: queryDigest)
        if let latestRow, latestRow.bodyDigest != row.bodyDigest, attempt < Self.maxOffActorAttempts
        {
          continue
        }
        removeCorruptRowIfMatching(db: db, row: row)
        return .miss(.absent)
      case .miss(let reason):
        if reason == .corrupt || reason == .incompatible {
          removeCorruptRowIfMatching(db: db, row: row)
        }
        return .miss(reason)
      case .decoded(let body, let cost):
        let freshRow =
          (try? fetchPageRow(db: db, accountKey: accountKey, queryDigest: queryDigest)) ?? row
        let anchor = Self.decodeViewport(freshRow.viewportPayload)
        let positioned = body.archive.replacingViewport(anchor)
        let envelope = Envelope(
          formatVersion: row.formatVersion, storedAt: row.savedAt, archive: positioned,
          overlayRevision: row.overlayRevision)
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
      latestViewports[archive.query].map { archive.replacingViewport($0.anchor) } ?? archive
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

  public func updateViewport(_ anchor: ViewportAnchor?, query: QueryIdentity, owner: AccountRef)
    throws
  {
    try Task.checkCancellation()
    try validate(owner, query: query)
    let encoded = try Self.encodeViewport(anchor)
    guard let db = try openExistingDatabase() else {
      latestViewports[query] = LatestViewport(anchor: anchor)
      return
    }
    let accountKey = owner.id.storageKey
    let queryDigest = try digest(query)
    let generation = owner.sessionGeneration
    let nowTs = Date().timeIntervalSince1970
    let existingPayload: Data?? = try db.read { conn in
      guard
        let row = try Row.fetchOne(
          conn,
          sql:
            "SELECT viewport_payload FROM timeline_page WHERE account_key = ? AND query_digest = ?",
          arguments: [accountKey, queryDigest])
      else { return nil }
      let payload: Data? = row["viewport_payload"]
      return .some(payload)
    }
    guard let currentPayload = existingPayload else {
      latestViewports[query] = LatestViewport(anchor: anchor)
      return
    }
    if currentPayload == encoded || Self.decodeViewport(currentPayload) == anchor {
      latestViewports[query] = LatestViewport(anchor: anchor)
      return
    }
    try withPublishLock(owner: owner) {
      try db.write { conn in
        if try RoostCacheDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
          throw TimelineCacheError.superseded
        }
        try conn.execute(
          sql: """
            UPDATE timeline_page
            SET viewport_payload = ?, accessed_at = ?
            WHERE account_key = ? AND query_digest = ?
            """,
          arguments: [encoded, nowTs, accountKey, queryDigest])
      }
    }
    latestViewports[query] = LatestViewport(anchor: anchor)
  }

  /// Total bytes of indexed timeline page bodies (unique per account) stored on disk.
  public func storedBytes() throws -> Int {
    guard !isClosed else { throw TimelineCacheError.superseded }
    guard let db = try openExistingDatabase() else { return 0 }
    return try db.read { conn in
      try Int.fetchOne(
        conn,
        sql: """
          SELECT COALESCE(SUM(byte_count), 0) FROM (
            SELECT DISTINCT account_key, body_digest, byte_count FROM timeline_page
          )
          """) ?? 0
    }
  }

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

  public func saveEntityLookup(
    relationship value: UserRelationship, profileArchive: TimelineArchive?,
    ticket: TimelineCacheWrite, order: UInt64,
    fieldOrders: [RelationshipField: UInt64] = [:], archiveRevision: UInt64? = nil,
    credentialRevision: UInt64 = 0, now: Date = Date()
  ) throws -> Bool {
    let registration = entityWrites.removeValue(forKey: ticket.id)
    defer {
      if let registration { pruneTrackedEntityMetadataIfNeeded(for: registration.account) }
    }
    try Task.checkCancellation()
    guard let registration, registration.account == ticket.owner.id else {
      throw TimelineCacheError.superseded
    }
    try validate(ticket.owner, query: ticket.query)
    guard
      credentialAuthority?.isCurrent(account: ticket.owner, revision: credentialRevision) ?? true
    else { throw TimelineCacheError.superseded }
    if let known = credentialRevisions[ticket.owner.id], credentialRevision < known {
      throw TimelineCacheError.superseded
    }
    if credentialRevision > 0 {
      credentialRevisions[ticket.owner.id] = max(
        credentialRevisions[ticket.owner.id] ?? 0, credentialRevision)
    }
    guard value.account == ticket.owner.id else { throw TimelineCacheError.wrongOwner }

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
    let effectiveArchiveOrder = archiveRevision ?? order
    if let existingArchiveOrder = profileArchiveOrders[account]?[archive.query],
      effectiveArchiveOrder < existingArchiveOrder
    {
      return true
    }
    do {
      try archive.validate()
      _ = try ensureConfirmedFacts(owner: ticket.owner, credentialRevision: credentialRevision)
      let revision = confirmedFacts.revision(for: account)
      guard
        let applied = try confirmedFacts.apply(
          archive, account: account, pageRevision: revision, includingConfirmedFacts: true)
      else { return false }
      let bodyArchive = applied.replacingViewport(nil)
      let body = PageBody(formatVersion: Self.formatVersion, archive: bodyArchive)
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      let bodyData = try encoder.encode(body)
      guard bodyData.count <= policy.maximumEntryBytes, bodyData.count <= policy.byteCapacity else {
        return false
      }
      let bodyDigest = bodyData.sha256Hex
      let viewportData = try Self.encodeViewport(applied.viewport)
      let meta = PageMeta(
        query: bodyArchive.query, fetchedAt: bodyArchive.fetchedAt,
        listMembersOwner: bodyArchive.query.timeline == .listMembers
          ? bodyArchive.query.owner : nil,
        users: bodyArchive.users.map(ValidatedMentionUser.init))
      let metaData = try JSONEncoder().encode(meta)
      let entityKeys = Self.extractEntityKeys(from: bodyArchive)
      let accountKey = account.storageKey
      let accountDigest = try digest(account)
      let queryDigest = try digest(archive.query)
      let db = try openDatabase()
      let inFlightKey = "\(accountDigest)/\(bodyDigest)"
      inFlightBodies.insert(inFlightKey)
      defer { inFlightBodies.remove(inFlightKey) }
      let nowTs = now.timeIntervalSince1970
      let revInt64 = Int64(bitPattern: revision)
      let generation = ticket.owner.sessionGeneration
      let oldBodyDigest: String? = try publishBodyAndCommit(
        bodyData, accountDigest: accountDigest, bodyDigest: bodyDigest,
        owner: ticket.owner, credentialRevision: credentialRevision
      ) {
        try db.write { conn in
          if try RoostCacheDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
            throw TimelineCacheError.superseded
          }
          let prev: String? = try String.fetchOne(
            conn,
            sql: "SELECT body_digest FROM timeline_page WHERE account_key = ? AND query_digest = ?",
            arguments: [accountKey, queryDigest])
          try conn.execute(
            sql: """
              INSERT INTO timeline_page (
                account_key, query_digest, body_digest, byte_count, format_version,
                saved_at, accessed_at, overlay_revision, viewport_payload, meta_payload
              ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
              ON CONFLICT(account_key, query_digest) DO UPDATE SET
                body_digest = excluded.body_digest,
                byte_count = excluded.byte_count,
                format_version = excluded.format_version,
                saved_at = excluded.saved_at,
                accessed_at = excluded.accessed_at,
                overlay_revision = excluded.overlay_revision,
                viewport_payload = excluded.viewport_payload,
                meta_payload = excluded.meta_payload
              """,
            arguments: [
              accountKey, queryDigest, bodyDigest, bodyData.count, Self.formatVersion,
              nowTs, nowTs, revInt64, viewportData, metaData,
            ])
          try conn.execute(
            sql: "DELETE FROM timeline_page_entity WHERE account_key = ? AND query_digest = ?",
            arguments: [accountKey, queryDigest])
          for entity in entityKeys {
            try conn.execute(
              sql: """
                INSERT OR IGNORE INTO timeline_page_entity
                  (account_key, query_digest, entity_kind, entity_key)
                VALUES (?, ?, ?, ?)
                """,
              arguments: [accountKey, queryDigest, entity.kind, entity.key])
          }
          return prev
        }
      }
      let envelope = Envelope(
        formatVersion: Self.formatVersion, storedAt: now, archive: applied,
        overlayRevision: revision)
      remember(envelope, for: archive.query, cost: bodyData.count)
      mentionIndexes.removeValue(forKey: account)
      profileArchiveOrders[account, default: [:]][archive.query] = effectiveArchiveOrder
      if let oldBodyDigest, oldBodyDigest != bodyDigest {
        gcOldBodyIfUnreferenced(
          db: db, accountKey: accountKey, accountDigest: accountDigest,
          oldBodyDigest: oldBodyDigest)
      }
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
      }
      return .listDeletion(list)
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
      .management(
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
    _ = try ensureConfirmedFacts(owner: owner, credentialRevision: credentialRevision)
    mentionIndexes.removeValue(forKey: owner.id)
    try confirmedFacts.changeOverlay(
      owner: owner,
      credentialRevision: credentialRevision,
      onMutated: {
        for query in writes.keys where query.account == owner.id {
          writes.removeValue(forKey: query)
        }
      },
      makeChange)
  }

  /// Atomically renames `target` to `.removing-<UUID>` under `parent` so a new session can
  /// immediately reuse `target`, then recursively removes the staged directory.
  nonisolated static func stageAndRemoveDirectory(_ target: URL, under parent: URL) throws {
    let manager = FileManager.default
    try rejectSymlinkStatic(parent)
    try rejectSymlinkStatic(target)
    guard manager.fileExists(atPath: target.path) else { return }
    let staged = parent.appendingPathComponent(".removing-" + UUID().uuidString, isDirectory: true)
    try manager.moveItem(at: target, to: staged)
    try manager.removeItem(at: staged)
  }

  /// Nonisolated disk and SQLite timeline wipe for `account` used during authoritative account
  /// removal (step 3) and standalone tests. Also deletes any legacy `roost-timelines-v1` partition.
  public nonisolated static func removeAccountDirectoryOnDisk(root: URL, account: AccountID) throws
  {
    let standardized = root.standardizedFileURL
    try RoostCacheDatabase.removeTimelineAccount(root: standardized, account: account)
    let accountDigest = try Data.sortedJSON(account).sha256Hex
    let pagesDir = standardized.appendingPathComponent(
      RoostCacheDatabase.timelinePagesDirectory, isDirectory: true)
    if FileManager.default.fileExists(atPath: pagesDir.path) {
      let target = pagesDir.appendingPathComponent(accountDigest, isDirectory: true)
      try stageAndRemoveDirectory(target, under: pagesDir)
      let entries =
        (try? FileManager.default.contentsOfDirectory(at: pagesDir, includingPropertiesForKeys: nil))
        ?? []
      for entry in entries where entry.lastPathComponent.hasPrefix(".removing-") {
        try? rejectSymlinkStatic(entry)
        try? FileManager.default.removeItem(at: entry)
      }
    }
    let legacyDir = standardized.appendingPathComponent(
      RoostCacheDatabase.legacyTimelineDirectory, isDirectory: true)
    try RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDir)
  }

  public func clearIfNotActive(account: AccountID) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    if let authority = credentialAuthority {
      let didClear: Bool? = try authority.withInactiveAccountDiskCleanup(account: account) {
        try Self.removeAccountDirectoryOnDisk(root: cacheRoot, account: account)
        return true
      }
      if didClear == true { forgetAccount(account) }
      return
    }
    try clear(account: account)
  }

  public func clear(account: AccountID) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try Self.removeAccountDirectoryOnDisk(root: cacheRoot, account: account)
    forgetAccount(account)
  }

  public func retainAccounts(_ accounts: Set<AccountID>) throws {
    guard !isClosed else { throw TimelineCacheError.superseded }
    try rejectSymlink(directory)
    removeLegacyDirectoryIfNeeded()
    let liveAccounts = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    try RoostCacheDatabase.retainTimelineAccounts(root: cacheRoot, retainedAccounts: liveAccounts)
    let manager = FileManager.default
    if manager.fileExists(atPath: directory.path) {
      let kept = Set(try liveAccounts.map { try digest($0) })
      for folder in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      where Self.isDigest(folder.lastPathComponent) && !kept.contains(folder.lastPathComponent) {
        if let authority = credentialAuthority {
          try authority.withInactivePartitionDigestCleanup(
            partitionDigest: folder.lastPathComponent,
            digestOf: { try self.digest($0) },
            operation: { try Self.stageAndRemoveDirectory(folder, under: directory) })
        } else {
          try Self.stageAndRemoveDirectory(folder, under: directory)
        }
      }
    }
    let retained = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    forgetPages { !retained.contains($0.account) }
    pageReads.invalidate { !retained.contains($0.account) }
    pageWriteEpochs = pageWriteEpochs.filter { retained.contains($0.key) }
    mentionIndexes = mentionIndexes.filter { retained.contains($0.key) }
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

  func pageFileURL(accountDigest: String, bodyDigest: String) -> URL {
    directory.appendingPathComponent(accountDigest, isDirectory: true)
      .appendingPathComponent(bodyDigest + ".page", isDirectory: false)
  }

  /// Returns the currently indexed `.page` file URL for `query` (or its expected account directory
  /// fallback when absent). Used by tests inspecting on-disk page files.
  func location(_ query: QueryIdentity) throws -> URL {
    let accountDigest = try digest(query.account)
    if let db = try? RoostCacheDatabase.existing(root: cacheRoot),
      let row = try? fetchPageRow(
        db: db, accountKey: query.account.storageKey, queryDigest: try digest(query))
    {
      return pageFileURL(accountDigest: accountDigest, bodyDigest: row.bodyDigest)
    }
    return directory.appendingPathComponent(accountDigest, isDirectory: true)
      .appendingPathComponent(try digest(query) + ".page", isDirectory: false)
  }

  func digest(_ account: AccountID) throws -> String { try names.account(account) }
  func digest(_ query: QueryIdentity) throws -> String { try names.query(query) }

  static func isDigest(_ value: String) -> Bool {
    value.utf8.count == 64
      && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  private nonisolated static func rejectSymlinkStatic(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
  }

  func rejectSymlink(_ url: URL) throws {
    try Self.rejectSymlinkStatic(url)
  }

  private func ensureSafeDirectory(_ url: URL) throws {
    try rejectSymlink(directory)
    try rejectSymlink(url)
    try names.createDirectory(url, root: directory)
  }
}

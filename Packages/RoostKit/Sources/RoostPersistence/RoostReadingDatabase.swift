package import Foundation
internal import GRDB
package import RoostIdentity
import Synchronization

enum ReadingDatabaseError: Error, Sendable {
  case unsafePath
  case checkpointBlocked
  case missingTransactionResult
  case unsupportedSchemaVersion(Int32)
  case migrationCountMismatch
}

/// Process-wide SQLite connection pool (or isolated in-memory queue for tests) owning
/// `Application Support/Roost/roost-reading.sqlite` (seen exposures + reading history).
///
/// Unlike `RoostCacheDatabase`, the reading database holds user data:
/// - Backup scope is unchanged (no `isExcludedFromBackup` override, per D23).
/// - Schema versioning is forward-only via `PRAGMA user_version` (no GRDB metadata tables).
/// - Corruption is NEVER auto-rebuilt; the original file is preserved and the error is thrown.
/// - `secure_delete = ON` + `wal_checkpoint(TRUNCATE)` purges deleted plaintext from DB and WAL.
package final class RoostReadingDatabase: Sendable {
  static let fileName = "roost-reading.sqlite"
  static let schemaVersion: Int32 = 1
  static let searchNormVersion: Int = 1

  private enum Storage: Sendable {
    case pool(DatabasePool)
    case queue(DatabaseQueue)
  }

  private static let registry = Mutex<[String: RoostReadingDatabase]>([:])
  private static let posixLocale = Locale(identifier: "en_US_POSIX")

  let root: URL?
  let databaseURL: URL?
  private let storageLock: Mutex<Storage?>

  private init(root: URL?, databaseURL: URL?, storage: Storage) {
    self.root = root
    self.databaseURL = databaseURL
    self.storageLock = Mutex(storage)
  }

  /// Creates an isolated in-memory reading database for `PersistenceActor(inMemory: true)`.
  static func inMemory() throws -> RoostReadingDatabase {
    var config = Configuration()
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA foreign_keys = ON")
      try db.execute(sql: "PRAGMA secure_delete = ON")
    }
    let queue = try DatabaseQueue(configuration: config)
    try queue.write { db in
      try createSchema(db)
      try db.execute(sql: "PRAGMA user_version = \(schemaVersion)")
    }
    return RoostReadingDatabase(root: nil, databaseURL: nil, storage: .queue(queue))
  }

  /// Returns the single shared file-backed reading database for `root` (creating it if absent).
  static func shared(root: URL) throws -> RoostReadingDatabase {
    let standardized = root.standardizedFileURL
    let key = standardized.path
    if let existing = registry.withLock({ $0[key] }), existing.isOpen {
      return existing
    }
    return try registry.withLock { map in
      if let existing = map[key], existing.isOpen {
        return existing
      }
      let dbURL = standardized.appendingPathComponent(fileName, isDirectory: false)
      let pool = try openPool(root: standardized, databaseURL: dbURL)
      let instance = RoostReadingDatabase(
        root: standardized, databaseURL: dbURL, storage: .pool(pool))
      map[key] = instance
      return instance
    }
  }

  /// Returns the shared file-backed reading database only if it already exists on disk (or is open).
  static func existing(root: URL) throws -> RoostReadingDatabase? {
    let standardized = root.standardizedFileURL
    let key = standardized.path
    if let existing = registry.withLock({ $0[key] }), existing.isOpen {
      return existing
    }
    let dbURL = standardized.appendingPathComponent(fileName, isDirectory: false)
    try rejectSymlink(standardized)
    try rejectSymlink(dbURL)
    guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
    return try shared(root: standardized)
  }

  /// Closes and unregisters the pool for `root` (used by tests simulating restarts).
  package static func close(root: URL) {
    let key = root.standardizedFileURL.path
    let removed = registry.withLock { $0.removeValue(forKey: key) }
    removed?.close()
  }

  private var isOpen: Bool {
    storageLock.withLock { $0 != nil }
  }

  func close() {
    let current = storageLock.withLock { value -> Storage? in
      let old = value
      value = nil
      return old
    }
    switch current {
    case .pool(let pool): try? pool.close()
    case .queue(let queue): try? queue.close()
    case nil: break
    }
  }

  private func currentStorage() throws -> Storage {
    if let storage = storageLock.withLock({ $0 }) { return storage }
    guard let root, let databaseURL else {
      throw ReadingDatabaseError.missingTransactionResult
    }
    return try Self.registry.withLock { map in
      let pool = try Self.openPool(root: root, databaseURL: databaseURL)
      let storage = Storage.pool(pool)
      storageLock.withLock { $0 = storage }
      map[root.path] = self
      return storage
    }
  }

  func read<T>(_ block: (Database) throws -> T) throws -> T {
    switch try currentStorage() {
    case .pool(let pool): return try pool.read(block)
    case .queue(let queue): return try queue.read(block)
    }
  }

  func write<T>(_ block: (Database) throws -> T) throws -> T {
    switch try currentStorage() {
    case .pool(let pool): return try pool.write(block)
    case .queue(let queue): return try queue.write(block)
    }
  }

  func writeDurable<T>(_ block: (Database) throws -> T) throws -> T {
    switch try currentStorage() {
    case .pool(let pool):
      return try pool.writeWithoutTransaction { db in
        try db.execute(sql: "PRAGMA synchronous = FULL")
        defer { try? db.execute(sql: "PRAGMA synchronous = NORMAL") }
        var result: T?
        try db.inTransaction(.immediate) {
          result = try block(db)
          return .commit
        }
        guard let value = result else { throw ReadingDatabaseError.missingTransactionResult }
        return value
      }
    case .queue(let queue):
      return try queue.write(block)
    }
  }

  /// Truncates the WAL file so deleted plaintext is purged from both main DB and WAL.
  func checkpointTruncate() throws {
    guard case .pool(let pool) = try currentStorage() else { return }
    try pool.writeWithoutTransaction { db in
      let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      let busy: Int = row?[0] ?? 1
      guard busy == 0 else { throw ReadingDatabaseError.checkpointBlocked }
    }
  }

  func incrementalVacuum() {
    guard case .pool(let pool) = try? currentStorage() else { return }
    try? pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA incremental_vacuum")
    }
  }

  /// Fixed-locale case-, diacritic-, and width-insensitive folding with NFC normalization.
  /// Paired with parameterized `instr(search_normalized, ?) > 0` so 1–2 char CJK terms match and
  /// `%` / `_` remain literal characters (no FTS5 trigram limitation).
  static func normalizeSearchText(_ raw: String) -> String {
    guard !raw.isEmpty else { return "" }
    return raw.precomposedStringWithCanonicalMapping
      .folding(
        options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
        locale: posixLocale
      )
      .precomposedStringWithCanonicalMapping
  }

  /// Records the temporary removal fence in an existing reading database during `beginRemoval`.
  func setAccountFence(account: AccountID, retiredGeneration: UInt64) throws {
    let key = account.storageKey
    let gen = Int64(bitPattern: retiredGeneration)
    try writeDurable { conn in
      try conn.execute(
        sql: """
          INSERT INTO account_fence (account_key, retired_generation)
          VALUES (?, ?)
          ON CONFLICT(account_key) DO UPDATE SET
            retired_generation = MAX(account_fence.retired_generation, excluded.retired_generation)
          """,
        arguments: [key, gen])
    }
  }

  /// Step 2 of the reentrant cross-database account removal protocol for the reading database.
  /// Never auto-rebuilds on corruption: throws so `pendingRemoval` is preserved.
  package static func removeAccount(
    root: URL, account: AccountID, retiredGeneration: UInt64
  ) throws {
    guard let db = try existing(root: root) else { return }
    try db.removeAccount(account: account, retiredGeneration: retiredGeneration)
  }

  func removeAccount(account: AccountID, retiredGeneration: UInt64) throws {
    let accountKey = account.storageKey
    let gen = Int64(bitPattern: retiredGeneration)
    var deletedAny = false
    try writeDurable { conn in
      try conn.execute(
        sql: """
          INSERT INTO account_fence (account_key, retired_generation)
          VALUES (?, ?)
          ON CONFLICT(account_key) DO UPDATE SET
            retired_generation = MAX(account_fence.retired_generation, excluded.retired_generation)
          """,
        arguments: [accountKey, gen])
      for table in [
        "seen_sequence", "seen_occurrence", "seen_event",
        "reading_history", "reading_history_policy",
      ] {
        try conn.execute(
          sql: "DELETE FROM \(table) WHERE account_key = ?", arguments: [accountKey])
        if conn.changesCount > 0 { deletedAny = true }
      }
    }
    if deletedAny { incrementalVacuum() }
    try checkpointTruncate()
  }

  package static func clearAccountFence(root: URL, account: AccountID) throws {
    guard let db = try existing(root: root) else { return }
    try db.clearAccountFence(account: account)
  }

  func clearAccountFence(account: AccountID) throws {
    try write { conn in
      try conn.execute(
        sql: "DELETE FROM account_fence WHERE account_key = ?",
        arguments: [account.storageKey])
    }
  }

  static func isFenced(_ db: Database, accountKey: String, generation: UInt64) throws -> Bool {
    guard
      let retired: Int64 = try Int64.fetchOne(
        db, sql: "SELECT retired_generation FROM account_fence WHERE account_key = ?",
        arguments: [accountKey])
    else { return false }
    return generation <= UInt64(bitPattern: retired)
  }

  /// Complement sweep pruning rows for accounts not in `retainedAccounts` and stale fences not in
  /// `pendingRemovalAccounts`.
  package static func retainAccounts(
    root: URL, retainedAccounts: Set<AccountID>, pendingRemovalAccounts: Set<AccountID> = []
  ) throws {
    guard let db = try existing(root: root) else { return }
    try db.retainAccounts(
      retainedAccounts: retainedAccounts, pendingRemovalAccounts: pendingRemovalAccounts)
  }

  func retainAccounts(
    retainedAccounts: Set<AccountID>, pendingRemovalAccounts: Set<AccountID> = []
  ) throws {
    let keptKeys = Set(retainedAccounts.map(\.storageKey))
    let pendingKeys = Set(pendingRemovalAccounts.map(\.storageKey))
    var deletedAny = false
    try writeDurable { conn in
      for table in [
        "seen_sequence", "seen_occurrence", "seen_event",
        "reading_history", "reading_history_policy",
      ] {
        let keys = try String.fetchAll(conn, sql: "SELECT DISTINCT account_key FROM \(table)")
        for key in keys where !keptKeys.contains(key) {
          try conn.execute(sql: "DELETE FROM \(table) WHERE account_key = ?", arguments: [key])
          deletedAny = true
        }
      }
      let fences = try String.fetchAll(conn, sql: "SELECT account_key FROM account_fence")
      for key in fences where !pendingKeys.contains(key) {
        try conn.execute(sql: "DELETE FROM account_fence WHERE account_key = ?", arguments: [key])
        deletedAny = true
      }
    }
    if deletedAny {
      incrementalVacuum()
      try checkpointTruncate()
    }
  }

  // MARK: - One-time SwiftData -> SQLite conversion

  /// Copies any legacy `Seen*` and `ReadingHistory*` rows from a SwiftData `roost.store` into
  /// `roost-reading.sqlite` in a single atomic `synchronous = FULL` transaction before SwiftData
  /// opens the store and drops the removed models. Idempotent on interruption at any point.
  static func migrateLegacySwiftDataIfNeeded(
    storeURL: URL, beforeCommit: (@Sendable () throws -> Void)? = nil
  ) throws {
    let standardizedStore = storeURL.standardizedFileURL
    try rejectSymlink(standardizedStore)
    guard FileManager.default.fileExists(atPath: standardizedStore.path) else { return }
    let root = standardizedStore.deletingLastPathComponent()
    if let existingDB = try existing(root: root) {
      let done: Int = try existingDB.read { conn in
        try Int.fetchOne(
          conn, sql: "SELECT int_value FROM reading_meta WHERE key = 'migrated_from_swiftdata'")
          ?? 0
      }
      if done == 1 { return }
    }

    var roConfig = Configuration()
    roConfig.readonly = true
    roConfig.prepareDatabase { db in
      try db.execute(sql: "PRAGMA busy_timeout = 5000")
    }
    let source = try DatabaseQueue(path: standardizedStore.path, configuration: roConfig)
    defer { try? source.close() }

    let tables: Set<String> = try source.read { conn in
      Set(
        try String.fetchAll(
          conn, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"))
    }
    let legacyTables = [
      "ZSEENSEQUENCERECORD", "ZSEENRECORD", "ZSEENEVENTRECORD",
      "ZREADINGHISTORYRECORD", "ZREADINGHISTORYPOLICYRECORD",
    ]
    guard legacyTables.contains(where: { tables.contains($0) }) else { return }

    let refOffset = Date.timeIntervalBetween1970AndReferenceDate
    func toUnix(_ cd: Double) -> Double { cd + refOffset }
    func toUUIDString(_ data: Data?) -> String? {
      guard let data, data.count == 16 else { return nil }
      let b = Array(data)
      return UUID(
        uuid: (
          b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
          b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        )
      ).uuidString
    }

    struct SeqRow {
      let accountKey: String
      let value: Int64
      let lastCleanup: Double?
    }
    struct OccRow {
      let key: String
      let accountKey: String
      let postKey: String
      let data: Data
      let lastObservedAt: Double
      let order: Int64
      let exposures: Int64
    }
    struct EvtRow {
      let eventID: String
      let accountKey: String
      let occurrenceKey: String
      let observedAt: Double
      let order: Int64
    }
    struct HistRow {
      let accountKey: String
      let postKey: String
      let identity: Data
      let content: Data?
      let searchText: String
      let kinds: String
      let status: String
      let observedAt: Double
      let order: Int64
    }
    struct PolRow {
      let accountKey: String
      let retentionDays: Int
      let revision: String
      let changedAt: Double
    }

    var seqs: [SeqRow] = []
    var occs: [OccRow] = []
    var evts: [EvtRow] = []
    var hists: [HistRow] = []
    var pols: [PolRow] = []

    try source.read { conn in
      if tables.contains("ZSEENSEQUENCERECORD") {
        for r in try Row.fetchAll(
          conn, sql: "SELECT ZACCOUNTKEY, ZVALUE, ZLASTCLEANUP FROM ZSEENSEQUENCERECORD")
        {
          guard let ak: String = r["ZACCOUNTKEY"] else { continue }
          let lc: Double? = r["ZLASTCLEANUP"]
          seqs.append(SeqRow(accountKey: ak, value: r["ZVALUE"] ?? 0, lastCleanup: lc.map(toUnix)))
        }
      }
      if tables.contains("ZSEENRECORD") {
        for r in try Row.fetchAll(
          conn,
          sql: """
            SELECT ZKEY, ZACCOUNTKEY, ZPOSTKEY, ZOCCURRENCEDATA, ZLASTOBSERVEDAT,
                   ZOBSERVATIONORDER, ZEXPOSURES
            FROM ZSEENRECORD
            """)
        {
          guard let k: String = r["ZKEY"], let ak: String = r["ZACCOUNTKEY"],
            let pk: String = r["ZPOSTKEY"], let data: Data = r["ZOCCURRENCEDATA"],
            let ts: Double = r["ZLASTOBSERVEDAT"]
          else { continue }
          occs.append(
            OccRow(
              key: k, accountKey: ak, postKey: pk, data: data, lastObservedAt: toUnix(ts),
              order: r["ZOBSERVATIONORDER"] ?? 0, exposures: r["ZEXPOSURES"] ?? 1))
        }
      }
      if tables.contains("ZSEENEVENTRECORD") {
        for r in try Row.fetchAll(
          conn,
          sql: """
            SELECT ZEVENTID, ZACCOUNTKEY, ZOCCURRENCEKEY, ZOBSERVEDAT, ZOBSERVATIONORDER
            FROM ZSEENEVENTRECORD
            """)
        {
          guard let eid = toUUIDString(r["ZEVENTID"]), let ak: String = r["ZACCOUNTKEY"],
            let ok: String = r["ZOCCURRENCEKEY"], let ts: Double = r["ZOBSERVEDAT"]
          else { continue }
          evts.append(
            EvtRow(
              eventID: eid, accountKey: ak, occurrenceKey: ok, observedAt: toUnix(ts),
              order: r["ZOBSERVATIONORDER"] ?? 0))
        }
      }
      if tables.contains("ZREADINGHISTORYRECORD") {
        for r in try Row.fetchAll(
          conn,
          sql: """
            SELECT ZACCOUNTKEY, ZPOSTKEY, ZIDENTITY, ZCONTENT, ZSEARCHTEXT, ZKINDS,
                   ZSTATUS, ZOBSERVEDAT, ZOBSERVATIONORDER
            FROM ZREADINGHISTORYRECORD
            """)
        {
          guard let ak: String = r["ZACCOUNTKEY"], let pk: String = r["ZPOSTKEY"],
            let id: Data = r["ZIDENTITY"], let ts: Double = r["ZOBSERVEDAT"]
          else { continue }
          hists.append(
            HistRow(
              accountKey: ak, postKey: pk, identity: id, content: r["ZCONTENT"],
              searchText: r["ZSEARCHTEXT"] ?? "", kinds: r["ZKINDS"] ?? "|unknown|",
              status: r["ZSTATUS"] ?? "missing", observedAt: toUnix(ts),
              order: r["ZOBSERVATIONORDER"] ?? 0))
        }
      }
      if tables.contains("ZREADINGHISTORYPOLICYRECORD") {
        for r in try Row.fetchAll(
          conn,
          sql:
            "SELECT ZACCOUNTKEY, ZRETENTIONDAYS, ZREVISION, ZCHANGEDAT FROM ZREADINGHISTORYPOLICYRECORD"
        ) {
          guard let ak: String = r["ZACCOUNTKEY"] else { continue }
          let rev = toUUIDString(r["ZREVISION"]) ?? UUID().uuidString
          let ts: Double = r["ZCHANGEDAT"] ?? Date.distantPast.timeIntervalSinceReferenceDate
          pols.append(
            PolRow(
              accountKey: ak, retentionDays: r["ZRETENTIONDAYS"] ?? 90, revision: rev,
              changedAt: toUnix(ts)))
        }
      }
    }

    guard !(seqs.isEmpty && occs.isEmpty && evts.isEmpty && hists.isEmpty && pols.isEmpty) else {
      return
    }

    let dest = try shared(root: root)
    try dest.writeDurable { conn in
      for s in seqs {
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO seen_sequence (account_key, value, last_cleanup)
            VALUES (?, ?, ?)
            """,
          arguments: [s.accountKey, s.value, s.lastCleanup])
      }
      for o in occs {
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO seen_occurrence
              (key, account_key, post_key, occurrence_data, last_observed_at, observation_order, exposures)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
          arguments: [
            o.key, o.accountKey, o.postKey, o.data, o.lastObservedAt, o.order, o.exposures,
          ])
      }
      for e in evts {
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO seen_event
              (event_id, account_key, occurrence_key, observed_at, observation_order)
            VALUES (?, ?, ?, ?, ?)
            """,
          arguments: [e.eventID, e.accountKey, e.occurrenceKey, e.observedAt, e.order])
      }
      for h in hists {
        let norm = normalizeSearchText(h.searchText)
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO reading_history
              (account_key, post_key, identity, content, search_text, search_normalized,
               search_norm_version, kinds, status, observed_at, observation_order)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
          arguments: [
            h.accountKey, h.postKey, h.identity, h.content, h.searchText, norm,
            searchNormVersion, h.kinds, h.status, h.observedAt, h.order,
          ])
      }
      for p in pols {
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO reading_history_policy
              (account_key, retention_days, revision, changed_at)
            VALUES (?, ?, ?, ?)
            """,
          arguments: [p.accountKey, p.retentionDays, p.revision, p.changedAt])
      }
      let cSeq = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM seen_sequence") ?? 0
      let cOcc = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM seen_occurrence") ?? 0
      let cEvt = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM seen_event") ?? 0
      let cHist = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM reading_history") ?? 0
      let cPol = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM reading_history_policy") ?? 0
      guard cSeq >= seqs.count, cOcc >= occs.count, cEvt >= evts.count,
        cHist >= hists.count, cPol >= pols.count
      else { throw ReadingDatabaseError.migrationCountMismatch }
      try beforeCommit?()
      try conn.execute(
        sql: """
          INSERT OR REPLACE INTO reading_meta (key, int_value, text_value)
          VALUES ('migrated_from_swiftdata', 1, ?)
          """,
        arguments: [ISO8601DateFormatter().string(from: Date())])
    }
  }

  // MARK: - Pool lifecycle

  private static func rejectSymlink(_ url: URL) throws {
    let target = URL(fileURLWithPath: url.path, isDirectory: false)
    if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw ReadingDatabaseError.unsafePath
    }
  }

  private static func prepareDirectory(_ root: URL) throws {
    try rejectSymlink(root)
    let manager = FileManager.default
    if !manager.fileExists(atPath: root.path) {
      try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }
    #if os(iOS)
      try manager.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: root.path)
    #endif
  }

  private static func openPool(root: URL, databaseURL: URL) throws -> DatabasePool {
    try prepareDirectory(root)
    for suffix in ["", "-wal", "-shm"] {
      try rejectSymlink(URL(fileURLWithPath: databaseURL.path + suffix, isDirectory: false))
    }
    var config = Configuration()
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA secure_delete = ON")
      try db.execute(sql: "PRAGMA journal_size_limit = 8388608")
      try db.execute(sql: "PRAGMA foreign_keys = ON")
      try db.execute(sql: "PRAGMA busy_timeout = 5000")
      try db.execute(sql: "PRAGMA synchronous = NORMAL")
    }
    // Never auto-rebuild on corruption: let any SQLite error propagate with the file intact.
    let pool = try DatabasePool(path: databaseURL.path, configuration: config)
    let version: Int32 = try pool.read { db in
      try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }
    if version == schemaVersion { return pool }
    if version > schemaVersion {
      try? pool.close()
      throw ReadingDatabaseError.unsupportedSchemaVersion(version)
    }
    try pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
      try db.inTransaction(.immediate) {
        try createSchema(db)
        try db.execute(sql: "PRAGMA user_version = \(schemaVersion)")
        return .commit
      }
    }
    return pool
  }

  private static func createSchema(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE IF NOT EXISTS reading_meta (
          key TEXT PRIMARY KEY NOT NULL,
          int_value INTEGER NOT NULL DEFAULT 0,
          text_value TEXT
        );

        CREATE TABLE IF NOT EXISTS account_fence (
          account_key TEXT PRIMARY KEY NOT NULL,
          retired_generation INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS seen_sequence (
          account_key TEXT PRIMARY KEY NOT NULL,
          value INTEGER NOT NULL DEFAULT 0,
          last_cleanup REAL
        );

        CREATE TABLE IF NOT EXISTS seen_occurrence (
          key TEXT PRIMARY KEY NOT NULL,
          account_key TEXT NOT NULL,
          post_key TEXT NOT NULL,
          occurrence_data BLOB NOT NULL,
          last_observed_at REAL NOT NULL,
          observation_order INTEGER NOT NULL,
          exposures INTEGER NOT NULL DEFAULT 1
        );
        CREATE INDEX IF NOT EXISTS idx_seen_occ_account_order
          ON seen_occurrence (account_key, observation_order DESC, post_key, key);
        CREATE INDEX IF NOT EXISTS idx_seen_occ_account_time
          ON seen_occurrence (account_key, last_observed_at);

        CREATE TABLE IF NOT EXISTS seen_event (
          event_id TEXT PRIMARY KEY NOT NULL,
          account_key TEXT NOT NULL,
          occurrence_key TEXT NOT NULL,
          observed_at REAL NOT NULL,
          observation_order INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_seen_evt_account_time
          ON seen_event (account_key, observed_at);
        CREATE INDEX IF NOT EXISTS idx_seen_evt_account_order
          ON seen_event (account_key, observation_order DESC);

        CREATE TABLE IF NOT EXISTS reading_history (
          account_key TEXT NOT NULL,
          post_key TEXT NOT NULL,
          identity BLOB NOT NULL,
          content BLOB,
          search_text TEXT NOT NULL DEFAULT '',
          search_normalized TEXT NOT NULL DEFAULT '',
          search_norm_version INTEGER NOT NULL DEFAULT 1,
          kinds TEXT NOT NULL DEFAULT '|unknown|',
          status TEXT NOT NULL DEFAULT 'missing',
          observed_at REAL NOT NULL,
          observation_order INTEGER NOT NULL,
          PRIMARY KEY (account_key, post_key)
        );
        CREATE INDEX IF NOT EXISTS idx_history_account_order
          ON reading_history (account_key, observation_order DESC);
        CREATE INDEX IF NOT EXISTS idx_history_account_time
          ON reading_history (account_key, observed_at);

        CREATE TABLE IF NOT EXISTS reading_history_policy (
          account_key TEXT PRIMARY KEY NOT NULL,
          retention_days INTEGER NOT NULL DEFAULT 90,
          revision TEXT NOT NULL,
          changed_at REAL NOT NULL
        );
        """)
  }

  // MARK: - Internal helpers for reading persistence tests (including in-memory stores)

  struct RawHistorySnapshot: Sendable {
    let postKey: String
    let status: String
    let hasContent: Bool
    let searchText: String
    let kinds: String
  }

  func insertRawHistoryRow(
    accountKey: String, postKey: String, identity: Data, content: Data? = nil,
    searchText: String = "", kinds: String = "|unknown|", status: String = "missing",
    observedAt: Date, observationOrder: Int64
  ) throws {
    let norm = Self.normalizeSearchText(searchText)
    try write { conn in
      try conn.execute(
        sql: """
          INSERT OR REPLACE INTO reading_history
            (account_key, post_key, identity, content, search_text, search_normalized,
             search_norm_version, kinds, status, observed_at, observation_order)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          accountKey, postKey, identity, content, searchText, norm, Self.searchNormVersion,
          kinds, status, observedAt.timeIntervalSince1970, observationOrder,
        ])
    }
  }

  func seedRawHistoryRows(
    accountKey: String, prefix: String, orders: ClosedRange<Int>,
    deletedOrders: Set<Int>, encodedSummary: Data, observedAt: Date
  ) throws {
    let encoder = JSONEncoder()
    let ts = observedAt.timeIntervalSince1970
    try write { conn in
      for order in orders {
        let postID = "\(prefix)-\(order)"
        let identity = try encoder.encode(PostIdentity(postID: postID))
        let isDeleted = deletedOrders.contains(order)
        try conn.execute(
          sql: """
            INSERT OR REPLACE INTO reading_history
              (account_key, post_key, identity, content, search_text, search_normalized,
               search_norm_version, kinds, status, observed_at, observation_order)
            VALUES (?, ?, ?, ?, '', '', ?, '|text|', ?, ?, ?)
            """,
          arguments: [
            accountKey, "x:\(postID)", identity, isDeleted ? nil : encodedSummary,
            Self.searchNormVersion, isDeleted ? "deleted" : "saved", ts, Int64(order),
          ])
      }
    }
  }

  func historyRowCount(accountKey: String) throws -> Int {
    try read { conn in
      try Int.fetchOne(
        conn, sql: "SELECT COUNT(*) FROM reading_history WHERE account_key = ?",
        arguments: [accountKey]) ?? 0
    }
  }

  func rawHistoryRows(accountKey: String) throws -> [String: RawHistorySnapshot] {
    try read { conn in
      let rows = try Row.fetchAll(
        conn,
        sql:
          "SELECT post_key, status, content, search_text, kinds FROM reading_history WHERE account_key = ?",
        arguments: [accountKey])
      var result: [String: RawHistorySnapshot] = [:]
      for r in rows {
        let pk: String = r["post_key"]
        let content: Data? = r["content"]
        result[pk] = RawHistorySnapshot(
          postKey: pk, status: r["status"], hasContent: content != nil,
          searchText: r["search_text"], kinds: r["kinds"])
      }
      return result
    }
  }

  func setSeenSequence(accountKey: String, value: Int64) throws {
    try write { conn in
      try conn.execute(
        sql: """
          INSERT INTO seen_sequence (account_key, value, last_cleanup)
          VALUES (?, ?, NULL)
          ON CONFLICT(account_key) DO UPDATE SET value = excluded.value
          """,
        arguments: [accountKey, value])
    }
  }

  func deleteReadingMetadata(accountKey: String) throws {
    try write { conn in
      try conn.execute(
        sql: "DELETE FROM seen_sequence WHERE account_key = ?", arguments: [accountKey])
      try conn.execute(
        sql: "DELETE FROM reading_history_policy WHERE account_key = ?", arguments: [accountKey])
    }
  }

  func fetchInt(_ sql: String) throws -> Int? {
    try read { conn in try Int.fetchOne(conn, sql: sql) }
  }
}

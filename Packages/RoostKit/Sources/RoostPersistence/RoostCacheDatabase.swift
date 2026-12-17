package import Foundation
internal import GRDB
import RoostDiagnostics
package import RoostIdentity
import RoostMedia
import Synchronization

enum CacheDatabaseError: Error, Sendable {
  case unsafePath
  case checkpointBlocked
  case missingTransactionResult
}

/// Process-wide SQLite connection pool registry for `Caches/Roost/roost-cache.sqlite`.
///
/// Only `RoostPersistence` imports GRDB; all external callers interact through existing domain
/// ports. Every pool uses WAL mode, `secure_delete=ON`, `PRAGMA user_version` schema versioning
/// (no GRDB metadata tables), and a single registry owner per standardized cache root path so
/// startup recovery, runtime stores, and corruption rebuilds never hold conflicting pools.
package final class RoostCacheDatabase: Sendable {
  static let fileName = "roost-cache.sqlite"
  static let schemaVersion: Int32 = 1
  static let legacyTranslationDirectory = "translations-v1"
  static let legacyMediaLayoutDirectory = "roost-media-layout-v1"
  static let legacyTimelineDirectory = "roost-timelines-v1"
  static let timelinePagesDirectory = "roost-timeline-pages-v1"

  private static let registry = Mutex<[String: RoostCacheDatabase]>([:])

  let root: URL
  let databaseURL: URL
  private let poolLock: Mutex<DatabasePool?>
  private let rebuildCountLock = Mutex<UInt64>(0)

  var rebuildGeneration: UInt64 { rebuildCountLock.withLock { $0 } }

  private init(root: URL, databaseURL: URL, pool: DatabasePool) {
    self.root = root
    self.databaseURL = databaseURL
    self.poolLock = Mutex(pool)
  }

  /// Returns the single shared database handle for `root`, opening or rebuilding on corruption.
  static func shared(root: URL) throws -> RoostCacheDatabase {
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
      let pool = try openOrRebuildPool(root: standardized, databaseURL: dbURL)
      let instance = RoostCacheDatabase(root: standardized, databaseURL: dbURL, pool: pool)
      map[key] = instance
      return instance
    }
  }

  /// Returns the shared handle only if the SQLite file already exists on disk (or is open).
  static func existing(root: URL) throws -> RoostCacheDatabase? {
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

  /// Closes and removes the pool for `root` from the registry. Used by tests simulating restarts.
  package static func close(root: URL) {
    let key = root.standardizedFileURL.path
    let removed = registry.withLock { $0.removeValue(forKey: key) }
    removed?.close()
  }

  /// Runs a raw SQL statement against the cache DB under `root` (cross-platform test helper).
  package static func executeSQL(root: URL, _ sql: String) throws {
    let db = try shared(root: root)
    try db.write { conn in try conn.execute(sql: sql) }
  }

  /// Runs a raw SQL statement against an arbitrary SQLite file (cross-platform test helper).
  package static func executeSQLFile(at url: URL, _ sql: String) throws {
    let queue = try DatabaseQueue(path: url.path)
    defer { try? queue.close() }
    try queue.write { conn in try conn.execute(sql: sql) }
  }

  private var isOpen: Bool {
    poolLock.withLock { $0 != nil }
  }

  func close() {
    let pool = poolLock.withLock { value -> DatabasePool? in
      let current = value
      value = nil
      return current
    }
    try? pool?.close()
  }

  private func currentPool() throws -> DatabasePool {
    if let pool = poolLock.withLock({ $0 }) {
      return pool
    }
    return try Self.registry.withLock { map in
      let pool = try Self.openOrRebuildPool(root: root, databaseURL: databaseURL)
      poolLock.withLock { $0 = pool }
      map[root.path] = self
      return pool
    }
  }

  private func rebuildAfterCorruption() throws -> DatabasePool {
    try Self.registry.withLock { map in
      let old = poolLock.withLock { value -> DatabasePool? in
        let current = value
        value = nil
        return current
      }
      try? old?.close()
      try Self.removeDatabaseFiles(databaseURL: databaseURL)
      let fresh = try Self.openPool(root: root, databaseURL: databaseURL)
      poolLock.withLock { $0 = fresh }
      rebuildCountLock.withLock { $0 &+= 1 }
      map[root.path] = self
      return fresh
    }
  }

  /// Executes a short read transaction. Callers must NOT decode large JSON payloads or suspend
  /// inside `block`; read raw values, exit the transaction, then decode outside.
  func read<T>(_ block: (Database) throws -> T) throws -> T {
    let pool = try currentPool()
    do {
      return try pool.read(block)
    } catch  where Self.isCorruptionError(error) {
      let fresh = try rebuildAfterCorruption()
      return try fresh.read(block)
    }
  }

  /// Executes a disposable-cache write transaction with `synchronous = NORMAL`.
  func write<T>(_ block: (Database) throws -> T) throws -> T {
    let pool = try currentPool()
    do {
      return try pool.write(block)
    } catch  where Self.isCorruptionError(error) {
      let fresh = try rebuildAfterCorruption()
      return try fresh.write(block)
    }
  }

  /// Executes a durable write transaction with `synchronous = FULL` (used for account removal
  /// and confirmed timeline facts), restoring `synchronous = NORMAL` afterward.
  func writeDurable<T>(_ block: (Database) throws -> T) throws -> T {
    let pool = try currentPool()
    do {
      return try Self.executeDurable(on: pool, block)
    } catch  where Self.isCorruptionError(error) {
      let fresh = try rebuildAfterCorruption()
      return try Self.executeDurable(on: fresh, block)
    }
  }

  private static func executeDurable<T>(on pool: DatabasePool, _ block: (Database) throws -> T)
    throws -> T
  {
    try pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA synchronous = FULL")
      defer { try? db.execute(sql: "PRAGMA synchronous = NORMAL") }
      var result: T?
      try db.inTransaction(.immediate) {
        result = try block(db)
        return .commit
      }
      guard let value = result else { throw CacheDatabaseError.missingTransactionResult }
      return value
    }
  }

  /// Truncates the WAL file so deleted plaintext is purged from both main DB and WAL.
  func checkpointTruncate() throws {
    let pool = try currentPool()
    try pool.writeWithoutTransaction { db in
      let row = try Row.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      let busy: Int = row?[0] ?? 1
      guard busy == 0 else { throw CacheDatabaseError.checkpointBlocked }
    }
  }

  /// Returns free pages to the filesystem after bulk cache deletion.
  func incrementalVacuum() {
    guard let pool = try? currentPool() else { return }
    try? pool.writeWithoutTransaction { db in
      try db.execute(sql: "PRAGMA incremental_vacuum")
    }
  }

  private static func mediaNamespace(_ scope: MediaCacheScope) -> String {
    MediaByteKey(scope: scope, resource: "", variant: "").namespaceDigest
  }

  /// Step 2 of the reentrant cross-database account removal protocol.
  /// Opens the cache database directly by path (independent of registered cleaners), records the
  /// temporary removal fence for `account`, deletes all rows belonging to `account` in one
  /// `synchronous = FULL` transaction, and truncates the WAL. If the cache database is corrupt,
  /// removes the entire file group and treats the step as complete.
  package static func removeAccount(
    root: URL, account: AccountID, retiredGeneration: UInt64
  ) throws {
    let standardized = root.standardizedFileURL
    let dbURL = standardized.appendingPathComponent(fileName, isDirectory: false)
    let accountKey = account.storageKey
    let mediaNS = mediaNamespace(.account(account))
    do {
      guard let db = try existing(root: standardized) else { return }
      try db.writeDurable { conn in
        try conn.execute(
          sql: """
            INSERT INTO account_fence (account_key, retired_generation)
            VALUES (?, ?)
            ON CONFLICT(account_key) DO UPDATE SET
              retired_generation = MAX(account_fence.retired_generation, excluded.retired_generation)
            """,
          arguments: [accountKey, Int64(bitPattern: retiredGeneration)])
        try conn.execute(
          sql: "DELETE FROM translation WHERE account_key = ?", arguments: [accountKey])
        try conn.execute(
          sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [accountKey])
        try conn.execute(sql: "DELETE FROM media_entry WHERE namespace = ?", arguments: [mediaNS])
        try conn.execute(sql: "DELETE FROM media_blob WHERE namespace = ?", arguments: [mediaNS])
        try conn.execute(
          sql: "DELETE FROM timeline_fact WHERE account_key = ?", arguments: [accountKey])
        try conn.execute(
          sql: "DELETE FROM timeline_page WHERE account_key = ?", arguments: [accountKey])
        try conn.execute(
          sql: "DELETE FROM timeline_page_entity WHERE account_key = ?", arguments: [accountKey])
      }
      db.incrementalVacuum()
      try db.checkpointTruncate()
    } catch  where isCorruptionError(error) {
      close(root: standardized)
      try removeDatabaseFiles(databaseURL: dbURL)
    }
  }

  /// Clears the temporary removal fence after the main database account row has been deleted
  /// (or when a user re-logs in), preventing a same-ID returning session starting at generation 1
  /// from being blocked.
  package static func clearAccountFence(root: URL, account: AccountID) throws {
    guard let db = try existing(root: root) else { return }
    try db.write { conn in
      try conn.execute(
        sql: "DELETE FROM account_fence WHERE account_key = ?",
        arguments: [account.storageKey])
    }
  }

  /// Returns `true` when `account` currently has an active removal fence blocking `generation`.
  static func isFenced(_ db: Database, accountKey: String, generation: UInt64) throws -> Bool {
    guard
      let retired: Int64 = try Int64.fetchOne(
        db, sql: "SELECT retired_generation FROM account_fence WHERE account_key = ?",
        arguments: [accountKey])
    else { return false }
    return generation <= UInt64(bitPattern: retired)
  }

  /// Complement sweep removing cache rows for any account not in `retainedAccounts`, and pruning
  /// stale `account_fence` entries not in `pendingRemovalAccounts`.
  package static func retainAccounts(
    root: URL, retainedAccounts: Set<AccountID>, pendingRemovalAccounts: Set<AccountID> = []
  ) throws {
    guard let db = try existing(root: root) else { return }
    let keptKeys = Set(retainedAccounts.map(\.storageKey))
    let pendingKeys = Set(pendingRemovalAccounts.map(\.storageKey))
    let keptNamespaces = Set(retainedAccounts.map { mediaNamespace(.account($0)) })
      .union([mediaNamespace(.publicResource)])
    var deletedAny = false
    try db.writeDurable { conn in
      let translationKeys = try String.fetchAll(
        conn, sql: "SELECT DISTINCT account_key FROM translation")
      for key in translationKeys where !keptKeys.contains(key) {
        try conn.execute(sql: "DELETE FROM translation WHERE account_key = ?", arguments: [key])
        deletedAny = true
      }
      let layoutScopes = try String.fetchAll(
        conn, sql: "SELECT DISTINCT scope_key FROM media_layout")
      for scope in layoutScopes where scope != "public" && !keptKeys.contains(scope) {
        try conn.execute(sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [scope])
        deletedAny = true
      }
      let mediaNamespaces = try String.fetchAll(
        conn,
        sql:
          "SELECT DISTINCT namespace FROM media_entry UNION SELECT DISTINCT namespace FROM media_blob"
      )
      for ns in mediaNamespaces where !keptNamespaces.contains(ns) {
        try conn.execute(sql: "DELETE FROM media_entry WHERE namespace = ?", arguments: [ns])
        try conn.execute(sql: "DELETE FROM media_blob WHERE namespace = ?", arguments: [ns])
        deletedAny = true
      }
      let timelineKeys = try String.fetchAll(
        conn,
        sql: """
          SELECT DISTINCT account_key FROM timeline_fact
          UNION SELECT DISTINCT account_key FROM timeline_page
          UNION SELECT DISTINCT account_key FROM timeline_page_entity
          """)
      for key in timelineKeys where !keptKeys.contains(key) {
        try conn.execute(sql: "DELETE FROM timeline_fact WHERE account_key = ?", arguments: [key])
        try conn.execute(sql: "DELETE FROM timeline_page WHERE account_key = ?", arguments: [key])
        try conn.execute(
          sql: "DELETE FROM timeline_page_entity WHERE account_key = ?", arguments: [key])
        deletedAny = true
      }
      let fenceKeys = try String.fetchAll(conn, sql: "SELECT account_key FROM account_fence")
      for key in fenceKeys where !pendingKeys.contains(key) {
        try conn.execute(sql: "DELETE FROM account_fence WHERE account_key = ?", arguments: [key])
        deletedAny = true
      }
    }
    if deletedAny {
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  /// Removes only `account`'s timeline rows from an existing cache database (used when
  /// `TimelineFileCache.removeAccountDirectoryOnDisk` or `clear(account:)` runs standalone).
  static func removeTimelineAccount(root: URL, account: AccountID) throws {
    let standardized = root.standardizedFileURL
    let dbURL = standardized.appendingPathComponent(fileName, isDirectory: false)
    let accountKey = account.storageKey
    do {
      guard let db = try existing(root: standardized) else { return }
      var deleted = false
      try db.write { conn in
        for table in ["timeline_fact", "timeline_page", "timeline_page_entity"] {
          try conn.execute(
            sql: "DELETE FROM \(table) WHERE account_key = ?", arguments: [accountKey])
          if conn.changesCount > 0 { deleted = true }
        }
      }
      if deleted {
        db.incrementalVacuum()
        try db.checkpointTruncate()
      }
    } catch  where isCorruptionError(error) {
      close(root: standardized)
      try removeDatabaseFiles(databaseURL: dbURL)
    }
  }

  /// Removes timeline rows for any account not in `retainedAccounts` (without touching other
  /// cache subsystems or active removal fences).
  static func retainTimelineAccounts(root: URL, retainedAccounts: Set<AccountID>) throws {
    guard let db = try existing(root: root) else { return }
    let keptKeys = Set(retainedAccounts.map(\.storageKey))
    var deleted = false
    try db.write { conn in
      let keys = try String.fetchAll(
        conn,
        sql: """
          SELECT DISTINCT account_key FROM timeline_fact
          UNION SELECT DISTINCT account_key FROM timeline_page
          UNION SELECT DISTINCT account_key FROM timeline_page_entity
          """)
      for key in keys where !keptKeys.contains(key) {
        try conn.execute(sql: "DELETE FROM timeline_fact WHERE account_key = ?", arguments: [key])
        try conn.execute(sql: "DELETE FROM timeline_page WHERE account_key = ?", arguments: [key])
        try conn.execute(
          sql: "DELETE FROM timeline_page_entity WHERE account_key = ?", arguments: [key])
        deleted = true
      }
    }
    if deleted {
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  /// Removes a legacy cache directory on cutover. Rejects symlinks; throws on failure so callers
  /// can retry on the next launch.
  package static func removeLegacyDirectoryIfPresent(_ url: URL) throws {
    try rejectSymlink(url)
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try FileManager.default.removeItem(at: url)
  }

  static func isCorruptionError(_ error: any Error) -> Bool {
    guard let dbError = error as? DatabaseError else { return false }
    let primary = dbError.resultCode.rawValue & 0xFF
    return primary == 11 || primary == 26
  }

  static func rejectSymlink(_ url: URL) throws {
    let target = URL(fileURLWithPath: url.path, isDirectory: false)
    if (try? target.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw CacheDatabaseError.unsafePath
    }
  }

  private static func databaseCompanionURLs(for databaseURL: URL) -> [URL] {
    [
      databaseURL,
      URL(fileURLWithPath: databaseURL.path + "-wal", isDirectory: false),
      URL(fileURLWithPath: databaseURL.path + "-shm", isDirectory: false),
    ]
  }

  private static func removeDatabaseFiles(databaseURL: URL) throws {
    let manager = FileManager.default
    for url in databaseCompanionURLs(for: databaseURL) {
      try rejectSymlink(url)
      if manager.fileExists(atPath: url.path) {
        try manager.removeItem(at: url)
      }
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
    var mutable = root
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? mutable.setResourceValues(values)
  }

  private static func openOrRebuildPool(root: URL, databaseURL: URL) throws -> DatabasePool {
    do {
      return try openPool(root: root, databaseURL: databaseURL)
    } catch  where isCorruptionError(error) {
      try removeDatabaseFiles(databaseURL: databaseURL)
      return try openPool(root: root, databaseURL: databaseURL)
    }
  }

  private static let sqliteHeaderMagic = Data("SQLite format 3\0".utf8)

  private static func openPool(root: URL, databaseURL: URL) throws -> DatabasePool {
    try prepareDirectory(root)
    for url in databaseCompanionURLs(for: databaseURL) {
      try rejectSymlink(url)
    }
    if FileManager.default.fileExists(atPath: databaseURL.path),
      let attrs = try? FileManager.default.attributesOfItem(atPath: databaseURL.path),
      let size = (attrs[.size] as? NSNumber)?.intValue, size > 0
    {
      let handle = try FileHandle(forReadingFrom: databaseURL)
      let header = (try? handle.read(upToCount: sqliteHeaderMagic.count)) ?? Data()
      try? handle.close()
      if header != sqliteHeaderMagic {
        try removeDatabaseFiles(databaseURL: databaseURL)
      }
    }
    var config = Configuration()
    config.prepareDatabase { db in
      try db.execute(sql: "PRAGMA secure_delete = ON")
      try db.execute(sql: "PRAGMA journal_size_limit = 8388608")
      try db.execute(sql: "PRAGMA foreign_keys = ON")
      try db.execute(sql: "PRAGMA busy_timeout = 5000")
      try db.execute(sql: "PRAGMA synchronous = NORMAL")
    }
    let pool = try DatabasePool(path: databaseURL.path, configuration: config)
    let version: Int32 = try pool.read { db in
      try Int32.fetchOne(db, sql: "PRAGMA user_version") ?? 0
    }
    if version == schemaVersion {
      return pool
    }
    if version != 0 {
      try? pool.close()
      try removeDatabaseFiles(databaseURL: databaseURL)
      return try openPool(root: root, databaseURL: databaseURL)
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
        CREATE TABLE IF NOT EXISTS account_fence (
          account_key TEXT PRIMARY KEY NOT NULL,
          retired_generation INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS cache_meta (
          key TEXT PRIMARY KEY NOT NULL,
          int_value INTEGER NOT NULL DEFAULT 0,
          date_value REAL
        );

        CREATE TABLE IF NOT EXISTS translation (
          key_digest TEXT PRIMARY KEY NOT NULL,
          account_key TEXT NOT NULL,
          session_generation INTEGER NOT NULL,
          provider_key TEXT NOT NULL,
          byte_count INTEGER NOT NULL,
          stored_at REAL NOT NULL,
          last_accessed_at REAL NOT NULL,
          access_order INTEGER NOT NULL,
          payload BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_translation_account ON translation (account_key);
        CREATE INDEX IF NOT EXISTS idx_translation_provider ON translation (provider_key);
        CREATE INDEX IF NOT EXISTS idx_translation_order ON translation (access_order, key_digest);
        CREATE INDEX IF NOT EXISTS idx_translation_stored ON translation (stored_at);

        CREATE TABLE IF NOT EXISTS media_layout (
          scope_key TEXT NOT NULL,
          resource_digest TEXT NOT NULL,
          width INTEGER NOT NULL,
          height INTEGER NOT NULL,
          updated_at REAL NOT NULL,
          PRIMARY KEY (scope_key, resource_digest)
        );
        CREATE INDEX IF NOT EXISTS idx_media_layout_order
          ON media_layout (scope_key, updated_at, resource_digest);

        CREATE TABLE IF NOT EXISTS media_blob (
          namespace TEXT NOT NULL,
          content_hash TEXT NOT NULL,
          byte_count INTEGER NOT NULL,
          ref_count INTEGER NOT NULL,
          PRIMARY KEY (namespace, content_hash)
        );

        CREATE TABLE IF NOT EXISTS media_entry (
          key_digest TEXT PRIMARY KEY NOT NULL,
          namespace TEXT NOT NULL,
          content_hash TEXT NOT NULL,
          byte_count INTEGER NOT NULL,
          stored_at REAL NOT NULL,
          expires_at REAL NOT NULL,
          access_order INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_media_entry_namespace ON media_entry (namespace);
        CREATE INDEX IF NOT EXISTS idx_media_entry_order ON media_entry (access_order, key_digest);
        CREATE INDEX IF NOT EXISTS idx_media_entry_stored ON media_entry (stored_at);

        CREATE TABLE IF NOT EXISTS timeline_fact (
          account_key TEXT NOT NULL,
          category TEXT NOT NULL,
          object_id TEXT NOT NULL,
          revision INTEGER NOT NULL,
          updated_at REAL NOT NULL,
          payload BLOB NOT NULL,
          PRIMARY KEY (account_key, category, object_id)
        );
        CREATE INDEX IF NOT EXISTS idx_timeline_fact_account_rev
          ON timeline_fact (account_key, revision);

        CREATE TABLE IF NOT EXISTS timeline_page (
          account_key TEXT NOT NULL,
          query_digest TEXT NOT NULL,
          body_digest TEXT NOT NULL,
          byte_count INTEGER NOT NULL,
          format_version INTEGER NOT NULL,
          saved_at REAL NOT NULL,
          accessed_at REAL NOT NULL,
          overlay_revision INTEGER NOT NULL,
          viewport_payload BLOB,
          meta_payload BLOB,
          PRIMARY KEY (account_key, query_digest)
        );
        CREATE INDEX IF NOT EXISTS idx_timeline_page_accessed ON timeline_page (accessed_at);
        CREATE INDEX IF NOT EXISTS idx_timeline_page_body ON timeline_page (account_key, body_digest);

        CREATE TABLE IF NOT EXISTS timeline_page_entity (
          account_key TEXT NOT NULL,
          query_digest TEXT NOT NULL,
          entity_kind TEXT NOT NULL,
          entity_key TEXT NOT NULL,
          PRIMARY KEY (account_key, query_digest, entity_kind, entity_key)
        );
        CREATE INDEX IF NOT EXISTS idx_timeline_page_entity_lookup
          ON timeline_page_entity (account_key, entity_kind, entity_key);
        """)
  }
}

import CryptoKit
public import Foundation
internal import GRDB
public import RoostDomain
public import RoostIdentity

/// Bounded, persistent on-device translation cache stored in `roost-cache.sqlite`.
///
/// Enforces count, byte, per-entry byte, and retention limits; removes legacy `translations-v1`
/// JSON shards on cutover; honors `account_fence` during account removal; and truncates the WAL
/// after clearing or removing entries so deleted plaintext does not remain in the database files.
public actor PersistentTranslationCache: TranslationCaching {
  public struct Policy: Sendable, Equatable {
    public let maxEntries: Int
    public let maxBytes: Int
    public let maxEntryBytes: Int
    public let retention: TimeInterval
    public init(
      maxEntries: Int = 2_000,
      maxBytes: Int = 8 * 1_024 * 1_024,
      maxEntryBytes: Int = 128 * 1_024,
      retention: TimeInterval = 30 * 24 * 60 * 60
    ) {
      self.maxEntries = maxEntries
      self.maxBytes = maxBytes
      self.maxEntryBytes = maxEntryBytes
      self.retention = retention
    }
  }

  private let root: URL
  private let legacyDirectory: URL
  private let policy: Policy
  private var legacyCleaned = false

  public init(root: URL, policy: Policy = Policy()) {
    self.root = root.standardizedFileURL
    self.legacyDirectory = self.root.appendingPathComponent(
      RoostCacheDatabase.legacyTranslationDirectory, isDirectory: true)
    self.policy = policy
  }

  private static func keyDigest(for key: TranslationCacheKey) -> String {
    let material =
      "\(key.owner.id.provider.rawValue)\0\(key.owner.id.userID)\0\(key.owner.sessionGeneration)"
      + "\0\(key.post.provider.rawValue)\0\(key.post.postID)\0\(key.sourceRevision)"
      + "\0\(key.target)\0\(key.providerKey)\0\(key.configurationFingerprint)"
    return Data(material.utf8).sha256Hex
  }

  private func removeLegacyIfNeeded() {
    guard !legacyCleaned else { return }
    do {
      try RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDirectory)
      legacyCleaned = true
    } catch {
      // Retry on next access/launch if removal fails (e.g. symlink or transient I/O).
    }
  }

  private func openExisting() -> RoostCacheDatabase? {
    removeLegacyIfNeeded()
    return try? RoostCacheDatabase.existing(root: root)
  }

  private func openOrCreate() -> RoostCacheDatabase? {
    removeLegacyIfNeeded()
    return try? RoostCacheDatabase.shared(root: root)
  }

  private func isValidAge(_ age: TimeInterval) -> Bool {
    age.isFinite && age >= 0 && age <= policy.retention
  }

  public func read(_ key: TranslationCacheKey) async -> Translation? {
    let now = Date()
    let nowTs = now.timeIntervalSince1970
    guard let db = openExisting() else { return nil }
    let digest = Self.keyDigest(for: key)
    let raw: (payload: Data, storedAt: Double)? = try? db.read { conn in
      guard
        let row = try Row.fetchOne(
          conn,
          sql: "SELECT payload, stored_at FROM translation WHERE key_digest = ?",
          arguments: [digest])
      else { return nil }
      return (row["payload"], row["stored_at"])
    }
    guard let raw else { return nil }
    guard isValidAge(nowTs - raw.storedAt),
      let decoded = try? JSONDecoder().decode(Translation.self, from: raw.payload),
      decoded.applies(to: key.sourceRevision)
    else {
      _ = try? db.write { conn in
        try conn.execute(sql: "DELETE FROM translation WHERE key_digest = ?", arguments: [digest])
      }
      return nil
    }
    _ = try? db.write { conn in
      let nextOrder = try Self.nextAccessOrder(conn)
      try conn.execute(
        sql: """
          UPDATE translation
          SET last_accessed_at = ?, access_order = ?
          WHERE key_digest = ?
          """,
        arguments: [nowTs, nextOrder, digest])
    }
    return decoded
  }

  public func write(_ translation: Translation, for key: TranslationCacheKey) async {
    let now = Date()
    let nowTs = now.timeIntervalSince1970
    guard translation.applies(to: key.sourceRevision), policy.maxEntries > 0, policy.maxBytes > 0
    else { return }
    guard let payload = try? JSONEncoder().encode(translation) else { return }
    let byteCount = payload.count
    guard byteCount <= policy.maxEntryBytes, byteCount <= policy.maxBytes else { return }
    guard let db = openOrCreate() else { return }
    let digest = Self.keyDigest(for: key)
    let accountKey = key.owner.id.storageKey
    let generation = key.owner.sessionGeneration
    let maxEntries = policy.maxEntries
    let maxBytes = policy.maxBytes
    let retention = policy.retention
    _ = try? db.write { conn in
      if try RoostCacheDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
        return
      }
      let nextOrder = try Self.nextAccessOrder(conn)
      try conn.execute(
        sql: """
          INSERT INTO translation (
            key_digest, account_key, session_generation, provider_key,
            byte_count, stored_at, last_accessed_at, access_order, payload
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(key_digest) DO UPDATE SET
            account_key = excluded.account_key,
            session_generation = excluded.session_generation,
            provider_key = excluded.provider_key,
            byte_count = excluded.byte_count,
            stored_at = excluded.stored_at,
            last_accessed_at = excluded.last_accessed_at,
            access_order = excluded.access_order,
            payload = excluded.payload
          """,
        arguments: [
          digest, accountKey, Int64(bitPattern: generation), key.providerKey,
          byteCount, nowTs, nowTs, nextOrder, payload,
        ])
      try Self.pruneAndEvict(
        conn, nowTs: nowTs, retention: retention, maxEntries: maxEntries, maxBytes: maxBytes)
    }
  }

  public func clear(providerKey: String) async {
    guard let db = openExisting() else { return }
    let deleted =
      (try? db.write { conn -> Int in
        try conn.execute(
          sql: "DELETE FROM translation WHERE provider_key = ?", arguments: [providerKey])
        return conn.changesCount
      }) ?? 0
    if deleted > 0 {
      db.incrementalVacuum()
      try? db.checkpointTruncate()
    }
  }

  public func clearAll() async {
    removeLegacyIfNeeded()
    guard let db = openExisting() else { return }
    let deleted =
      (try? db.write { conn -> Int in
        try conn.execute(sql: "DELETE FROM translation")
        return conn.changesCount
      }) ?? 0
    if deleted > 0 {
      db.incrementalVacuum()
      try? db.checkpointTruncate()
    }
  }

  public func removeAccount(_ account: AccountID) async {
    guard let db = openExisting() else { return }
    let deleted =
      (try? db.write { conn -> Int in
        try conn.execute(
          sql: "DELETE FROM translation WHERE account_key = ?", arguments: [account.storageKey])
        return conn.changesCount
      }) ?? 0
    if deleted > 0 {
      db.incrementalVacuum()
      try? db.checkpointTruncate()
    }
  }

  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    removeLegacyIfNeeded()
    guard let db = try RoostCacheDatabase.existing(root: root) else { return }
    let kept = Set(accounts.map(\.storageKey))
    let deleted = try db.write { conn -> Int in
      let allKeys = try String.fetchAll(conn, sql: "SELECT DISTINCT account_key FROM translation")
      var count = 0
      for key in allKeys where !kept.contains(key) {
        try conn.execute(sql: "DELETE FROM translation WHERE account_key = ?", arguments: [key])
        count += conn.changesCount
      }
      return count
    }
    if deleted > 0 {
      db.incrementalVacuum()
      try db.checkpointTruncate()
    }
  }

  public func cleanup(now: Date = Date()) async {
    guard let db = openExisting() else { return }
    let nowTs = now.timeIntervalSince1970
    let retention = policy.retention
    let maxEntries = policy.maxEntries
    let maxBytes = policy.maxBytes
    let deleted =
      (try? db.write { conn -> Int in
        try Self.pruneAndEvict(
          conn, nowTs: nowTs, retention: retention, maxEntries: maxEntries, maxBytes: maxBytes)
      }) ?? 0
    if deleted > 0 {
      db.incrementalVacuum()
    }
  }

  /// Reports the logical sum of stored translation payload bytes.
  public func storedBytes() async -> Int? {
    do {
      try RoostCacheDatabase.rejectSymlink(root)
      try RoostCacheDatabase.rejectSymlink(legacyDirectory)
      guard let db = try RoostCacheDatabase.existing(root: root) else { return 0 }
      return try db.read { conn in
        try Int.fetchOne(conn, sql: "SELECT COALESCE(SUM(byte_count), 0) FROM translation") ?? 0
      }
    } catch {
      return nil
    }
  }

  public func entryCount(providerKey: String? = nil) async -> Int {
    guard let db = openExisting() else { return 0 }
    let nowTs = Date().timeIntervalSince1970
    let cutoff = nowTs - policy.retention
    return
      (try? db.read { conn in
        if let providerKey {
          return try Int.fetchOne(
            conn,
            sql: """
              SELECT COUNT(*) FROM translation
              WHERE provider_key = ? AND stored_at >= ? AND stored_at <= ?
              """,
            arguments: [providerKey, cutoff, nowTs]) ?? 0
        }
        return try Int.fetchOne(
          conn,
          sql: "SELECT COUNT(*) FROM translation WHERE stored_at >= ? AND stored_at <= ?",
          arguments: [cutoff, nowTs]) ?? 0
      }) ?? 0
  }

  private static func nextAccessOrder(_ conn: Database) throws -> Int64 {
    try conn.execute(
      sql: """
        INSERT INTO cache_meta (key, int_value) VALUES ('translation_seq', 1)
        ON CONFLICT(key) DO UPDATE SET int_value = cache_meta.int_value + 1
        """)
    return try Int64.fetchOne(
      conn, sql: "SELECT int_value FROM cache_meta WHERE key = 'translation_seq'") ?? 1
  }

  @discardableResult
  private static func pruneAndEvict(
    _ conn: Database, nowTs: Double, retention: TimeInterval, maxEntries: Int, maxBytes: Int
  ) throws -> Int {
    let cutoff = nowTs - retention
    var removed = 0
    try conn.execute(
      sql: "DELETE FROM translation WHERE stored_at < ? OR stored_at > ?",
      arguments: [cutoff, nowTs])
    removed += conn.changesCount
    var stats = try Row.fetchOne(
      conn, sql: "SELECT COUNT(*) AS cnt, COALESCE(SUM(byte_count), 0) AS total FROM translation")
    var count: Int = stats?["cnt"] ?? 0
    var total: Int = stats?["total"] ?? 0
    while count > maxEntries || total > maxBytes {
      let victims = try Row.fetchAll(
        conn,
        sql: """
          SELECT key_digest, byte_count FROM translation
          ORDER BY access_order ASC, key_digest ASC
          LIMIT 64
          """)
      if victims.isEmpty { break }
      for victim in victims {
        guard count > maxEntries || total > maxBytes else { break }
        let keyDigest: String = victim["key_digest"]
        let bytes: Int = victim["byte_count"]
        try conn.execute(
          sql: "DELETE FROM translation WHERE key_digest = ?", arguments: [keyDigest])
        count -= 1
        total -= bytes
        removed += 1
      }
      stats = nil
    }
    return removed
  }
}

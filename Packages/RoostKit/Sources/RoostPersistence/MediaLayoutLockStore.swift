import CryptoKit
public import Foundation
internal import GRDB
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity

/// Account-scoped persistent cache of verified decoded pixel aspect ratios stored in
/// `roost-cache.sqlite` (`media_layout` table). Prevents timeline row height jumps across reloads
/// and scroll passes when wire media lacks declared `width` and `height`.
///
/// Recording updates memory at once and marks the scope dirty; one coalesced SQLite write per
/// scope follows after `flushDelay`, on `flush()`, and before maintenance.
public actor MediaLayoutLockStore: MediaLayoutLockStoring {
  public typealias LockedDimensions = MediaLayoutDimensions

  private struct ScopeEntries: Sendable {
    var entries: [String: LockedDimensions] = [:]

    mutating func record(_ locked: LockedDimensions, for digest: String, capacity: Int) -> Bool {
      if let existing = entries[digest],
        existing.width == locked.width, existing.height == locked.height
      {
        return false
      }
      let wasPresent = entries.updateValue(locked, forKey: digest) != nil
      let excess = entries.count - capacity
      guard excess > 0 else { return true }
      let ordered = entries.sorted { lhs, rhs in
        if lhs.value.updatedAt != rhs.value.updatedAt {
          return lhs.value.updatedAt < rhs.value.updatedAt
        }
        return lhs.key < rhs.key
      }
      var evictedDigest: String?
      for (evictKey, _) in ordered.prefix(excess) {
        entries.removeValue(forKey: evictKey)
        evictedDigest = evictKey
      }
      if excess == 1 { return wasPresent || evictedDigest != digest }
      return true
    }
  }

  private static let publicScopeKey = "public"
  private let root: URL
  private let legacyDirectory: URL
  private let capacityPerScope: Int
  private let diagnostics = Diagnostics(category: .persistence)
  private let credentialAuthority: CredentialRevisionAuthority?
  private var generations: [AccountID: UInt64] = [:]
  private var observedRemovalEpochs: [AccountID: UInt64] = [:]
  private var loadedScopes: [String: ScopeEntries] = [:]
  private var dirty: [String: AccountRef?] = [:]
  private var flushTask: Task<Void, Never>?
  private let flushDelay: Duration
  private var legacyCleaned = false

  public init(
    root: URL, capacityPerScope: Int = 2_048,
    credentialAuthority: CredentialRevisionAuthority? = nil, flushDelay: Duration = .seconds(2)
  ) {
    self.root = root.standardizedFileURL
    self.legacyDirectory = self.root.appendingPathComponent(
      RoostCacheDatabase.legacyMediaLayoutDirectory, isDirectory: true)
    self.capacityPerScope = max(16, capacityPerScope)
    self.credentialAuthority = credentialAuthority
    self.flushDelay = flushDelay
  }
  deinit { flushTask?.cancel() }

  nonisolated static func partitionDigest(for account: AccountID) -> String {
    (try? Data.sortedJSON(account).sha256Hex) ?? Data(account.storageKey.utf8).sha256Hex
  }

  /// Synchronous removal of `account`'s media layout data (both SQLite and any legacy JSON file).
  public nonisolated static func removeAccountFileOnDisk(root: URL, account: AccountID) throws {
    let standardized = root.standardizedFileURL
    let legacyDir = standardized.appendingPathComponent(
      RoostCacheDatabase.legacyMediaLayoutDirectory, isDirectory: true)
    try RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDir)
    if let db = try RoostCacheDatabase.existing(root: standardized) {
      try db.write { conn in
        try conn.execute(
          sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [account.storageKey])
      }
    }
  }

  private func removeLegacyIfNeeded() {
    guard !legacyCleaned else { return }
    if (try? RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDirectory)) != nil {
      legacyCleaned = true
    }
  }

  private func invalidateRemovedStateIfNeeded(for account: AccountID) {
    let currentEpoch = credentialAuthority?.removalEpoch(for: account) ?? 0
    guard currentEpoch > (observedRemovalEpochs[account] ?? 0) else { return }
    observedRemovalEpochs[account] = currentEpoch
    loadedScopes.removeValue(forKey: scopeKey(account))
    dirty.removeValue(forKey: scopeKey(account))
    generations.removeValue(forKey: account)
  }

  public static func digest(for resourceKey: String) -> String {
    MediaLayoutKey.digest(for: resourceKey)
  }

  public func synchronizeAccount(_ account: AccountRef) {
    invalidateRemovedStateIfNeeded(for: account.id)
    guard credentialAuthority?.isSessionCurrent(account: account) ?? true,
      account.sessionGeneration >= (generations[account.id] ?? 0)
    else { return }
    generations[account.id] = account.sessionGeneration
  }

  public func aspectRatio(for resourceKey: String, account: AccountID?) -> Double? {
    guard !resourceKey.isEmpty else { return nil }
    if let account { invalidateRemovedStateIfNeeded(for: account) }
    let scope = scopeKey(account)
    ensureScopeLoaded(scope: scope)
    return loadedScopes[scope]?.entries[Self.digest(for: resourceKey)]?.aspectRatio
  }

  public func snapshot(account: AccountID?) -> [String: Double] {
    if let account { invalidateRemovedStateIfNeeded(for: account) }
    let scope = scopeKey(account)
    ensureScopeLoaded(scope: scope)
    guard let entries = loadedScopes[scope]?.entries else { return [:] }
    var ratios: [String: Double] = [:]
    ratios.reserveCapacity(entries.count)
    for (digest, item) in entries {
      if let ratio = item.aspectRatio { ratios[digest] = ratio }
    }
    return ratios
  }

  @discardableResult
  public func record(
    width: Int, height: Int, for resourceKey: String, owner: AccountRef?, now: Date = Date()
  ) throws -> Double? {
    if let owner {
      invalidateRemovedStateIfNeeded(for: owner.id)
      guard credentialAuthority?.isSessionCurrent(account: owner) ?? true,
        owner.sessionGeneration >= (generations[owner.id] ?? 0)
      else {
        throw OwnershipError.superseded
      }
      generations[owner.id] = owner.sessionGeneration
    }
    guard !resourceKey.isEmpty, (1...65_535).contains(width), (1...65_535).contains(height) else {
      return nil
    }
    let scope = scopeKey(owner?.id)
    ensureScopeLoaded(scope: scope)
    let digest = Self.digest(for: resourceKey)
    let locked = LockedDimensions(width: width, height: height, updatedAt: now)
    guard
      loadedScopes[scope, default: ScopeEntries()].record(
        locked, for: digest, capacity: capacityPerScope)
    else {
      return locked.aspectRatio
    }
    dirty[scope] = owner
    if flushTask == nil {
      let delay = flushDelay
      flushTask = Task { [weak self] in
        try? await Task.sleep(for: delay)
        guard !Task.isCancelled else { return }
        await self?.flushAfterDelay()
      }
    }
    return locked.aspectRatio
  }

  private func flushAfterDelay() {
    flushTask = nil
    flush()
  }

  /// Writes every dirty scope now. Respects lock order: `CredentialRevisionAuthority` is acquired
  /// outside the database write queue and never called back from inside a SQLite closure.
  public func flush() {
    flushTask?.cancel()
    flushTask = nil
    let pending = dirty
    dirty.removeAll()
    guard !pending.isEmpty else { return }
    removeLegacyIfNeeded()
    guard let db = try? RoostCacheDatabase.shared(root: root) else {
      diagnostics.record(.mediaLayoutLockFailed, cause: .storage, stage: .cacheWrite)
      return
    }
    for (scope, owner) in pending {
      guard let entries = loadedScopes[scope]?.entries else { continue }
      let persist: () throws -> Void = {
        try db.write { conn in
          if let owner,
            try RoostCacheDatabase.isFenced(
              conn, accountKey: owner.id.storageKey, generation: owner.sessionGeneration)
          {
            return
          }
          try conn.execute(sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [scope])
          for (digest, dims) in entries {
            try conn.execute(
              sql: """
                INSERT INTO media_layout (scope_key, resource_digest, width, height, updated_at)
                VALUES (?, ?, ?, ?, ?)
                """,
              arguments: [
                scope, digest, dims.width, dims.height, dims.updatedAt.timeIntervalSince1970,
              ])
          }
        }
      }
      do {
        if let owner, let authority = credentialAuthority {
          try authority.withAuthorizedSessionPublish(account: owner, persist)
        } else {
          try persist()
        }
      } catch OwnershipError.superseded {
        continue
      } catch {
        diagnostics.record(.mediaLayoutLockFailed, cause: .storage, stage: .cacheWrite)
      }
    }
  }

  public func clearIfNotActive(account: AccountID) throws {
    if let authority = credentialAuthority {
      let scope = scopeKey(account)
      let didClear: Bool? = try authority.withInactiveAccountDiskCleanup(account: account) {
        try Self.removeAccountFileOnDisk(root: root, account: account)
        return true
      }
      if didClear == true {
        loadedScopes.removeValue(forKey: scope)
        dirty.removeValue(forKey: scope)
      }
      return
    }
    try clear(account: account)
  }

  public func clear(account: AccountID?) throws {
    let scope = scopeKey(account)
    loadedScopes.removeValue(forKey: scope)
    dirty.removeValue(forKey: scope)
    removeLegacyIfNeeded()
    if let db = try RoostCacheDatabase.existing(root: root) {
      try db.write { conn in
        try conn.execute(sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [scope])
      }
    }
  }

  public func retainAccounts(_ accounts: Set<AccountID>) throws {
    let liveAccounts = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    let allowed = Set(liveAccounts.map { scopeKey($0) }).union([Self.publicScopeKey])
    generations = generations.filter { liveAccounts.contains($0.key) }
    loadedScopes = loadedScopes.filter { allowed.contains($0.key) }
    dirty = dirty.filter { allowed.contains($0.key) }
    flush()
    try RoostCacheDatabase.removeLegacyDirectoryIfPresent(legacyDirectory)
    legacyCleaned = true
    guard let db = try RoostCacheDatabase.existing(root: root) else { return }
    let scopes = try db.read { conn in
      try String.fetchAll(conn, sql: "SELECT DISTINCT scope_key FROM media_layout")
    }
    for scope in scopes where !allowed.contains(scope) {
      if let authority = credentialAuthority, let account = AccountID(storageKey: scope) {
        _ = try authority.withInactiveAccountDiskCleanup(account: account) {
          try db.write { conn in
            try conn.execute(
              sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [scope])
          }
          return true
        }
      } else {
        try db.write { conn in
          try conn.execute(sql: "DELETE FROM media_layout WHERE scope_key = ?", arguments: [scope])
        }
      }
    }
  }

  /// Reports logical byte estimate for stored media layout lock rows.
  public func storedBytes() throws -> Int {
    flush()
    guard let db = try RoostCacheDatabase.existing(root: root) else { return 0 }
    return try db.read { conn in
      let count = try Int.fetchOne(conn, sql: "SELECT COUNT(*) FROM media_layout") ?? 0
      // Approximate row footprint: 64-byte digest + scope key + 2 ints + double.
      return count * 96
    }
  }

  private func scopeKey(_ account: AccountID?) -> String {
    guard let account else { return Self.publicScopeKey }
    return account.storageKey
  }

  private func ensureScopeLoaded(scope: String) {
    guard loadedScopes.index(forKey: scope) == nil else { return }
    removeLegacyIfNeeded()
    guard let db = try? RoostCacheDatabase.existing(root: root),
      let rows = try? db.read({ conn in
        try Row.fetchAll(
          conn,
          sql:
            "SELECT resource_digest, width, height, updated_at FROM media_layout WHERE scope_key = ?",
          arguments: [scope])
      })
    else {
      loadedScopes[scope] = ScopeEntries()
      return
    }
    var entries: [String: LockedDimensions] = [:]
    entries.reserveCapacity(rows.count)
    for row in rows {
      let digest: String = row["resource_digest"]
      let width: Int = row["width"]
      let height: Int = row["height"]
      let updatedAt = Date(timeIntervalSince1970: row["updated_at"])
      let dims = LockedDimensions(width: width, height: height, updatedAt: updatedAt)
      if dims.aspectRatio != nil {
        entries[digest] = dims
      }
    }
    loadedScopes[scope] = ScopeEntries(entries: entries)
  }
}

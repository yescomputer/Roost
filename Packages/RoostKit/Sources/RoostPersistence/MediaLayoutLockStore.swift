import CryptoKit
public import Foundation
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity

/// Account-scoped persistent cache of verified decoded pixel aspect ratios (`roost-media-layout-v1`).
/// Prevents timeline row height jumps across reloads and scroll passes when wire media lacks
/// declared `width` and `height`. Cleared with media caches and on account removal.
///
/// Recording updates memory at once and marks the scope dirty; one coalesced, unsynchronized
/// write per scope follows after `flushDelay`, on `flush()` (background entry) and before
/// maintenance. A lost write only costs a later re-measurement: the file lives under Caches.
public actor MediaLayoutLockStore: MediaLayoutLockStoring {
  public typealias LockedDimensions = MediaLayoutDimensions

  private struct Envelope: Codable, Sendable {
    let formatVersion: Int
    let scopeKey: String
    var entries: [String: LockedDimensions]
  }

  private static let formatVersion = 1
  private static let publicScopeKey = "public"
  private static let publicFileStem = Data(publicScopeKey.utf8).sha256Hex
  private let directory: URL
  private let capacityPerScope: Int
  private let writer = AtomicCacheFile()
  private let diagnostics = Diagnostics(category: .persistence)
  private let credentialAuthority: CredentialRevisionAuthority?
  private var generations: [AccountID: UInt64] = [:]
  private var observedRemovalEpochs: [AccountID: UInt64] = [:]
  private var loadedScopes: [String: [String: LockedDimensions]] = [:]
  /// Scopes recorded since their last write, with the owner whose session authorizes it.
  private var dirty: [String: AccountRef?] = [:]
  private var flushTask: Task<Void, Never>?
  private let flushDelay: Duration
  private var partitionDigests: [AccountID: String] = [:]

  public init(
    root: URL, capacityPerScope: Int = 2_048,
    credentialAuthority: CredentialRevisionAuthority? = nil, flushDelay: Duration = .seconds(2)
  ) {
    directory = root.appendingPathComponent("roost-media-layout-v1", isDirectory: true)
    self.capacityPerScope = max(16, capacityPerScope)
    self.credentialAuthority = credentialAuthority
    self.flushDelay = flushDelay
  }
  deinit { flushTask?.cancel() }

  /// Canonical account file stem matching `CredentialRevisionAuthority`'s partition lock key so
  /// first-seen files on disk serialize on the exact same mutex as authorized publishes.
  nonisolated static func partitionDigest(for account: AccountID) -> String {
    (try? Data.sortedJSON(account).sha256Hex) ?? Data(account.storageKey.utf8).sha256Hex
  }

  private nonisolated static func legacyStorageKeyDigest(for account: AccountID) -> String {
    Data(account.storageKey.utf8).sha256Hex
  }

  /// Synchronous disk wipe of `account`'s media layout lock file invoked by `AccountService`
  /// during authoritative removal after draining active publishes, preventing pre-removal aspect
  /// ratios from leaking across an immediate same-ID re-login.
  public nonisolated static func removeAccountFileOnDisk(root: URL, account: AccountID) throws {
    let dir = root.appendingPathComponent("roost-media-layout-v1", isDirectory: true)
    if (try? dir.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
    let stems = Set([partitionDigest(for: account), legacyStorageKeyDigest(for: account)])
    for stem in stems {
      let file = dir.appendingPathComponent(stem + ".json")
      if (try? file.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
        throw TimelineCacheError.unsafePath
      }
      if FileManager.default.fileExists(atPath: file.path) {
        try FileManager.default.removeItem(at: file)
      }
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
    let key = scopeKey(account)
    let map = loadScopeIfNeeded(account: account, scope: key)
    return map[Self.digest(for: resourceKey)]?.aspectRatio
  }

  public func snapshot(account: AccountID?) -> [String: Double] {
    if let account { invalidateRemovedStateIfNeeded(for: account) }
    let map = loadScopeIfNeeded(account: account, scope: scopeKey(account))
    var ratios: [String: Double] = [:]
    ratios.reserveCapacity(map.count)
    for (digest, item) in map {
      if let ratio = item.aspectRatio {
        ratios[digest] = ratio
      }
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
    var map = loadScopeIfNeeded(account: owner?.id, scope: scope)
    let digest = Self.digest(for: resourceKey)
    let locked = LockedDimensions(width: width, height: height, updatedAt: now)
    if let existing = map[digest], existing.width == width, existing.height == height {
      return locked.aspectRatio
    }
    map[digest] = locked
    if map.count > capacityPerScope {
      let sorted = map.sorted { $0.value.updatedAt < $1.value.updatedAt }
      for (evictKey, _) in sorted.prefix(map.count - capacityPerScope) {
        map.removeValue(forKey: evictKey)
      }
    }
    loadedScopes[scope] = map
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

  /// Writes every dirty scope now. A scope whose session ended meanwhile is dropped unwritten.
  /// The write completes even when the calling task is cancelled, as at background entry.
  public func flush() {
    flushTask?.cancel()
    flushTask = nil
    let pending = dirty
    dirty.removeAll()
    for (scope, owner) in pending {
      guard let map = loadedScopes[scope] else { continue }
      do {
        let data = try JSONEncoder().encode(
          Envelope(formatVersion: Self.formatVersion, scopeKey: scope, entries: map))
        let publishGate: ((() throws -> Void) throws -> Void)? =
          if let owner, let authority = credentialAuthority {
            { publish in
              try authority.withAuthorizedSessionPublish(account: owner, publish)
            }
          } else {
            nil
          }
        try writer.write(
          data, to: fileURL(account: owner?.id), durable: false, checkCancellation: false,
          publishGate: publishGate)
      } catch OwnershipError.superseded {
        continue
      } catch {
        diagnostics.record(.mediaLayoutLockFailed, cause: .storage, stage: .cacheWrite)
      }
    }
  }

  /// Clears `account`'s media layout file ONLY IF `account` is not currently active in the shared
  /// `credentialAuthority`, preventing a stale removal cleanup pass from deleting layout ratios
  /// written after a mid-cleanup same-ID re-login.
  public func clearIfNotActive(account: AccountID) throws {
    if let authority = credentialAuthority {
      let scope = scopeKey(account)
      let file = fileURL(account: account)
      let legacyFile = directory.appendingPathComponent(
        Self.legacyStorageKeyDigest(for: account) + ".json")
      let didClear: Bool? = try authority.withInactiveAccountDiskCleanup(account: account) {
        for candidate in [file, legacyFile] {
          if FileManager.default.fileExists(atPath: candidate.path) {
            try FileManager.default.removeItem(at: candidate)
          }
        }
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
    let file = fileURL(account: account)
    if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
    if let account {
      let legacyFile = directory.appendingPathComponent(
        Self.legacyStorageKeyDigest(for: account) + ".json")
      if legacyFile.path != file.path, FileManager.default.fileExists(atPath: legacyFile.path) {
        try FileManager.default.removeItem(at: legacyFile)
      }
    }
  }

  public func retainAccounts(_ accounts: Set<AccountID>) throws {
    let liveAccounts = accounts.union(credentialAuthority?.activeAccountIDs() ?? [])
    let allowed = Set(liveAccounts.map { scopeKey($0) }).union([Self.publicScopeKey])
    generations = generations.filter { liveAccounts.contains($0.key) }
    loadedScopes = loadedScopes.filter { allowed.contains($0.key) }
    dirty = dirty.filter { allowed.contains($0.key) }
    partitionDigests = partitionDigests.filter { liveAccounts.contains($0.key) }
    flush()
    guard FileManager.default.fileExists(atPath: directory.path) else { return }
    var allowedFiles = Set([Self.publicFileStem + ".json"])
    for account in liveAccounts {
      allowedFiles.insert(Self.partitionDigest(for: account) + ".json")
      allowedFiles.insert(Self.legacyStorageKeyDigest(for: account) + ".json")
    }
    for file in try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    where file.pathExtension == "json" && !allowedFiles.contains(file.lastPathComponent) {
      if let authority = credentialAuthority {
        let stem = file.deletingPathExtension().lastPathComponent
        try authority.withInactivePartitionDigestCleanup(
          partitionDigest: stem,
          digestOf: { Self.partitionDigest(for: $0) },
          operation: {
            if FileManager.default.fileExists(atPath: file.path) {
              try FileManager.default.removeItem(at: file)
            }
          })
      } else {
        try FileManager.default.removeItem(at: file)
      }
    }
  }

  public func storedBytes() throws -> Int {
    flush()
    return try RoostPersistence.storedBytes(under: directory)
  }

  private func scopeKey(_ account: AccountID?) -> String {
    guard let account else { return Self.publicScopeKey }
    return account.storageKey
  }

  private func fileURL(account: AccountID?) -> URL {
    guard let account else {
      return directory.appendingPathComponent(Self.publicFileStem + ".json")
    }
    let digest: String
    if let cached = partitionDigests[account] {
      digest = cached
    } else {
      digest = Self.partitionDigest(for: account)
      partitionDigests[account] = digest
    }
    return directory.appendingPathComponent(digest + ".json")
  }

  private func loadScopeIfNeeded(account: AccountID?, scope: String) -> [String: LockedDimensions] {
    if let cached = loadedScopes[scope] { return cached }
    let file = fileURL(account: account)
    guard FileManager.default.fileExists(atPath: file.path),
      let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
      values.isRegularFile == true, values.isSymbolicLink != true,
      let data = try? Data(contentsOf: file), data.count <= 2 * 1_024 * 1_024,
      let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
      envelope.formatVersion == Self.formatVersion, envelope.scopeKey == scope
    else {
      loadedScopes[scope] = [:]
      return [:]
    }
    let valid = envelope.entries.filter { $0.value.aspectRatio != nil }
    loadedScopes[scope] = valid
    return valid
  }
}

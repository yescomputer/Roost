public import Foundation
public import RoostDomain
public import RoostIdentity

/// Bounded, persistent on-device translation cache under `Caches/translations-v1/`.
///
/// Sharded per `providerKey` so clearing a single service's cache is fast and exact.
/// Enforces entry-count, total byte-size, per-entry byte-size, and retention limits; marks the
/// directory excluded from device backup; writes atomically with `0600` permissions; and treats
/// corrupt or symlinked files as misses rather than failing reads.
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

  private struct StoredEntry: Codable, Sendable {
    let key: TranslationCacheKey
    let translation: Translation
    let storedAt: Date
    var lastAccessedAt: Date
    let byteCount: Int
  }

  private struct ShardEnvelope: Codable, Sendable {
    let formatVersion: Int
    let providerKey: String
    let entries: [StoredEntry]
  }

  private static let formatVersion = 1
  private let directory: URL
  private let policy: Policy
  private let writer = AtomicCacheFile()
  private var loaded = false
  private var entries: [TranslationCacheKey: StoredEntry] = [:]

  public init(root: URL, policy: Policy = Policy()) {
    self.directory = root.appendingPathComponent("translations-v1", isDirectory: true)
    self.policy = policy
  }

  public func read(_ key: TranslationCacheKey) async -> Translation? {
    let now = Date()
    loadIfNeeded(now: now)
    guard var entry = entries[key] else { return nil }
    let age = now.timeIntervalSince(entry.storedAt)
    guard age.isFinite, age >= 0, age <= policy.retention,
      entry.translation.applies(to: key.sourceRevision)
    else {
      entries.removeValue(forKey: key)
      persistShard(for: key.providerKey)
      return nil
    }
    entry.lastAccessedAt = now
    entries[key] = entry
    return entry.translation
  }

  public func write(_ translation: Translation, for key: TranslationCacheKey) async {
    let now = Date()
    loadIfNeeded(now: now)
    guard translation.applies(to: key.sourceRevision) else { return }
    let encodedSize = (try? JSONEncoder().encode(translation).count) ?? (translation.text.utf8.count + 256)
    guard encodedSize <= policy.maxEntryBytes else { return }
    entries[key] = StoredEntry(
      key: key, translation: translation, storedAt: now, lastAccessedAt: now,
      byteCount: encodedSize)
    let dirtyProviders = evictAndPrune(now: now, touchedProvider: key.providerKey)
    for providerKey in dirtyProviders {
      persistShard(for: providerKey)
    }
  }

  public func clear(providerKey: String) async {
    loadIfNeeded(now: Date())
    for key in Array(entries.keys) where key.providerKey == providerKey {
      entries.removeValue(forKey: key)
    }
    removeShardFile(for: providerKey)
  }

  public func clearAll() async {
    loaded = true
    entries.removeAll()
    try? FileManager.default.removeItem(at: directory)
  }

  public func removeAccount(_ account: AccountID) async {
    loadIfNeeded(now: Date())
    var affected: Set<String> = []
    for key in Array(entries.keys) where key.owner.id == account {
      affected.insert(key.providerKey)
      entries.removeValue(forKey: key)
    }
    for providerKey in affected {
      persistShard(for: providerKey)
    }
  }

  public func cleanup(now: Date = Date()) async {
    loadIfNeeded(now: now)
    let dirty = evictAndPrune(now: now, touchedProvider: nil)
    for providerKey in dirty {
      persistShard(for: providerKey)
    }
  }

  public func storedBytes() async -> Int? {
    try? RoostPersistence.storedBytes(under: directory)
  }

  public func entryCount(providerKey: String? = nil) async -> Int {
    let now = Date()
    loadIfNeeded(now: now)
    let valid = entries.values.filter { entry in
      let age = now.timeIntervalSince(entry.storedAt)
      return age.isFinite && age >= 0 && age <= policy.retention
    }
    guard let providerKey else { return valid.count }
    return valid.filter { $0.key.providerKey == providerKey }.count
  }

  private func shardURL(for providerKey: String) -> URL {
    let hash = Data(providerKey.utf8).sha256Hex
    return directory.appendingPathComponent("\(hash).json", isDirectory: false)
  }

  private func ensureDirectoryExcludedFromBackup() throws {
    let manager = FileManager.default
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    var dir = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? dir.setResourceValues(values)
  }

  private func loadIfNeeded(now: Date) {
    guard !loaded else { return }
    loaded = true
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path) else { return }
    guard let rootValues = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
      rootValues.isDirectory == true, rootValues.isSymbolicLink != true,
      let files = try? manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    else { return }

    let decoder = JSONDecoder()
    for file in files where file.pathExtension == "json" {
      guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
        values.isRegularFile == true, values.isSymbolicLink != true,
        let size = values.fileSize, size > 0, size <= policy.maxBytes + 512 * 1024,
        let data = try? Data(contentsOf: file),
        let envelope = try? decoder.decode(ShardEnvelope.self, from: data),
        envelope.formatVersion == Self.formatVersion
      else {
        try? manager.removeItem(at: file)
        continue
      }
      for entry in envelope.entries {
        let age = now.timeIntervalSince(entry.storedAt)
        guard age.isFinite, age >= 0, age <= policy.retention,
          entry.key.providerKey == envelope.providerKey,
          entry.translation.applies(to: entry.key.sourceRevision)
        else { continue }
        entries[entry.key] = entry
      }
    }
    _ = evictAndPrune(now: now, touchedProvider: nil)
  }

  private func evictAndPrune(now: Date, touchedProvider: String?) -> Set<String> {
    var dirty: Set<String> = []
    if let touchedProvider { dirty.insert(touchedProvider) }

    // 1. Remove expired entries.
    for (key, entry) in entries {
      let age = now.timeIntervalSince(entry.storedAt)
      if !age.isFinite || age < 0 || age > policy.retention {
        entries.removeValue(forKey: key)
        dirty.insert(key.providerKey)
      }
    }

    // 2. Enforce entry count and total byte budgets via oldest-accessed LRU eviction.
    var totalBytes = entries.values.reduce(0) { $0 + $1.byteCount }
    if entries.count > policy.maxEntries || totalBytes > policy.maxBytes {
      let sorted = entries.values.sorted { lhs, rhs in
        if lhs.lastAccessedAt != rhs.lastAccessedAt {
          return lhs.lastAccessedAt < rhs.lastAccessedAt
        }
        return lhs.storedAt < rhs.storedAt
      }
      for victim in sorted {
        guard entries.count > policy.maxEntries || totalBytes > policy.maxBytes else { break }
        if entries.removeValue(forKey: victim.key) != nil {
          totalBytes -= victim.byteCount
          dirty.insert(victim.key.providerKey)
        }
      }
    }
    return dirty
  }

  private func persistShard(for providerKey: String) {
    let matching = entries.values
      .filter { $0.key.providerKey == providerKey }
      .sorted { $0.lastAccessedAt > $1.lastAccessedAt }
    guard !matching.isEmpty else {
      removeShardFile(for: providerKey)
      return
    }
    do {
      try ensureDirectoryExcludedFromBackup()
      let envelope = ShardEnvelope(
        formatVersion: Self.formatVersion, providerKey: providerKey, entries: matching)
      let data = try JSONEncoder().encode(envelope)
      try writer.write(
        data, to: shardURL(for: providerKey), durable: false, createDirectoryIfMissing: true,
        stagingDirectory: directory, checkCancellation: false)
    } catch {
      // Disposable cache write failures leave in-memory state intact without breaking reading.
    }
  }

  private func removeShardFile(for providerKey: String) {
    try? FileManager.default.removeItem(at: shardURL(for: providerKey))
  }
}

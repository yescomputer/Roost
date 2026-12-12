import CryptoKit
public import Foundation
public import RoostDomain
public import RoostIdentity

/// Bounded, persistent on-device translation cache under `Caches/translations-v1/`.
///
/// Stores `ShardEnvelope` v1 files partitioned into stable per-service buckets so each write
/// encodes and replaces only dirty bucket(s), while loading existing single-service `<digest>.json`
/// shards in place and splitting them on first mutation. Enforces count, byte, per-entry byte, and
/// retention limits; excludes the cache directory from backup; writes atomically with `0600`
/// permissions; and treats corrupt, misplaced, or symlinked files as misses.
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

  private struct BucketID: Hashable, Sendable {
    let providerKey: String
    let bucket: Int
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

  private struct EntryRecord: Sendable {
    var stored: StoredEntry
    let bucket: Int
    var accessSequence: UInt64
  }

  private static let formatVersion = 1
  static let bucketCount = 16

  private let directory: URL
  private let policy: Policy
  private let writer = AtomicCacheFile()
  private var loaded = false
  private var directoryPrepared = false
  private var entries: [TranslationCacheKey: EntryRecord] = [:]
  private var bucketKeys: [BucketID: Set<TranslationCacheKey>] = [:]
  private var unsplitProviders: Set<String> = []
  private var recency = EntityRecency<TranslationCacheKey>()
  private var recencySeeded = true
  private var accessClock: UInt64 = 0
  private var totalBytes = 0
  private var oldestStoredAt: Date?
  private var newestStoredAt: Date?

  public init(root: URL, policy: Policy = Policy()) {
    self.directory = root.appendingPathComponent("translations-v1", isDirectory: true)
    self.policy = policy
  }

  static func bucketIndex(for key: TranslationCacheKey) -> Int {
    let material =
      "\(key.owner.id.provider.rawValue)\0\(key.owner.id.userID)\0\(key.owner.sessionGeneration)"
      + "\0\(key.post.provider.rawValue)\0\(key.post.postID)\0\(key.sourceRevision)"
      + "\0\(key.target)\0\(key.providerKey)\0\(key.configurationFingerprint)"
    // Only the low four bits of the first byte select a bucket. Avoid formatting
    // and reparsing the entire digest for every entry on a cold read.
    var bytes = SHA256.hash(data: Data(material.utf8)).makeIterator()
    return Int(bytes.next() ?? 0) & (bucketCount - 1)
  }

  static func shardFileName(for providerKey: String) -> String {
    "\(Data(providerKey.utf8).sha256Hex).json"
  }

  static func bucketFileName(for providerKey: String, bucket: Int) -> String {
    "\(Data(providerKey.utf8).sha256Hex)-\(bucket.zeroPadded(toWidth: 2)).json"
  }

  public func read(_ key: TranslationCacheKey) async -> Translation? {
    let now = Date()
    loadIfNeeded(now: now)
    guard var record = entries[key] else { return nil }
    guard isValidAge(now.timeIntervalSince(record.stored.storedAt)),
      record.stored.translation.applies(to: key.sourceRevision)
    else {
      if let bucket = removeEntry(forKey: key) {
        persistChanges(dirtyBuckets: [bucket], encoder: JSONEncoder())
      }
      return nil
    }
    record.stored.lastAccessedAt = now
    record.accessSequence = nextAccessSequence()
    entries[key] = record
    if recencySeeded { recency.touch(key) }
    return record.stored.translation
  }

  public func write(_ translation: Translation, for key: TranslationCacheKey) async {
    let now = Date()
    loadIfNeeded(now: now)
    guard translation.applies(to: key.sourceRevision), policy.maxEntries > 0, policy.maxBytes > 0
    else { return }
    let encoder = JSONEncoder()
    let encodedSize =
      (try? encoder.encode(translation).count) ?? (translation.text.utf8.count + 256)
    guard encodedSize <= policy.maxEntryBytes, encodedSize <= policy.maxBytes else { return }

    let entry = StoredEntry(
      key: key, translation: translation, storedAt: now, lastAccessedAt: now,
      byteCount: encodedSize)
    let bucket = upsertEntry(entry, markAccessed: true)
    let dirty = evictAndPrune(now: now, touchedBucket: bucket)
    persistChanges(dirtyBuckets: dirty, encoder: encoder)
  }

  public func clear(providerKey: String) async {
    loadIfNeeded(now: Date())
    for bucket in Array(bucketKeys.keys) where bucket.providerKey == providerKey {
      for key in Array(bucketKeys[bucket] ?? []) { removeEntry(forKey: key) }
    }
    unsplitProviders.remove(providerKey)
    removeProviderFilesOnDisk(for: providerKey)
  }

  public func clearAll() async {
    loaded = true
    directoryPrepared = false
    entries.removeAll()
    bucketKeys.removeAll()
    unsplitProviders.removeAll()
    recency = EntityRecency()
    recencySeeded = true
    accessClock = 0
    totalBytes = 0
    oldestStoredAt = nil
    newestStoredAt = nil
    try? FileManager.default.removeItem(at: directory)
  }

  public func removeAccount(_ account: AccountID) async {
    loadIfNeeded(now: Date())
    let matchingKeys = entries.keys.filter { $0.owner.id == account }
    guard !matchingKeys.isEmpty else { return }
    let dirty = Set(matchingKeys.compactMap { removeEntry(forKey: $0) })
    persistChanges(dirtyBuckets: dirty, encoder: JSONEncoder())
  }

  public func cleanup(now: Date = Date()) async {
    loadIfNeeded(now: now)
    let dirty = evictAndPrune(now: now, touchedBucket: nil)
    guard !dirty.isEmpty else { return }
    persistChanges(dirtyBuckets: dirty, encoder: JSONEncoder())
  }

  public func storedBytes() async -> Int? {
    try? RoostPersistence.storedBytes(under: directory)
  }

  public func entryCount(providerKey: String? = nil) async -> Int {
    let now = Date()
    loadIfNeeded(now: now)
    let checkExpiry = needsExpirationScan(now: now)
    guard let providerKey else {
      guard checkExpiry else { return entries.count }
      return entries.values.reduce(0) { count, record in
        count + (isValidAge(now.timeIntervalSince(record.stored.storedAt)) ? 1 : 0)
      }
    }
    var count = 0
    for (bucketID, keys) in bucketKeys where bucketID.providerKey == providerKey {
      if !checkExpiry {
        count += keys.count
      } else {
        count += keys.reduce(0) { partial, key in
          guard let record = entries[key] else { return partial }
          return partial + (isValidAge(now.timeIntervalSince(record.stored.storedAt)) ? 1 : 0)
        }
      }
    }
    return count
  }

  private func wholeProviderShardURL(for providerKey: String) -> URL {
    directory.appendingPathComponent(Self.shardFileName(for: providerKey), isDirectory: false)
  }

  private func bucketURL(for bucketID: BucketID) -> URL {
    directory.appendingPathComponent(
      Self.bucketFileName(for: bucketID.providerKey, bucket: bucketID.bucket), isDirectory: false)
  }

  private static func parseShardFileName(_ name: String) -> (digest: String, bucket: Int?)? {
    guard name.hasSuffix(".json") else { return nil }
    let stem = name.dropLast(5)
    guard stem.count == 64 || stem.count == 67 else { return nil }
    let digest = stem.prefix(64)
    guard digest.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
    else { return nil }
    if stem.count == 64 { return (String(digest), nil) }
    let suffix = stem.dropFirst(64)
    let digits = suffix.dropFirst()
    guard suffix.first == "-", digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
      let bucket = Int(digits), (0..<bucketCount).contains(bucket)
    else { return nil }
    return (String(digest), bucket)
  }

  private func isSafeDirectory() -> Bool {
    guard
      let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    else { return false }
    return values.isDirectory == true && values.isSymbolicLink != true
  }

  private func ensureDirectoryExcludedFromBackup() throws {
    if let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw CocoaError(.fileWriteUnknown)
      }
      if directoryPrepared { return }
    } else {
      directoryPrepared = false
    }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var dir = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? dir.setResourceValues(values)
    directoryPrepared = true
  }

  private func isValidAge(_ age: TimeInterval) -> Bool {
    age.isFinite && age >= 0 && age <= policy.retention
  }

  private func needsExpirationScan(now: Date) -> Bool {
    guard !entries.isEmpty else { return false }
    guard let oldest = oldestStoredAt, let newest = newestStoredAt else { return true }
    return !isValidAge(now.timeIntervalSince(oldest)) || !isValidAge(now.timeIntervalSince(newest))
  }

  private func recordStoredAtBounds(_ date: Date) {
    oldestStoredAt = oldestStoredAt.map { min($0, date) } ?? date
    newestStoredAt = newestStoredAt.map { max($0, date) } ?? date
  }

  private func nextAccessSequence() -> UInt64 {
    accessClock &+= 1
    if accessClock == 0 { accessClock = 1 }
    return accessClock
  }

  private func ensureRecencySeeded() {
    guard !recencySeeded else { return }
    recency = EntityRecency()
    let ordered = entries.values.sorted { lhs, rhs in
      let leftRank = (
        lhs.accessSequence == 0 ? 0 : 1, lhs.accessSequence,
        lhs.stored.lastAccessedAt, lhs.stored.storedAt
      )
      let rightRank = (
        rhs.accessSequence == 0 ? 0 : 1, rhs.accessSequence,
        rhs.stored.lastAccessedAt, rhs.stored.storedAt
      )
      return leftRank < rightRank
    }
    for record in ordered { recency.touch(record.stored.key) }
    recencySeeded = true
  }

  private func loadIfNeeded(now: Date) {
    guard !loaded else { return }
    loaded = true
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path), isSafeDirectory(),
      let files = try? manager.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [
          .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        ])
    else { return }

    let (limit, overflow) = policy.maxBytes.addingReportingOverflow(512 * 1024)
    let maxFileBytes = overflow ? Int.max : limit
    let decoder = JSONDecoder()
    var localDigests: [String: String] = [:]

    recencySeeded = false
    var wholeProviderFiles: Set<String> = []
    var bucketedProviders: Set<String> = []
    var loadedFromBucket: Set<TranslationCacheKey> = []
    var dirtyBuckets: Set<BucketID> = []
    var forceSplitProviders: Set<String> = []

    for file in files where file.pathExtension == "json" {
      let values = try? file.resourceValues(forKeys: [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
      let isSymlink = values?.isSymbolicLink == true
      if values?.isDirectory == true, !isSymlink { continue }
      guard let values, values.isRegularFile == true, !isSymlink,
        let parsed = Self.parseShardFileName(file.lastPathComponent),
        let size = values.fileSize, size > 0, size <= maxFileBytes,
        let data = try? Data(contentsOf: file),
        let envelope = try? decoder.decode(ShardEnvelope.self, from: data),
        envelope.formatVersion == Self.formatVersion
      else {
        try? manager.removeItem(at: file)
        continue
      }

      let expectedDigest =
        localDigests[envelope.providerKey]
        ?? {
          let computed = Data(envelope.providerKey.utf8).sha256Hex
          localDigests[envelope.providerKey] = computed
          return computed
        }()
      guard parsed.digest == expectedDigest else {
        try? manager.removeItem(at: file)
        continue
      }

      let expectedBucket = parsed.bucket
      let isBucketFile = expectedBucket != nil
      if isBucketFile {
        bucketedProviders.insert(envelope.providerKey)
      } else {
        wholeProviderFiles.insert(envelope.providerKey)
      }

      var fileNeedsRewrite = envelope.entries.isEmpty
      for entry in envelope.entries {
        guard isValidAge(now.timeIntervalSince(entry.storedAt)),
          entry.key.providerKey == envelope.providerKey,
          entry.translation.applies(to: entry.key.sourceRevision),
          entry.byteCount > 0, entry.translation.text.utf8.count <= entry.byteCount,
          entry.byteCount <= policy.maxEntryBytes,
          entry.byteCount <= policy.maxBytes
        else {
          fileNeedsRewrite = true
          continue
        }
        let entryBucket = Self.bucketIndex(for: entry.key)
        if let expectedBucket, entryBucket != expectedBucket {
          fileNeedsRewrite = true
          continue
        }
        if let existing = entries[entry.key] {
          fileNeedsRewrite = true
          let incomingRank = (entry.lastAccessedAt, entry.storedAt, isBucketFile ? 1 : 0)
          let existingRank = (
            existing.stored.lastAccessedAt, existing.stored.storedAt,
            loadedFromBucket.contains(entry.key) ? 1 : 0
          )
          guard incomingRank > existingRank else { continue }
        }
        _ = upsertEntry(entry, bucket: entryBucket, markAccessed: false)
        if isBucketFile {
          loadedFromBucket.insert(entry.key)
        } else {
          loadedFromBucket.remove(entry.key)
        }
      }

      if fileNeedsRewrite {
        if let expectedBucket {
          dirtyBuckets.insert(BucketID(providerKey: envelope.providerKey, bucket: expectedBucket))
        } else {
          forceSplitProviders.insert(envelope.providerKey)
        }
      }
    }

    unsplitProviders = wholeProviderFiles
    forceSplitProviders.formUnion(wholeProviderFiles.intersection(bucketedProviders))
    if entries.isEmpty { recencySeeded = true }

    dirtyBuckets.formUnion(evictAndPrune(now: now, touchedBucket: nil))
    if !dirtyBuckets.isEmpty || !forceSplitProviders.isEmpty {
      persistChanges(
        dirtyBuckets: dirtyBuckets, forceSplitProviders: forceSplitProviders, encoder: JSONEncoder()
      )
    }
  }

  @discardableResult
  private func upsertEntry(
    _ entry: StoredEntry, bucket: Int? = nil, markAccessed: Bool
  ) -> BucketID {
    if let existing = entries[entry.key] {
      totalBytes += entry.byteCount - existing.stored.byteCount
      let sequence = markAccessed ? nextAccessSequence() : existing.accessSequence
      entries[entry.key] = EntryRecord(
        stored: entry, bucket: existing.bucket, accessSequence: sequence)
      if recencySeeded { recency.touch(entry.key) }
      recordStoredAtBounds(entry.storedAt)
      return BucketID(providerKey: entry.key.providerKey, bucket: existing.bucket)
    }
    let resolvedBucket = bucket ?? Self.bucketIndex(for: entry.key)
    let bucketID = BucketID(providerKey: entry.key.providerKey, bucket: resolvedBucket)
    let sequence = markAccessed ? nextAccessSequence() : 0
    entries[entry.key] = EntryRecord(
      stored: entry, bucket: resolvedBucket, accessSequence: sequence)
    bucketKeys[bucketID, default: []].insert(entry.key)
    if recencySeeded { recency.touch(entry.key) }
    totalBytes += entry.byteCount
    recordStoredAtBounds(entry.storedAt)
    return bucketID
  }

  @discardableResult
  private func removeEntry(forKey key: TranslationCacheKey) -> BucketID? {
    guard let record = entries.removeValue(forKey: key) else { return nil }
    if recencySeeded { recency.remove(key) }
    totalBytes -= record.stored.byteCount
    let bucketID = BucketID(providerKey: key.providerKey, bucket: record.bucket)
    bucketKeys[bucketID]?.remove(key)
    if bucketKeys[bucketID]?.isEmpty == true { bucketKeys.removeValue(forKey: bucketID) }
    if entries.isEmpty {
      recency = EntityRecency()
      recencySeeded = true
      oldestStoredAt = nil
      newestStoredAt = nil
    }
    return bucketID
  }

  private func evictAndPrune(now: Date, touchedBucket: BucketID?) -> Set<BucketID> {
    var dirty: Set<BucketID> = []
    if let touchedBucket { dirty.insert(touchedBucket) }

    if needsExpirationScan(now: now) {
      var expiredKeys: [TranslationCacheKey] = []
      var newOldest: Date?
      var newNewest: Date?
      for (key, record) in entries {
        let storedAt = record.stored.storedAt
        if !isValidAge(now.timeIntervalSince(storedAt)) {
          expiredKeys.append(key)
        } else {
          newOldest = newOldest.map { min($0, storedAt) } ?? storedAt
          newNewest = newNewest.map { max($0, storedAt) } ?? storedAt
        }
      }
      for key in expiredKeys {
        if let bucket = removeEntry(forKey: key) { dirty.insert(bucket) }
      }
      if !entries.isEmpty {
        oldestStoredAt = newOldest
        newestStoredAt = newNewest
      }
    }

    if entries.count > policy.maxEntries || totalBytes > policy.maxBytes {
      ensureRecencySeeded()
      while entries.count > policy.maxEntries || totalBytes > policy.maxBytes {
        guard let victim = recency.popOldest(), let bucket = removeEntry(forKey: victim) else {
          break
        }
        dirty.insert(bucket)
      }
    }
    return dirty
  }

  private func persistChanges(
    dirtyBuckets: Set<BucketID>,
    forceSplitProviders: Set<String> = [],
    encoder: JSONEncoder
  ) {
    let affectedProviders = forceSplitProviders.union(dirtyBuckets.map(\.providerKey))
    let providersToSplit = affectedProviders.intersection(unsplitProviders)

    var bucketsToPersist = dirtyBuckets
    if !providersToSplit.isEmpty {
      guard isSafeDirectory() else { return }
      for providerKey in providersToSplit {
        do {
          try FileManager.default.removeItem(at: wholeProviderShardURL(for: providerKey))
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
          // Already absent.
        } catch {
          bucketsToPersist = bucketsToPersist.filter { $0.providerKey != providerKey }
          continue
        }
        unsplitProviders.remove(providerKey)
        for bucketID in bucketKeys.keys where bucketID.providerKey == providerKey {
          bucketsToPersist.insert(bucketID)
        }
      }
    }

    // Remove emptied buckets before writing updates so cleared entries cannot reappear.
    var nonEmptyBuckets: [BucketID] = []
    for bucketID in bucketsToPersist {
      if let keys = bucketKeys[bucketID], !keys.isEmpty {
        nonEmptyBuckets.append(bucketID)
      } else {
        removeBucketFile(for: bucketID)
      }
    }
    for bucketID in nonEmptyBuckets {
      persistBucket(bucketID, encoder: encoder)
    }
  }

  private func persistBucket(_ bucketID: BucketID, encoder: JSONEncoder) {
    let bucketEntries = (bucketKeys[bucketID] ?? []).compactMap { entries[$0]?.stored }
    guard !bucketEntries.isEmpty else {
      removeBucketFile(for: bucketID)
      return
    }
    do {
      try ensureDirectoryExcludedFromBackup()
      let destination = bucketURL(for: bucketID)
      if let values = try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]),
        values.isSymbolicLink == true
      {
        try FileManager.default.removeItem(at: destination)
      }
      let envelope = ShardEnvelope(
        formatVersion: Self.formatVersion, providerKey: bucketID.providerKey,
        entries: bucketEntries)
      let data = try encoder.encode(envelope)
      try writer.write(
        data, to: destination, durable: false, createDirectoryIfMissing: true,
        stagingDirectory: directory, checkCancellation: false)
    } catch {
      directoryPrepared = false
      // Disposable cache write failures leave in-memory state intact without breaking reading.
    }
  }

  private func removeBucketFile(for bucketID: BucketID) {
    guard isSafeDirectory() else { return }
    try? FileManager.default.removeItem(at: bucketURL(for: bucketID))
  }

  private func removeProviderFilesOnDisk(for providerKey: String) {
    guard isSafeDirectory() else { return }
    let manager = FileManager.default
    let digest = Data(providerKey.utf8).sha256Hex
    let wholeName = "\(digest).json"
    let bucketPrefix = "\(digest)-"
    func removeIfNonDirectory(_ url: URL) {
      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values?.isSymbolicLink == true || values?.isDirectory != true else { return }
      try? manager.removeItem(at: url)
    }
    // Remove the unsplit shard first so an interruption cannot leave it behind after bucket deletes.
    removeIfNonDirectory(directory.appendingPathComponent(wholeName, isDirectory: false))
    guard
      let files = try? manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    else { return }
    for file in files {
      let name = file.lastPathComponent
      guard name.hasPrefix(bucketPrefix), file.pathExtension == "json" else { continue }
      removeIfNonDirectory(file)
    }
  }
}

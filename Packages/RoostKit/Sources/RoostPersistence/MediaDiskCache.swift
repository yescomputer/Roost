public import Foundation
public import RoostIdentity
public import RoostMedia

public enum MediaCacheError: Error, Sendable {
  case invalidData, invalidPolicy, wrongOwner, superseded, oversized, corruptIndex,
    sequenceExhausted, unsafePath
}
public struct MediaCachePolicy: Sendable {
  public let readFreshness: TimeInterval
  public let retention: TimeInterval
  public let cleanupInterval: TimeInterval
  public let orphanGrace: TimeInterval
  public let byteCapacity: Int
  public let maximumEntryBytes: Int
  public let maximumEntries: Int
  public static let standard = MediaCachePolicy(
    readFreshness: 86_400, retention: 60 * 86_400,
    cleanupInterval: 86_400, orphanGrace: 3_600, byteCapacity: 256 * 1_024 * 1_024,
    maximumEntryBytes: 32 * 1_024 * 1_024)
  public init(
    readFreshness: TimeInterval, retention: TimeInterval, cleanupInterval: TimeInterval,
    orphanGrace: TimeInterval, byteCapacity: Int, maximumEntryBytes: Int,
    maximumEntries: Int = 20_000
  ) {
    self.readFreshness = readFreshness
    self.retention = retention
    self.cleanupInterval = cleanupInterval
    self.orphanGrace = orphanGrace
    self.byteCapacity = byteCapacity
    self.maximumEntryBytes = maximumEntryBytes
    self.maximumEntries = maximumEntries
  }
  func validate() throws {
    guard
      [readFreshness, retention, cleanupInterval, orphanGrace].allSatisfy({
        $0.isFinite && $0 >= 0 && $0 <= 366 * 86_400 * 10
      }),
      byteCapacity >= 0, maximumEntries > 0, maximumEntryBytes > 0, maximumEntryBytes < Int.max
    else { throw MediaCacheError.invalidPolicy }
  }
}
public struct MediaCacheCleanup: Sendable, Equatable {
  public let removedEntries: Int
  public let removedOrphans: Int
  public let indexedBytes: Int?
  public let skipped: Bool
}
struct MediaCacheConfiguration: Sendable {
  let policy: MediaCachePolicy
  let files: MediaCacheFiles
  let beforeIndexCommit: @Sendable () throws -> Void
}

/// A dedicated ModelActor owns the cache context and file I/O, apart from user writes.
public struct MediaDiskCache: MediaByteCaching {
  private let access: MediaPersistenceAccess
  private let configuration: MediaCacheConfiguration
  private let clock: @Sendable () -> Date
  public init(
    persistence: PersistenceActor, root: URL, policy: MediaCachePolicy = .standard,
    clock: @escaping @Sendable () -> Date = { Date() }
  ) throws {
    try policy.validate()
    access = MediaPersistenceAccess(persistence)
    configuration = MediaCacheConfiguration(
      policy: policy, files: MediaCacheFiles(root: root), beforeIndexCommit: {})
    self.clock = clock
  }
  init(
    persistence: PersistenceActor, root: URL, policy: MediaCachePolicy = .standard,
    writer: AtomicCacheFile = AtomicCacheFile(), clock: @escaping @Sendable () -> Date = { Date() },
    beforeIndexCommit: @escaping @Sendable () throws -> Void
  ) throws {
    try policy.validate()
    access = MediaPersistenceAccess(persistence)
    configuration = MediaCacheConfiguration(
      policy: policy, files: MediaCacheFiles(root: root, writer: writer),
      beforeIndexCommit: beforeIndexCommit)
    self.clock = clock
  }
  public func load(_ key: MediaByteKey, owner: AccountRef? = nil) async throws -> MediaCachedBytes?
  {
    let persistence = await access.worker()
    return try await persistence.loadMedia(
      key, owner: owner, configuration: configuration, now: clock())
  }
  @discardableResult
  public func store(
    _ data: Data, for key: MediaByteKey, owner: AccountRef? = nil, maxAge: TimeInterval? = nil
  ) async throws -> MediaCachedBytes {
    let persistence = await access.worker()
    return try await persistence.storeMedia(
      data, key: key, owner: owner, maxAge: maxAge, configuration: configuration, now: clock())
  }
  public func remove(_ key: MediaByteKey, owner: AccountRef? = nil) async throws {
    let persistence = await access.worker()
    return try await persistence.removeMedia(key, owner: owner, configuration: configuration)
  }
  /// Batch recency updates before a controlled restart or a lifecycle flush. No media bytes change.
  public func flushAccesses() async throws {
    let persistence = await access.worker()
    try await persistence.flushMediaAccesses()
  }
  public func synchronizeAccount(_ owner: AccountRef) async {
    let persistence = await access.worker()
    await persistence.synchronizeMedia(owner)
  }
  public func clear(scope: MediaCacheScope, owner: AccountRef? = nil) async throws {
    let persistence = await access.worker()
    return try await persistence.clearMedia(
      scope: scope, owner: owner, configuration: configuration)
  }
  /// Keeps the public namespace and the given accounts; everything else is deleted.
  public func retainAccounts(_ accounts: Set<AccountID>) async throws {
    let persistence = await access.worker()
    let namespaces = try await persistence.retainMedia(accounts)
    try configuration.files.retainNamespaces(namespaces)
  }
  /// Disk space taken by cached media files, including any not yet indexed.
  public func storedBytes() throws -> Int {
    try RoostPersistence.storedBytes(under: configuration.files.root)
  }
  public func cleanup(force: Bool = false) async throws -> MediaCacheCleanup {
    let persistence = await access.worker()
    return try await persistence.cleanupMedia(
      configuration: configuration, now: clock(), force: force)
  }
}

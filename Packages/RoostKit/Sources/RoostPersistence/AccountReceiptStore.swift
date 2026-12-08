import CryptoKit
import Darwin
public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

public enum ReceiptStoreError: Error, Sendable, Equatable {
  case corrupt
  case exceedsBudget
}

/// Process-wide serialized persistence for additional durable receipt root and cache root manifests.
/// Guarantees cross-instance read-merge-write safety, symmetric validation of both loaded and newly
/// registered roots, transactional multi-manifest rollback on failure, fail-closed rejection of
/// corrupt or symlinked manifests, and zero redundant rewrites when the root set is unchanged.
package enum AdditionalRootManifest {
  private static let lock = Mutex<Void>(())

  private struct ServiceRootsRecord: Codable {
    let receiptRoots: [String]
    let cacheRoots: [String]
    let committedTokens: [UUID]?
  }

  private struct StagedRootEntry: Codable, Equatable {
    let path: String
    let commitFile: String
    let token: UUID
  }

  private struct VersionedFenceManifest: Codable, Equatable {
    let committed: [String]
    let staged: [StagedRootEntry]
  }

  package struct LoadedServiceRoots: Sendable {
    package let receiptRoots: Set<ApplicationSupportRoot>
    package let cacheRoots: Set<URL>
  }

  package static func isUnderTemporaryDirectory(_ url: URL, fileManager: FileManager = .default)
    -> Bool
  {
    let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
    let tempRoots = [
      fileManager.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path,
      "/tmp",
      "/private/tmp",
      "/var/tmp",
      "/private/var/tmp",
    ]
    return tempRoots.contains { root in
      let normalized = root.hasSuffix("/") ? String(root.dropLast()) : root
      return candidate == normalized || candidate.hasPrefix(normalized + "/")
    }
  }

  package static func loadStrict(
    manifestURL: URL, allowTemporaryForTesting: Bool
  ) throws -> Set<ApplicationSupportRoot> {
    try lock.withLock { _ in
      try loadReceiptRootsLocked(
        manifestURL: manifestURL, allowTemporaryForTesting: allowTemporaryForTesting)
    }
  }

  package static func register(
    _ extraRoot: ApplicationSupportRoot, manifestURL: URL, allowTemporaryForTesting: Bool
  ) throws -> Set<ApplicationSupportRoot> {
    try lock.withLock { _ in
      let validated = try validateReceiptRoot(
        extraRoot.url, allowTemporaryForTesting: allowTemporaryForTesting)
      var merged = try loadReceiptRootsLocked(
        manifestURL: manifestURL, allowTemporaryForTesting: allowTemporaryForTesting)
      if merged.insert(validated).inserted {
        try writeJSON(merged.map(\.url.path).sorted(), to: manifestURL)
      }
      return merged
    }
  }

  package static func loadServiceRootsStrict(
    manifestURL: URL, allowTemporaryForTesting: Bool
  ) throws -> LoadedServiceRoots {
    try lock.withLock { _ in
      try loadServiceRootsLocked(
        manifestURL: manifestURL, allowTemporaryForTesting: allowTemporaryForTesting
      ).roots
    }
  }

  /// Atomically registers `receiptRoot` and `cacheRoot` across both `durableReceipts`'s manifest
  /// (when `receiptRoot != durableReceipts.root`) and the DB-scoped `serviceManifestURL` under a
  /// single lock with a **single atomic commit point**:
  /// - When `serviceManifestURL != nil`, any new entry written to `durableReceipts`'s manifest is
  ///   tagged as `staged` referencing `(serviceManifestURL, token)` so readers ignore it unless
  ///   `serviceManifestURL` atomically commits `token`. Even if task cancellation, disk failure,
  ///   or permanent rollback failure interrupts registration before `serviceManifestURL` commits,
  ///   neither hot nor cold removal can ever delete the uncommitted candidate root.
  /// - Once `serviceManifestURL` commits, the fence manifest is best-effort promoted back to a
  ///   plain committed array; even if promotion fails, readers recognize `token` as committed.
  package static func registerTransactional(
    receiptRoot: ApplicationSupportRoot,
    cacheRoot: URL,
    durableReceipts: DurableAccountReceipts,
    serviceManifestURL: URL?,
    serviceAllowTemporaryForTesting: Bool
  ) throws {
    let updatedFenceRoots: Set<ApplicationSupportRoot>? = try lock.withLock { _ in
      // 1. Validate ALL incoming roots and existing manifests BEFORE writing a single byte.
      let needsFenceManifest = receiptRoot != durableReceipts.root
      var existingFencePaths: [String] = []
      var validatedFenceRoot: ApplicationSupportRoot? = nil
      var nextFenceRoots: Set<ApplicationSupportRoot>? = nil
      var priorFenceBytes: Data? = nil
      var fenceNeedsWrite = false
      if needsFenceManifest {
        let validatedForFence = try validateReceiptRoot(
          receiptRoot.url, allowTemporaryForTesting: durableReceipts.root.allowsTemporaryForTesting)
        validatedFenceRoot = validatedForFence
        var existingFence = try loadReceiptRootsLocked(
          manifestURL: durableReceipts.additionalRootsManifestURL,
          allowTemporaryForTesting: durableReceipts.root.allowsTemporaryForTesting)
        existingFencePaths = existingFence.map(\.url.path).sorted()
        priorFenceBytes = try readRawRegularFileIfPresent(
          durableReceipts.additionalRootsManifestURL)
        fenceNeedsWrite = existingFence.insert(validatedForFence).inserted
        nextFenceRoots = existingFence
      }

      var nextServiceRecord: ServiceRootsRecord? = nil
      var serviceNeedsWrite = false
      var commitToken: UUID? = nil
      if let serviceManifestURL {
        let validatedReceipt = try validateReceiptRoot(
          receiptRoot.url, allowTemporaryForTesting: serviceAllowTemporaryForTesting)
        let validatedCache = try validateCacheRoot(cacheRoot)
        let loadedService = try loadServiceRootsLocked(
          manifestURL: serviceManifestURL,
          allowTemporaryForTesting: serviceAllowTemporaryForTesting)
        var receipts = loadedService.roots.receiptRoots
        var caches = loadedService.roots.cacheRoots
        let addedReceipt = receipts.insert(validatedReceipt).inserted
        let addedCache = caches.insert(validatedCache).inserted
        serviceNeedsWrite = addedReceipt || addedCache || fenceNeedsWrite
        if serviceNeedsWrite {
          var tokens = loadedService.committedTokens
          if fenceNeedsWrite {
            let token = UUID()
            commitToken = token
            tokens.append(token)
            if tokens.count > 64 {
              tokens.removeFirst(tokens.count - 64)
            }
          }
          nextServiceRecord = ServiceRootsRecord(
            receiptRoots: receipts.map(\.url.path).sorted(),
            cacheRoots: caches.map(\.path).sorted(),
            committedTokens: tokens.isEmpty ? nil : tokens)
        }
      }

      // 2. Single-manifest path (in-memory DB without serviceManifestURL).
      if serviceManifestURL == nil {
        if fenceNeedsWrite, let nextFenceRoots {
          try writeJSON(
            nextFenceRoots.map(\.url.path).sorted(), to: durableReceipts.additionalRootsManifestURL)
        }
        return nextFenceRoots
      }

      // 3. Two-manifest path: stage on fence manifest (uncommitted until serviceManifestURL
      // commits `token`), then atomically commit `serviceManifestURL`.
      if fenceNeedsWrite, let validatedFenceRoot, let serviceManifestURL, let commitToken {
        let stagedManifest = VersionedFenceManifest(
          committed: existingFencePaths,
          staged: [
            StagedRootEntry(
              path: validatedFenceRoot.url.path,
              commitFile: serviceManifestURL.path,
              token: commitToken)
          ])
        try writeJSON(stagedManifest, to: durableReceipts.additionalRootsManifestURL)
      }
      if serviceNeedsWrite, let serviceManifestURL, let nextServiceRecord {
        do {
          try writeJSON(nextServiceRecord, to: serviceManifestURL)
        } catch {
          if fenceNeedsWrite {
            // Best-effort uncancelled restore; even if this fails permanently, the staged entry
            // remains uncommitted and is ignored by readers because `commitToken` was never written.
            restoreRawFile(priorFenceBytes, to: durableReceipts.additionalRootsManifestURL)
          }
          throw error
        }
      }
      // 4. Commit point succeeded: best-effort promote fence manifest to plain committed array.
      if fenceNeedsWrite, let nextFenceRoots {
        try? writeJSON(
          nextFenceRoots.map(\.url.path).sorted(),
          to: durableReceipts.additionalRootsManifestURL,
          checkCancellation: false)
      }
      return nextFenceRoots
    }
    if let updatedFenceRoots {
      durableReceipts.mergeInMemoryAdditionalRoots(updatedFenceRoots)
    }
  }

  private static func readRawRegularFileIfPresent(_ url: URL) throws -> Data? {
    var st = stat()
    if unsafe lstat(url.path, &st) != 0 {
      if errno == ENOENT { return nil }
      throw ReceiptStoreError.corrupt
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else { throw ReceiptStoreError.corrupt }
    return try Data(contentsOf: url)
  }

  private static func restoreRawFile(_ prior: Data?, to url: URL) {
    if let prior {
      try? AtomicCacheFile().write(prior, to: url, checkCancellation: false)
    } else {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private static func writeJSON<Value: Encodable>(
    _ value: Value, to url: URL, checkCancellation: Bool = true
  ) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(value)
    try AtomicCacheFile().write(data, to: url, checkCancellation: checkCancellation)
  }

  private static func isStagedEntryCommitted(_ entry: StagedRootEntry) -> Bool {
    guard !entry.commitFile.isEmpty else { return false }
    let commitURL = URL(fileURLWithPath: entry.commitFile)
    guard let data = try? readRawRegularFileIfPresent(commitURL),
      let record = try? JSONDecoder().decode(ServiceRootsRecord.self, from: data)
    else { return false }
    return record.committedTokens?.contains(entry.token) == true
  }

  private static func loadReceiptRootsLocked(
    manifestURL: URL, allowTemporaryForTesting: Bool
  ) throws -> Set<ApplicationSupportRoot> {
    guard let data = try readRawRegularFileIfPresent(manifestURL) else { return [] }
    if let paths = try? JSONDecoder().decode([String].self, from: data) {
      var loaded: Set<ApplicationSupportRoot> = []
      for path in paths {
        guard !path.isEmpty else { throw ReceiptStoreError.corrupt }
        loaded.insert(
          try validateReceiptRoot(
            URL(fileURLWithPath: path, isDirectory: true),
            allowTemporaryForTesting: allowTemporaryForTesting))
      }
      return loaded
    }
    if let versioned = try? JSONDecoder().decode(VersionedFenceManifest.self, from: data) {
      var loaded: Set<ApplicationSupportRoot> = []
      for path in versioned.committed {
        guard !path.isEmpty else { throw ReceiptStoreError.corrupt }
        loaded.insert(
          try validateReceiptRoot(
            URL(fileURLWithPath: path, isDirectory: true),
            allowTemporaryForTesting: allowTemporaryForTesting))
      }
      for entry in versioned.staged {
        guard !entry.path.isEmpty else { throw ReceiptStoreError.corrupt }
        let validated = try validateReceiptRoot(
          URL(fileURLWithPath: entry.path, isDirectory: true),
          allowTemporaryForTesting: allowTemporaryForTesting)
        if isStagedEntryCommitted(entry) {
          loaded.insert(validated)
        }
      }
      return loaded
    }
    throw ReceiptStoreError.corrupt
  }

  private static func loadServiceRootsLocked(
    manifestURL: URL, allowTemporaryForTesting: Bool
  ) throws -> (roots: LoadedServiceRoots, committedTokens: [UUID]) {
    guard let data = try readRawRegularFileIfPresent(manifestURL) else {
      return (LoadedServiceRoots(receiptRoots: [], cacheRoots: []), [])
    }
    let record: ServiceRootsRecord
    do {
      record = try JSONDecoder().decode(ServiceRootsRecord.self, from: data)
    } catch {
      throw ReceiptStoreError.corrupt
    }
    var receipts: Set<ApplicationSupportRoot> = []
    for path in record.receiptRoots {
      guard !path.isEmpty else { throw ReceiptStoreError.corrupt }
      receipts.insert(
        try validateReceiptRoot(
          URL(fileURLWithPath: path, isDirectory: true),
          allowTemporaryForTesting: allowTemporaryForTesting))
    }
    var caches: Set<URL> = []
    for path in record.cacheRoots {
      guard !path.isEmpty else { throw ReceiptStoreError.corrupt }
      caches.insert(try validateCacheRoot(URL(fileURLWithPath: path, isDirectory: true)))
    }
    return (
      LoadedServiceRoots(receiptRoots: receipts, cacheRoots: caches),
      record.committedTokens ?? []
    )
  }

  private static func validateReceiptRoot(
    _ url: URL, allowTemporaryForTesting: Bool
  ) throws -> ApplicationSupportRoot {
    do {
      if allowTemporaryForTesting {
        return try ApplicationSupportRoot.temporaryForTesting(url)
      }
      return try ApplicationSupportRoot.validated(url)
    } catch {
      throw ReceiptStoreError.corrupt
    }
  }

  private static func validateCacheRoot(_ url: URL) throws -> URL {
    guard url.isFileURL, !url.path.isEmpty else { throw ReceiptStoreError.corrupt }
    let standardized = URL(fileURLWithPath: url.standardizedFileURL.path, isDirectory: true)
    let resolved = standardized.resolvingSymlinksInPath().path
    if resolved == "/dev" || resolved.hasPrefix("/dev/") {
      throw ReceiptStoreError.corrupt
    }
    var st = stat()
    if unsafe lstat(standardized.path, &st) == 0 {
      if (st.st_mode & S_IFMT) == S_IFLNK || (st.st_mode & S_IFMT) != S_IFDIR {
        throw ReceiptStoreError.corrupt
      }
    }
    return standardized
  }
}

/// Owner-partitioned file receipt storage outside cache cleanup. Enforces synchronized owner
/// authorization on every read/write and applies the same `maximumBytes` cap on both write and read.
/// When bound to a shared `DurableAccountReceipts` fence, every write enters the per-account
/// removal barrier so account removal drains active writers before deleting files on disk.
struct AccountReceiptStorage {
  let root: URL
  private let folders: Bool
  private let fence: DurableAccountReceipts?
  private var owners: Set<AccountRef> = []
  private var synchronized = false

  init(
    root: ApplicationSupportRoot, name: String, folders: Bool,
    fence: DurableAccountReceipts? = nil
  ) {
    self.root = root.url.appendingPathComponent(name, isDirectory: true)
    self.folders = folders
    self.fence = fence
  }

  /// Updates the in-memory set of authorized session references without deleting files on disk,
  /// preventing corrupted registration rows from causing unremoved accounts' receipts to be wiped.
  /// Still validates that an existing journal root is a real directory (not a file or symlink) so
  /// storage corruption fails closed.
  mutating func synchronize(_ owners: Set<AccountRef>) throws {
    if FileManager.default.fileExists(atPath: root.path) {
      let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard values.isDirectory == true, values.isSymbolicLink != true else {
        throw ReceiptStoreError.corrupt
      }
    }
    self.owners = owners
    synchronized = true
  }

  /// Authoritatively revokes in-memory authorization and deletes on-disk receipt files for one
  /// explicitly removed account.
  mutating func removeAccount(_ account: AccountID) throws {
    owners = owners.filter { $0.id != account }
    let entry = root.appendingPathComponent(
      try AccountDigest.of(account) + (folders ? "" : ".json"))
    do {
      try FileManager.default.removeItem(at: entry)
    } catch CocoaError.fileNoSuchFile {
      return
    }
  }

  func file(_ owner: AccountRef) throws -> URL {
    try ownerEntry(owner).appendingPathExtension("json")
  }

  func file(_ owner: AccountRef, item: some Encodable) throws -> URL {
    try ownerEntry(owner).appendingPathComponent(try Data.sortedJSON(item).sha256Hex + ".json")
  }

  /// Nil when absent; `corrupt` when the file is not a bounded, decodable regular file.
  func read<Record: Decodable>(_ url: URL, maximumBytes: Int, corrupt: any Error) throws
    -> Record?
  {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    guard
      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
      values.isRegularFile == true, values.isSymbolicLink != true,
      let bytes = try? Data(contentsOf: url), bytes.count <= maximumBytes,
      let record = try? JSONDecoder().decode(Record.self, from: bytes)
    else { throw corrupt }
    return record
  }

  /// Encodes and verifies `data.count <= maximumBytes` BEFORE touching disk via atomic rename.
  /// Participates in the shared `DurableAccountReceipts` write fence when attached.
  /// An exclusive claim returns the locked file to its sender and cannot replace an existing one.
  func write(
    _ record: some Encodable, to url: URL, owner: AccountRef? = nil, maximumBytes: Int,
    tooLarge: any Error, onExclusiveClaim: ((FileHandle) -> Void)? = nil
  ) throws {
    let data = try JSONEncoder().encode(record)
    guard data.count <= maximumBytes else { throw tooLarge }
    let save = { try AtomicCacheFile().write(data, to: url, onExclusiveClaim: onExclusiveClaim) }
    if let fence, let owner {
      try fence.withWrite(owner: owner, save)
    } else if let fence {
      try fence.withWrite(accountFromPath: url, save)
    } else {
      try save()
    }
  }

  /// The owner's item files, for a ledger kept in per-account folders.
  func items(_ owner: AccountRef) throws -> [URL] {
    let folder = try ownerEntry(owner)
    guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
    let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else {
      throw ReceiptStoreError.corrupt
    }
    return try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    ).filter { $0.pathExtension == "json" }
  }

  func remove(_ url: URL) throws {
    if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
  }

  private func ownerEntry(_ owner: AccountRef) throws -> URL {
    guard synchronized, owners.contains(owner) else { throw OwnershipError.superseded }
    if let fence, !fence.isAdmitted(owner: owner) {
      throw OwnershipError.superseded
    }
    return root.appendingPathComponent(try AccountDigest.of(owner.id))
  }
}

/// Authoritative per-account barrier and remover covering ALL durable Application Support receipt
/// ledgers (8 receipt journals, `SensitiveSettingsJournal`, and `ListBannerFileJournal`).
///
/// Shares a single write/removal fence with live journal instances so `AccountService.remove`
/// closes admission, drains in-flight disk writes, revokes live journal actor state, and removes
/// on-disk files before `completeRemoval` commits — preventing both complement sweeps on corrupt
/// registration rows and post-removal resurrection by an in-flight writer.
public final class DurableAccountReceipts: AccountReceiptRemoving, Sendable {
  private struct Ledger: Sendable {
    let name: String
    let folders: Bool
  }

  private struct FenceState: Sendable {
    var hasSynchronized = false
    var lastRevision: UInt64 = 0
    var admitted: [AccountID: UInt64] = [:]
    var lastKnownGenerations: [AccountID: UInt64] = [:]
    var retiredGenerations: [AccountID: UInt64] = [:]
    var removing: Set<AccountID> = []
    var inFlight: [AccountID: Int] = [:]
    var inFlightByDigest: [String: Int] = [:]
    var drainWaiters: [AccountID: [CheckedContinuation<Void, Never>]] = [:]
    var drainDigestWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    var removers: [UUID: @Sendable (AccountID) async throws -> Void] = [:]
    var additionalRoots: Set<ApplicationSupportRoot> = []
  }

  private static let ledgers: [Ledger] = [
    Ledger(name: "PollVotes", folders: true),
    Ledger(name: "PostInteractions", folders: true),
    Ledger(name: "ChatOutbox", folders: false),
    Ledger(name: "ListCreation", folders: false),
    Ledger(name: "ListDeletion", folders: true),
    Ledger(name: "ListBanners", folders: true),
    Ledger(name: "MutedKeywords", folders: false),
    Ledger(name: "ProfileEditing", folders: false),
  ]

  public let root: ApplicationSupportRoot
  private let state = Mutex(FenceState())
  private let onBeforeWrite: (@Sendable (AccountID) -> Void)?

  public init(root: ApplicationSupportRoot) {
    self.root = root
    self.onBeforeWrite = nil
    loadPersistedAdditionalRoots()
  }

  package init(
    root: ApplicationSupportRoot, onBeforeWrite: (@Sendable (AccountID) -> Void)? = nil
  ) {
    self.root = root
    self.onBeforeWrite = onBeforeWrite
    loadPersistedAdditionalRoots()
  }

  private static let additionalRootsFilename = "additional-roots-v1.json"

  fileprivate var additionalRootsManifestURL: URL {
    root.url.appendingPathComponent(Self.additionalRootsFilename)
  }

  fileprivate func mergeInMemoryAdditionalRoots(_ roots: Set<ApplicationSupportRoot>) {
    let filtered = roots.filter { $0 != root }
    if !filtered.isEmpty {
      state.withLock { $0.additionalRoots.formUnion(filtered) }
    }
  }

  private func loadPersistedAdditionalRoots() {
    if let loaded = try? AdditionalRootManifest.loadStrict(
      manifestURL: additionalRootsManifestURL,
      allowTemporaryForTesting: root.allowsTemporaryForTesting)
    {
      let filtered = loaded.filter { $0 != root }
      if !filtered.isEmpty {
        state.withLock { $0.additionalRoots.formUnion(filtered) }
      }
    }
  }

  /// Registers and durably persists an additional receipt root using a process-wide serialized
  /// read-merge-write so concurrent instances sharing `root` never overwrite each other's roots,
  /// storage write failures never poison in-memory state (allowing retries), and corrupt manifests
  /// fail closed.
  public func registerAdditionalRoot(_ extraRoot: ApplicationSupportRoot) throws {
    guard extraRoot != root else { return }
    let merged = try AdditionalRootManifest.register(
      extraRoot, manifestURL: additionalRootsManifestURL,
      allowTemporaryForTesting: root.allowsTemporaryForTesting)
    let filtered = merged.filter { $0 != root }
    state.withLock { $0.additionalRoots.formUnion(filtered) }
  }

  @discardableResult
  public func registerRemover(_ remover: @escaping @Sendable (AccountID) async throws -> Void)
    -> UUID
  {
    let id = UUID()
    state.withLock { $0.removers[id] = remover }
    return id
  }

  public func unregisterRemover(_ id: UUID) {
    _ = state.withLock { $0.removers.removeValue(forKey: id) }
  }

  public func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
    state.withLock { s in
      if revision > 0 {
        guard revision >= s.lastRevision else { return }
        s.lastRevision = revision
      }
      s.hasSynchronized = true
      var next: [AccountID: UInt64] = [:]
      for ref in owners {
        let retired = s.retiredGenerations[ref.id] ?? 0
        guard ref.sessionGeneration > retired else { continue }
        if let existing = next[ref.id] {
          next[ref.id] = max(existing, ref.sessionGeneration)
        } else {
          next[ref.id] = ref.sessionGeneration
        }
        s.lastKnownGenerations[ref.id] = max(
          s.lastKnownGenerations[ref.id] ?? 0, ref.sessionGeneration)
        s.removing.remove(ref.id)
      }
      s.admitted = next
    }
  }

  public func beginRemoval(_ owner: AccountID) {
    state.withLock { s in
      s.removing.insert(owner)
      let current = s.admitted.removeValue(forKey: owner) ?? 0
      let lastKnown = s.lastKnownGenerations[owner] ?? 0
      let ceiling = max(current, lastKnown)
      if ceiling > 0 {
        s.retiredGenerations[owner] = max(s.retiredGenerations[owner] ?? 0, ceiling)
      }
    }
  }

  package func isAdmitted(owner: AccountRef) -> Bool {
    state.withLock { s in
      guard !s.removing.contains(owner.id) else { return false }
      guard owner.sessionGeneration > (s.retiredGenerations[owner.id] ?? 0) else { return false }
      if s.hasSynchronized {
        return s.admitted[owner.id] == owner.sessionGeneration
      }
      return true
    }
  }

  package func isRemoving(_ account: AccountID) -> Bool {
    state.withLock { $0.removing.contains(account) }
  }

  package func withWrite<Value>(owner: AccountRef, _ operation: () throws -> Value) throws -> Value
  {
    try state.withLock { s in
      guard !s.removing.contains(owner.id),
        owner.sessionGeneration > (s.retiredGenerations[owner.id] ?? 0)
      else { throw OwnershipError.superseded }
      if s.hasSynchronized {
        guard s.admitted[owner.id] == owner.sessionGeneration else {
          throw OwnershipError.superseded
        }
      }
      s.inFlight[owner.id, default: 0] += 1
    }
    defer { leaveWrite(account: owner.id) }
    onBeforeWrite?(owner.id)
    guard isAdmitted(owner: owner) else { throw OwnershipError.superseded }
    return try operation()
  }

  package func withWrite<Value>(account: AccountID, _ operation: () throws -> Value) throws
    -> Value
  {
    try state.withLock { s in
      guard !s.removing.contains(account) else { throw OwnershipError.superseded }
      s.inFlight[account, default: 0] += 1
    }
    defer { leaveWrite(account: account) }
    onBeforeWrite?(account)
    guard !isRemoving(account) else { throw OwnershipError.superseded }
    return try operation()
  }

  fileprivate func withWrite<Value>(accountFromPath url: URL, _ operation: () throws -> Value)
    throws -> Value
  {
    let digest = Self.accountDigest(from: url)
    try state.withLock { s in
      for removed in s.removing {
        if (try? AccountDigest.of(removed)) == digest {
          throw OwnershipError.superseded
        }
      }
      s.inFlightByDigest[digest, default: 0] += 1
    }
    defer { leaveDigestWrite(digest) }
    if let hook = onBeforeWrite {
      let matched = state.withLock { s -> AccountID? in
        s.admitted.keys.first { (try? AccountDigest.of($0)) == digest }
          ?? s.removing.first { (try? AccountDigest.of($0)) == digest }
      }
      if let matched { hook(matched) }
    }
    let stillRemoving = state.withLock { s in
      s.removing.contains { (try? AccountDigest.of($0)) == digest }
    }
    guard !stillRemoving else { throw OwnershipError.superseded }
    return try operation()
  }

  private static func accountDigest(from url: URL) -> String {
    let last = url.lastPathComponent
    if last.hasSuffix(".json") {
      let stem = String(last.dropLast(5))
      let parent = url.deletingLastPathComponent().lastPathComponent
      if ledgers.contains(where: { $0.name == parent }) {
        return stem
      }
      return parent
    }
    return last
  }

  private func leaveWrite(account: AccountID) {
    let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
      let remaining = max(0, (s.inFlight[account] ?? 1) - 1)
      if remaining == 0 {
        s.inFlight.removeValue(forKey: account)
        return s.drainWaiters.removeValue(forKey: account) ?? []
      }
      s.inFlight[account] = remaining
      return []
    }
    for waiter in waiters { waiter.resume() }
  }

  private func leaveDigestWrite(_ digest: String) {
    let waiters: [CheckedContinuation<Void, Never>] = state.withLock { s in
      let remaining = max(0, (s.inFlightByDigest[digest] ?? 1) - 1)
      if remaining == 0 {
        s.inFlightByDigest.removeValue(forKey: digest)
        return s.drainDigestWaiters.removeValue(forKey: digest) ?? []
      }
      s.inFlightByDigest[digest] = remaining
      return []
    }
    for waiter in waiters { waiter.resume() }
  }

  private func drainWrites(for owner: AccountID) async {
    let digest = (try? AccountDigest.of(owner)) ?? ""
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let ready = state.withLock { s -> Bool in
        if (s.inFlight[owner] ?? 0) == 0 { return true }
        s.drainWaiters[owner, default: []].append(continuation)
        return false
      }
      if ready { continuation.resume() }
    }
    if !digest.isEmpty {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let ready = state.withLock { s -> Bool in
          if (s.inFlightByDigest[digest] ?? 0) == 0 { return true }
          s.drainDigestWaiters[digest, default: []].append(continuation)
          return false
        }
        if ready { continuation.resume() }
      }
    }
  }

  public func drainAndRemoveAccount(_ owner: AccountID) async throws {
    beginRemoval(owner)
    await drainWrites(for: owner)
    let removers = state.withLock { Array($0.removers.values) }
    for remover in removers {
      try await remover(owner)
    }
    try removeAccount(owner)
  }

  public func removeAccount(_ owner: AccountID) throws {
    let persisted = try AdditionalRootManifest.loadStrict(
      manifestURL: additionalRootsManifestURL,
      allowTemporaryForTesting: root.allowsTemporaryForTesting)
    let inMemory = state.withLock { s -> Set<ApplicationSupportRoot> in
      s.additionalRoots.formUnion(persisted.filter { $0 != root })
      return s.additionalRoots
    }
    var targets: [ApplicationSupportRoot] = [root]
    for extra in inMemory.sorted(by: { $0.url.path < $1.url.path }) where extra != root {
      targets.append(extra)
    }
    for targetRoot in targets {
      try removeAccount(owner, under: targetRoot)
    }
  }

  private func removeAccount(_ owner: AccountID, under targetRoot: ApplicationSupportRoot) throws {
    let digest = try AccountDigest.of(owner)
    for ledger in Self.ledgers {
      let entry = targetRoot.url
        .appendingPathComponent(ledger.name, isDirectory: true)
        .appendingPathComponent(digest + (ledger.folders ? "" : ".json"))
      do {
        try FileManager.default.removeItem(at: entry)
      } catch CocoaError.fileNoSuchFile {
        continue
      }
    }
    // Remove SensitiveSettingsJournal ledger file (`sensitive-media-changes-v1`).
    let sensitiveKey = SHA256.hash(data: Data(owner.storageKey.utf8)).lowercaseHex
    let sensitiveFile = targetRoot.url
      .appendingPathComponent("sensitive-media-changes-v1", isDirectory: true)
      .appendingPathComponent(sensitiveKey + ".json")
    do {
      try FileManager.default.removeItem(at: sensitiveFile)
    } catch CocoaError.fileNoSuchFile {}
    // Remove ListBannerPreparation receipts and copied banner directories owned by `owner` using
    // the single authoritative, directory/symlink/version/UUID-validated ListBannerFileJournal
    // cleanup implementation so hot and cold removal paths have identical fail-closed semantics.
    try ListBannerFileJournal(root: targetRoot).removeAccount(owner)
  }
}

/// An account's storage digest, computed once per process. The fence compares digests under its
/// lock; hashing every admitted account there on each write held the lock for a SHA-256 each.
enum AccountDigest {
  private static let known = Mutex<[AccountID: String]>([:])
  static func of(_ account: AccountID) throws -> String {
    if let digest = known.withLock({ $0[account] }) { return digest }
    let digest = try Data.sortedJSON(account).sha256Hex
    known.withLock { $0[account] = digest }
    return digest
  }
}

public import Foundation
public import RoostDomain
public import RoostIdentity
import Synchronization

extension TimelineFileCache {
  /// Drops the resident pages and viewports of the queries `matching` selects.
  func forgetPages(matching: (QueryIdentity) -> Bool) {
    memory.removeAll(where: matching)
    memoryQueries = memoryQueries.filter { !matching($0) }
    for query in latestViewports.keys where matching(query) {
      latestViewports.removeValue(forKey: query)
    }
  }

  func remember(_ envelope: Envelope, for query: QueryIdentity, cost: Int) {
    memory.insert(envelope, for: query, cost: cost)
    memoryQueries.removeAll { $0 == query }
    memoryQueries.append(query)
    let limit = max(16, policy.memoryEntries * 2)
    if memoryQueries.count > limit { memoryQueries.removeFirst(memoryQueries.count - limit) }
  }

  /// Loads the account's confirmed facts. A damaged overlay or journal resets the account's
  /// disposable partition (reported as `true`) so later reads and writes recover.
  @discardableResult
  func ensureConfirmedFacts(
    owner: AccountRef, persistBase: Bool = true, credentialRevision: UInt64? = nil,
    pollDisk: Bool = true
  ) throws -> Bool {
    let reset = try confirmedFacts.ensureOverlay(
      owner: owner, persistBase: persistBase, credentialRevision: credentialRevision,
      pollDisk: pollDisk)
    if reset {
      forgetPages { $0.account == owner.id }
      mentionIndexes.removeValue(forKey: owner.id)
    }
    return reset
  }

  /// Saved snapshots of one account partition, newest first, with the metadata read once.
  private func recentSnapshots(_ owner: AccountRef) throws -> [(url: URL, size: Int)] {
    let folder = directory.appendingPathComponent(try digest(owner.id), isDirectory: true)
    try rejectSymlink(directory)
    try rejectSymlink(folder)
    guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
    struct Snapshot {
      let url: URL
      let modified: Date
      let size: Int
    }
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    var snapshots: [Snapshot] = []
    for url in try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: Array(keys))
    where url.pathExtension == "snapshot"
      && isDigest(url.deletingPathExtension().lastPathComponent)
    {
      let values = try? url.resourceValues(forKeys: keys)
      snapshots.append(
        Snapshot(
          url: url, modified: values?.contentModificationDate ?? .distantPast,
          size: values?.fileSize ?? 0))
    }
    snapshots.sort { a, b in
      a.modified == b.modified
        ? a.url.lastPathComponent < b.url.lastPathComponent
        : a.modified > b.modified
    }
    return snapshots.map { (url: $0.url, size: $0.size) }
  }

  /// Most recent snapshots and bytes a lookup decodes from disk before giving up.
  private static let lookupSnapshots = 16
  private static let lookupBytes = 8 * 1_024 * 1_024

  /// Decodes up to `lookupSnapshots` recent pages within `lookupBytes`, newest first.
  private func scanRecentPages(
    _ owner: AccountRef, _ visit: (Envelope) throws -> Bool
  ) throws {
    let budget = min(policy.byteCapacity, Self.lookupBytes)
    var bytes = 0
    for (file, size) in try recentSnapshots(owner).prefix(Self.lookupSnapshots) {
      try Task.checkCancellation()
      try rejectSymlink(file)
      guard size > 0, size <= policy.maximumEntryBytes, size <= budget - bytes else { continue }
      guard let data = try? boundedRead(file), data.count <= budget - bytes else { continue }
      bytes += data.count
      guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
        envelope.formatVersion == Self.formatVersion, envelope.archive.query.account == owner.id,
        (try? envelope.archive.validate()) != nil
      else { continue }
      if try visit(envelope) { return }
    }
  }

  public func entityArchive(query: QueryIdentity, owner: AccountRef) throws -> TimelineArchive? {
    try validate(owner, query: query)
    try ensureConfirmedFacts(owner: owner, persistBase: false, pollDisk: false)
    guard [TimelineKind.post, .user, .userName].contains(query.timeline), let target = query.owner
    else {
      return nil
    }
    func contains(_ archive: TimelineArchive) -> Bool {
      switch query.timeline {
      case .post: archive.posts.contains { $0.post.id.postID == target }
      case .user: archive.users.contains { $0.id.userID == target }
      default: archive.users.contains { $0.username?.lowercased() == target.lowercased() }
      }
    }
    // Resident pages first; the disk scan is bounded to the most recent snapshots.
    for resident in memoryQueries.reversed() where resident.account == owner.id {
      guard let envelope = memory.value(for: resident), contains(envelope.archive) else { continue }
      return try confirmedFacts.apply(
        envelope.archive, account: owner.id, pageRevision: envelope.overlayRevision ?? 0)
    }
    var found: TimelineArchive?
    try scanRecentPages(owner) { envelope in
      guard contains(envelope.archive) else { return false }
      found = try confirmedFacts.apply(
        envelope.archive, account: owner.id, pageRevision: envelope.overlayRevision ?? 0)
      return true
    }
    return found
  }

  /// Best-effort mention suggestions from this account's saved users. Scan at most 16 recent
  /// snapshots / 8 MiB and keep at most 500 user identities, then return up to 8 matches. The
  /// user set is kept in memory until a page write, clear or confirmation changes it (or a
  /// minute passes), so typing a handle does not decode snapshots per keystroke. No separate
  /// persistent index, network request or touch-on-read extends their cache lifetime.
  public func mentionSuggestions(prefix: String, owner: AccountRef, now: Date = Date()) throws
    -> [MentionCandidate]
  {
    try validateOwner(owner)
    try ensureConfirmedFacts(owner: owner, persistBase: false, pollDisk: false)
    guard prefix.utf8.count <= 15 else { return [] }
    let revision = confirmedFacts.revision(for: owner.id)
    let users: [UserIdentity: (UserRecord, Date)]
    if let index = mentionIndexes[owner.id], index.overlayRevision == revision,
      now >= index.builtAt, now.timeIntervalSince(index.builtAt) < 60
    {
      users = index.users
    } else {
      var collected: [UserIdentity: (UserRecord, Date)] = [:]
      try scanRecentPages(owner) { envelope in
        let age = now.timeIntervalSince(envelope.storedAt)
        guard age.isFinite, age >= 0, age <= policy.retention else { return false }
        let saved = try confirmedFacts.apply(
          envelope.archive, account: owner.id, pageRevision: envelope.overlayRevision ?? 0)
        for user in saved?.users ?? [] {
          let date = user.fetchedAt ?? envelope.archive.fetchedAt ?? envelope.storedAt
          if let existing = collected[user.id], existing.1 >= date { continue }
          guard collected[user.id] != nil || collected.count < 500 else { continue }
          collected[user.id] = (user, date)
        }
        return false
      }
      users = collected
      mentionIndexes[owner.id] = MentionIndex(
        overlayRevision: revision, builtAt: now, users: collected)
    }
    let prefix = prefix.lowercased()
    let candidates = users.values.compactMap { value -> MentionCandidate? in
      let user = value.0
      guard user.visibility == nil || user.visibility == .visible, let username = user.username,
        let candidate = MentionCandidate(id: user.id, name: user.name, username: username),
        prefix.isEmpty || username.lowercased().hasPrefix(prefix)
          || candidate.name.localizedStandardContains(prefix)
      else { return nil }
      return candidate
    }
    func rank(_ item: MentionCandidate) -> Int {
      let name = item.username.lowercased()
      if name == prefix { return 0 }
      return name.hasPrefix(prefix) ? 1 : 2
    }
    return Array(
      candidates.sorted {
        if rank($0) != rank($1) { return rank($0) < rank($1) }
        let a = $0.username.lowercased()
        let b = $1.username.lowercased()
        return a == b ? $0.id.userID < $1.id.userID : a < b
      }.prefix(8))
  }

  /// Cleanup is explicitly scheduled, never a side effect of a read or freshness classification.
  /// It runs on this actor, the root's only writer, so one enumeration measures every file.
  public func cleanup(now: Date = Date(), force: Bool = false) throws -> CacheCleanup {
    guard !isClosed else { throw TimelineCacheError.superseded }
    if !force, let lastCleanup, now >= lastCleanup,
      now.timeIntervalSince(lastCleanup) < policy.cleanupInterval
    {
      return CacheCleanup(removedFiles: 0, remainingBytes: 0, skipped: true)
    }
    try rejectSymlink(directory)
    let manager = FileManager.default
    guard manager.fileExists(atPath: directory.path) else {
      lastCleanup = now
      return CacheCleanup(removedFiles: 0, remainingBytes: 0, skipped: false)
    }
    struct File {
      let url: URL
      let bytes: Int
      let storedAt: Date
      let partitionDigest: String
      let expectedIdentity: TimelineViewportFile.ContentIdentity?
      let expectedViewportBytes: Data?
    }
    struct RawFileStamp: Equatable {
      let dev: dev_t
      let ino: ino_t
      let size: Int64
      let mtimeSec: Int
      let mtimeNsec: Int
    }
    func fileStamp(_ url: URL) -> RawFileStamp? {
      var info = stat()
      guard unsafe lstat(url.path, &info) == 0 else { return nil }
      guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
      return RawFileStamp(
        dev: info.st_dev, ino: info.st_ino, size: info.st_size,
        mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec)
    }
    func actualRegularFileSize(_ url: URL) -> Int {
      guard let stamp = fileStamp(url), stamp.size > 0 else { return 0 }
      return Int(stamp.size)
    }
    func readBoundedViewportBytes(_ viewportURL: URL) -> Data? {
      do {
        try rejectSymlink(viewportURL)
        guard FileManager.default.fileExists(atPath: viewportURL.path) else { return nil }
        guard fileStamp(viewportURL) != nil else { return nil }
        let data = try boundedRead(viewportURL, maximumBytes: TimelineViewportFile.maximumBytes)
        guard data.count <= TimelineViewportFile.maximumBytes else { return nil }
        return data
      } catch {
        return nil
      }
    }
    func withPartitionLock<Value>(partitionDigest: String, _ operation: () throws -> Value) throws
      -> Value
    {
      if let authority = credentialAuthority {
        return try authority.withPartitionPublishLock(partitionDigest: partitionDigest, operation)
      }
      return try withLocalPartitionPublishLock(partitionDigest: partitionDigest, operation)
    }
    /// Deletes a disposable cached snapshot and its sidecar viewport under the partition publish
    /// lock ONLY IF its on-disk identity (and optionally exact viewport bytes) still match what
    /// maintenance scanned. Does not require an active session generation so expired and
    /// over-budget pages of recovery-failed (`sessionGeneration == 0`) accounts are still evicted.
    func removeSnapshotIfUnchanged(
      _ url: URL, partitionDigest: String,
      expectedIdentity: TimelineViewportFile.ContentIdentity,
      expectedViewportBytes: Data?,
      checkViewport: Bool = true
    ) throws -> Bool {
      let maxBytes = policy.maximumEntryBytes
      let viewportURL = TimelineViewportFile.location(url)
      return try withPartitionLock(partitionDigest: partitionDigest) {
        guard FileManager.default.fileExists(atPath: url.path),
          (try? TimelineViewportFile.ContentIdentity(url, maximumBytes: maxBytes))
            == expectedIdentity
        else { return false }
        if checkViewport, readBoundedViewportBytes(viewportURL) != expectedViewportBytes {
          return false
        }
        do {
          try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
          return false
        }
        try self.removeViewport(for: url)
        return true
      }
    }
    func removeCorruptSnapshotIfUnchanged(
      _ url: URL, partitionDigest: String, expectedStamp: RawFileStamp,
      expectedIdentity: TimelineViewportFile.ContentIdentity?
    ) throws -> Bool {
      let maxBytes = policy.maximumEntryBytes
      return try withPartitionLock(partitionDigest: partitionDigest) {
        guard fileStamp(url) == expectedStamp,
          expectedIdentity == nil
            || (try? TimelineViewportFile.ContentIdentity(url, maximumBytes: maxBytes))
              == expectedIdentity
        else { return false }
        try FileManager.default.removeItem(at: url)
        try self.removeViewport(for: url)
        return true
      }
    }
    var files: [File] = []
    var removed = 0
    var total = 0
    /// Partition-relative names of snapshots whose resident copies must be dropped.
    var changedPaths: Set<String> = []
    func pageName(_ url: URL) -> String {
      url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent
    }
    /// Counts a kept snapshot (and its viewport) toward the budget; only an `expectedIdentity`
    /// makes it evictable.
    func keep(
      _ url: URL, bytes: Int? = nil, storedAt: Date, partitionDigest: String,
      expectedIdentity: TimelineViewportFile.ContentIdentity? = nil,
      expectedViewportBytes: Data? = nil
    ) throws {
      let snapshotBytes = bytes ?? actualRegularFileSize(url)
      guard snapshotBytes > 0 else { return }
      let combined = snapshotBytes + (try viewportBytes(for: url))
      files.append(
        File(
          url: url, bytes: combined, storedAt: storedAt, partitionDigest: partitionDigest,
          expectedIdentity: expectedIdentity, expectedViewportBytes: expectedViewportBytes))
      total += combined
    }
    for partition in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    {
      guard isDigest(partition.lastPathComponent) else { continue }
      try rejectSymlink(partition)
      let partitionDigest = partition.lastPathComponent
      var accounts: Set<AccountID> = []
      for file in try manager.contentsOfDirectory(
        at: partition, includingPropertiesForKeys: [.isRegularFileKey])
      {
        if file.pathExtension == "viewport",
          isDigest(file.deletingPathExtension().lastPathComponent)
        {
          let snapshotPath = file.deletingPathExtension().appendingPathExtension("snapshot").path
          try withPartitionLock(partitionDigest: partitionDigest) {
            guard FileManager.default.fileExists(atPath: file.path),
              !FileManager.default.fileExists(atPath: snapshotPath)
            else { return }
            try self.rejectSymlink(file)
            try FileManager.default.removeItem(at: file)
          }
          continue
        }
        guard file.pathExtension == "snapshot",
          isDigest(file.deletingPathExtension().lastPathComponent)
        else { continue }
        guard let initialStamp = fileStamp(file) else { continue }
        let bytes = Int(initialStamp.size)
        // Capture snapshot identity BEFORE reading & decoding so `old` and
        // `originalSnapshotIdentity` are bound to the exact same file version.
        var originalSnapshotIdentity: TimelineViewportFile.ContentIdentity?
        var envelope: Envelope?
        if bytes <= policy.maximumEntryBytes {
          originalSnapshotIdentity = try? TimelineViewportFile.ContentIdentity(
            file, maximumBytes: policy.maximumEntryBytes)
          if let identity = originalSnapshotIdentity {
            let rawSnapshot = try boundedRead(file)
            let afterIdentity = try? TimelineViewportFile.ContentIdentity(
              file, maximumBytes: policy.maximumEntryBytes)
            guard rawSnapshot.count == identity.bytes, afterIdentity == identity else {
              // Changed while sampling: count its live size and leave it intact.
              try keep(file, storedAt: now, partitionDigest: partitionDigest)
              continue
            }
            envelope = try? JSONDecoder().decode(Envelope.self, from: rawSnapshot)
          } else if fileStamp(file) != initialStamp {
            try keep(file, storedAt: now, partitionDigest: partitionDigest)
            continue
          }
        }
        if let old = envelope, let originalSnapshotIdentity,
          old.formatVersion == Self.formatVersion,
          now.timeIntervalSince(old.storedAt) <= policy.retention,
          (try? old.archive.validate()) != nil,
          try digest(old.archive.query.account) == partitionDigest
        {
          let account = old.archive.query.account
          let owner = AccountRef(id: account, sessionGeneration: generations[account] ?? 0)
          let viewportPath = TimelineViewportFile.location(file)
          let originalViewportBytes = readBoundedViewportBytes(viewportPath)
          if let authority = credentialAuthority, !authority.isSessionCurrent(account: owner) {
            // Recovery-failed (`sessionGeneration == 0`) or inactive accounts must not fold
            // overlays onto disk, but their disposable snapshots remain eligible for byte-budget
            // eviction so they never squeeze out healthy accounts' offline caches.
            try keep(
              file, storedAt: old.storedAt, partitionDigest: partitionDigest,
              expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes)
            continue
          }
          accounts.insert(account)
          if try ensureConfirmedFacts(owner: owner) { continue }
          let positioned = viewportAware(
            old.archive, snapshotIdentity: originalSnapshotIdentity,
            viewportData: originalViewportBytes)
          guard
            let archive = try confirmedFacts.apply(
              positioned, account: account, pageRevision: old.overlayRevision ?? 0)
          else {
            if try removeSnapshotIfUnchanged(
              file, partitionDigest: partitionDigest, expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes, checkViewport: false)
            {
              removed += 1
              changedPaths.insert(pageName(file))
            } else {
              try keep(file, storedAt: old.storedAt, partitionDigest: partitionDigest)
            }
            continue
          }
          var next = Envelope(
            formatVersion: old.formatVersion, storedAt: old.storedAt, archive: archive)
          next.overlayRevision = confirmedFacts.revision(for: account)
          guard archive != old.archive || next.overlayRevision != old.overlayRevision else {
            try keep(
              file, bytes: bytes, storedAt: old.storedAt, partitionDigest: partitionDigest,
              expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes)
            continue
          }
          let data = try JSONEncoder().encode(next)
          guard data.count <= policy.maximumEntryBytes else {
            if try removeSnapshotIfUnchanged(
              file, partitionDigest: partitionDigest, expectedIdentity: originalSnapshotIdentity,
              expectedViewportBytes: originalViewportBytes, checkViewport: false)
            {
              removed += 1
              changedPaths.insert(pageName(file))
            } else {
              try keep(file, storedAt: old.storedAt, partitionDigest: partitionDigest)
            }
            continue
          }
          let maxBytes = policy.maximumEntryBytes
          let publishedFold = Mutex(false)
          do {
            try writer.write(
              data, to: file, durable: false, createDirectoryIfMissing: false,
              stagingDirectory: directory,
              publishGate: { publish in
                try self.withPublishLock(owner: owner) {
                  guard FileManager.default.fileExists(atPath: file.path),
                    (try? TimelineViewportFile.ContentIdentity(file, maximumBytes: maxBytes))
                      == originalSnapshotIdentity,
                    readBoundedViewportBytes(viewportPath) == originalViewportBytes
                  else { return }
                  try publish()
                  try? self.removeViewport(for: file)
                  publishedFold.withLock { $0 = true }
                }
              })
          } catch TimelineCacheError.superseded {
            // Newer session superseded this maintenance pass; leave newer snapshot intact.
          }
          if publishedFold.withLock({ $0 }) {
            changedPaths.insert(pageName(file))
            try keep(
              file, bytes: data.count, storedAt: old.storedAt, partitionDigest: partitionDigest,
              expectedIdentity: try? TimelineViewportFile.ContentIdentity(
                file, maximumBytes: policy.maximumEntryBytes))
          } else {
            // Skipped because the snapshot or viewport changed or the session was superseded;
            // never evict the newer replacement.
            try keep(file, storedAt: old.storedAt, partitionDigest: partitionDigest)
          }
        } else if let old = envelope, let originalSnapshotIdentity,
          (try? digest(old.archive.query.account)) == partitionDigest
        {
          if try removeSnapshotIfUnchanged(
            file, partitionDigest: partitionDigest, expectedIdentity: originalSnapshotIdentity,
            expectedViewportBytes: nil, checkViewport: false)
          {
            removed += 1
            changedPaths.insert(pageName(file))
          } else {
            try keep(file, storedAt: old.storedAt, partitionDigest: partitionDigest)
          }
        } else {
          // Corrupt, oversized, or cross-partition snapshot: verify inode/size/mtime and delete
          // atomically inside the partition publish lock so a concurrent replacement is never
          // deleted outside the lock.
          if try removeCorruptSnapshotIfUnchanged(
            file, partitionDigest: partitionDigest, expectedStamp: initialStamp,
            expectedIdentity: originalSnapshotIdentity)
          {
            removed += 1
            changedPaths.insert(pageName(file))
          } else {
            try keep(file, storedAt: now, partitionDigest: partitionDigest)
          }
        }
      }
      for account in accounts {
        do {
          try confirmedFacts.persistOverlay(
            owner: AccountRef(id: account, sessionGeneration: generations[account] ?? 0))
        } catch TimelineCacheError.superseded {
          continue
        }
      }
      total +=
        (try? withPartitionLock(partitionDigest: partitionDigest) {
          try self.confirmedFacts.overlayBytes(in: partition)
        }) ?? 0
    }
    for file in files.sorted(by: { lhs, rhs in
      lhs.storedAt == rhs.storedAt ? lhs.url.path < rhs.url.path : lhs.storedAt < rhs.storedAt
    }) where total > policy.byteCapacity {
      guard let expectedIdentity = file.expectedIdentity else { continue }
      if try removeSnapshotIfUnchanged(
        file.url, partitionDigest: file.partitionDigest, expectedIdentity: expectedIdentity,
        expectedViewportBytes: file.expectedViewportBytes)
      {
        total -= file.bytes
        removed += 1
        changedPaths.insert(pageName(file.url))
      } else {
        let liveSnapBytes = actualRegularFileSize(file.url)
        let liveVpBytes = liveSnapBytes > 0 ? ((try? viewportBytes(for: file.url)) ?? 0) : 0
        total = max(0, total - file.bytes + liveSnapBytes + liveVpBytes)
      }
    }
    if !changedPaths.isEmpty {
      // Only the removed or folded pages leave memory; other resident pages stay warm.
      forgetPages { query in
        (try? location(query)).map { changedPaths.contains(pageName($0)) } ?? true
      }
      mentionIndexes.removeAll()
    }
    lastCleanup = now
    return CacheCleanup(removedFiles: removed, remainingBytes: total, skipped: false)
  }
}

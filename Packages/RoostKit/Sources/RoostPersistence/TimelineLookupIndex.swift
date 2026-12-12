import Darwin
public import Foundation
public import RoostDomain
public import RoostIdentity

/// Real on-disk identity of a regular snapshot file, capturing inode, size, modification time,
/// and inode status change time so atomic replacements, cross-instance writes, and in-place
/// same-length overwrites (even with restored mtime) invalidate cached lookup summaries.
struct SnapshotFileStamp: Equatable, Sendable {
  let dev: dev_t
  let ino: ino_t
  let size: Int64
  let mtimeSec: Int
  let mtimeNsec: Int
  let ctimeSec: Int
  let ctimeNsec: Int

  /// Reads the file's `lstat` identity without following symlinks or touching mtime.
  static func read(_ url: URL) throws -> SnapshotFileStamp? {
    var info = stat()
    guard unsafe lstat(url.path, &info) == 0 else { return nil }
    let fileType = info.st_mode & S_IFMT
    if fileType == S_IFLNK {
      throw TimelineCacheError.unsafePath
    }
    guard fileType == S_IFREG else { return nil }
    return SnapshotFileStamp(
      dev: info.st_dev,
      ino: info.st_ino,
      size: info.st_size,
      mtimeSec: info.st_mtimespec.tv_sec,
      mtimeNsec: info.st_mtimespec.tv_nsec,
      ctimeSec: info.st_ctimespec.tv_sec,
      ctimeNsec: info.st_ctimespec.tv_nsec)
  }
}

/// Minimal Codable projection of `TimelineFileCache.Envelope` used strictly for zero-false-negative
/// entity miss pre-filtering. Hits always decode and validate the full `Envelope`.
struct SnapshotLookupEnvelope: Decodable {
  struct Archive: Decodable {
    struct PostProjectionStub: Decodable {
      struct PostStub: Decodable {
        struct IDStub: Decodable {
          let postID: String
        }
        let id: IDStub
      }
      let post: PostStub
    }
    struct UserStub: Decodable {
      struct IDStub: Decodable {
        let userID: String
      }
      let id: IDStub
      let username: String?
    }
    let query: QueryIdentity
    let posts: [PostProjectionStub]
    let users: [UserStub]
  }
  let formatVersion: Int
  let storedAt: Date
  let archive: Archive
}

/// Compact ID/username sets extracted from one snapshot for O(1) miss pre-filtering.
/// Holds no post bodies, media, entries, or private profile fields.
struct SnapshotLookupKeys: Sendable {
  let postIDs: Set<String>
  let userIDs: Set<String>
  let lowercasedUsernames: Set<String>
  let estimatedBytes: Int

  init(summary: SnapshotLookupEnvelope.Archive) {
    self.init(
      posts: summary.posts.lazy.map { $0.post.id.postID },
      users: summary.users.lazy.map { ($0.id.userID, $0.username) })
  }

  private init(
    posts: some Collection<String>, users: some Collection<(String, String?)>
  ) {
    var postSet: Set<String> = []
    var userSet: Set<String> = []
    var nameSet: Set<String> = []
    var cost = 192
    for id in posts where postSet.insert(id).inserted {
      cost += id.utf8.count + 32
    }
    for (id, username) in users {
      if userSet.insert(id).inserted { cost += id.utf8.count + 32 }
      if let name = username?.lowercased(), nameSet.insert(name).inserted {
        cost += name.utf8.count + 32
      }
    }
    postIDs = postSet
    userIDs = userSet
    lowercasedUsernames = nameSet
    estimatedBytes = cost
  }

  func contains(timeline: TimelineKind, normalizedTarget: String) -> Bool {
    switch timeline {
    case .post: postIDs.contains(normalizedTarget)
    case .user: userIDs.contains(normalizedTarget)
    default: lowercasedUsernames.contains(normalizedTarget)
    }
  }
}

/// Minimal user metadata from a fully validated snapshot needed by `mentionSuggestions`.
/// Retains no bio, URLs, counts, relationships, or other private profile details.
struct ValidatedMentionUser: Sendable {
  let id: UserIdentity
  let name: String?
  let username: String?
  let fetchedAt: Date?

  init(_ record: UserRecord) {
    id = record.id
    let visible = record.visibility == nil || record.visibility == .visible
    if visible, let handle = record.username,
      MentionCandidate(id: record.id, name: nil, username: handle) != nil
    {
      username = handle
      let cleanedName = record.name.flatMap { $0.isEmpty ? nil : $0 }
      name = cleanedName == handle ? nil : cleanedName
    } else {
      username = nil
      name = nil
    }
    fetchedAt = record.fetchedAt
  }

  var estimatedBytes: Int {
    64 + id.userID.utf8.count + (name?.utf8.count ?? 0) + (username?.utf8.count ?? 0)
  }
}

/// Mention-relevant metadata extracted ONLY from a snapshot that passed full `Envelope` decode,
/// format/account checks, and `TimelineArchive.validate()`.
struct ValidatedMentionPage: Sendable {
  let storedAt: Date
  let overlayRevision: UInt64
  let archiveFetchedAt: Date?
  let listMembersOwner: String?
  let users: [ValidatedMentionUser]
  let estimatedBytes: Int

  init(envelope: TimelineFileCache.Envelope) {
    storedAt = envelope.storedAt
    overlayRevision = envelope.overlayRevision ?? 0
    archiveFetchedAt = envelope.archive.fetchedAt
    listMembersOwner =
      envelope.archive.query.timeline == .listMembers ? envelope.archive.query.owner : nil
    let compactUsers = envelope.archive.users.map(ValidatedMentionUser.init)
    users = compactUsers
    var cost = 128 + (listMembersOwner?.utf8.count ?? 0)
    for user in compactUsers {
      cost += user.estimatedBytes
    }
    estimatedBytes = cost
  }

  /// Applies the exact overlay rules that affect `mentionSuggestions` (`pageRevision`,
  /// `listMembers` invalidation, and `ownProfile` replacement) without duplicating full archives.
  func collectUsers(
    applying overlay: TimelineCacheOverlay,
    into collected: inout [UserIdentity: (ValidatedMentionUser, Date)]
  ) {
    guard overlayRevision <= overlay.revision else { return }
    if let list = listMembersOwner,
      let update = overlay.listUpdates[list],
      overlayRevision < update.revision,
      !overlay.deletedLists.contains(list)
    {
      return
    }
    let ownProfile: ValidatedMentionUser? =
      overlayRevision < overlay.revision ? overlay.ownProfile.map(ValidatedMentionUser.init) : nil
    for savedUser in users {
      let effective: ValidatedMentionUser
      if let ownProfile, savedUser.id == ownProfile.id {
        if let before = savedUser.fetchedAt, let after = ownProfile.fetchedAt, before > after {
          effective = savedUser
        } else {
          effective = ownProfile
        }
      } else {
        effective = savedUser
      }
      let date = effective.fetchedAt ?? archiveFetchedAt ?? storedAt
      if let existing = collected[effective.id], existing.1 >= date { continue }
      guard collected[effective.id] != nil || collected.count < 500 else { continue }
      collected[effective.id] = (effective, date)
    }
  }
}

/// Bounded in-memory, account-partitioned lookup summary cache keyed by snapshot path and verified
/// against live on-disk file identity (`SnapshotFileStamp`) on every read. Separates entity lookup
/// key budgets from validated mention-page budgets and uses scan-batch admission so sequential
/// 16-page scans never thrash.
struct TimelineLookupIndex: Sendable {
  struct Key: Hashable, Sendable {
    let account: AccountID
    let fileName: String
  }

  enum KeysSlot: Sendable {
    case invalid
    case prefiltered(SnapshotLookupKeys, storedAt: Date, hasUsers: Bool)
    case validatedKeys(SnapshotLookupKeys)

    var estimatedBytes: Int {
      switch self {
      case .invalid:
        256
      case .prefiltered(let keys, _, _), .validatedKeys(let keys):
        256 + keys.estimatedBytes
      }
    }
  }

  enum MentionLookup: Sendable {
    case invalid
    case validated(ValidatedMentionPage)
    case prefiltered(storedAt: Date, hasUsers: Bool)
  }

  /// Each table protects the pages used by this scan. At capacity, prefer removing old
  /// pages outside the scan window, then evict the tail of the previous window.
  private struct Table<Value: Sendable>: Sendable {
    struct Record: Sendable {
      let stamp: SnapshotFileStamp
      let query: QueryIdentity?
      let value: Value
      let cost: Int
      var batch: UInt64
      var order: UInt64
    }
    let limit: Int
    let byteLimit: Int
    private(set) var entries: [Key: Record] = [:]
    private(set) var bytes = 0
    private var clock: UInt64 = 0

    init(limit: Int, byteLimit: Int) {
      self.limit = max(0, limit)
      self.byteLimit = max(0, byteLimit)
    }

    mutating func lookup(_ key: Key, stamp: SnapshotFileStamp, batch: UInt64) -> Value? {
      guard var record = entries[key] else { return nil }
      guard record.stamp == stamp else {
        remove(key)
        return nil
      }
      clock &+= 1
      record.order = clock
      record.batch = max(batch, record.batch)
      entries[key] = record
      return record.value
    }

    mutating func insert(
      _ value: Value, for key: Key, stamp: SnapshotFileStamp, query: QueryIdentity?, cost: Int,
      batch: UInt64, activeWindow: Set<String>
    ) {
      if let old = entries[key], old.stamp != stamp { remove(key) }
      guard limit > 0, (0...byteLimit).contains(cost) else { return }
      if batch > 0, let old = entries[key], old.batch > batch { return }
      let used = bytes - (entries[key]?.cost ?? 0)
      if (entries[key] == nil && entries.count >= limit) || used > byteLimit - cost {
        var victims: [(key: Key, outside: Bool, order: UInt64, cost: Int)] = []
        for (candidate, entry) in entries where candidate != key {
          if batch > 0 && entry.batch >= batch { continue }
          let outside =
            candidate.account != key.account || !activeWindow.contains(candidate.fileName)
          victims.append((candidate, outside, entry.order, entry.cost))
        }
        victims.sort { a, b in
          if a.outside != b.outside { return a.outside }
          return a.outside ? a.order < b.order : a.order > b.order
        }
        var remaining = used
        var count = 0
        for victim in victims {
          count += 1
          remaining -= victim.cost
          if remaining <= byteLimit - cost { break }
        }
        guard count > 0, remaining <= byteLimit - cost else { return }
        for victim in victims.prefix(count) { remove(victim.key) }
      }
      remove(key)
      clock &+= 1
      entries[key] = Record(
        stamp: stamp, query: query, value: value, cost: cost, batch: batch, order: clock)
      bytes += cost
    }

    mutating func remove(_ key: Key) {
      if let old = entries.removeValue(forKey: key) { bytes -= old.cost }
    }

    mutating func removePages(matching: (QueryIdentity) -> Bool) {
      for key in entries.compactMap({ key, entry -> Key? in
        let query = entry.query ?? QueryIdentity(account: key.account, timeline: .home)
        return matching(query) ? key : nil
      }) {
        remove(key)
      }
    }
  }

  private var keys: Table<KeysSlot>
  private var mentions: Table<ValidatedMentionPage>
  private var batchCounter: UInt64 = 0
  /// Only running disk scans need invalidation. A write for a different account must not
  /// consume a scan's retry budget or turn an otherwise valid match into a cache miss.
  private var activeScans: [UInt64: AccountID] = [:]

  init(
    maximumEntries: Int = 64, maximumBytes: Int = 768 * 1_024,
    maximumMentionEntries: Int? = nil, maximumMentionBytes: Int? = nil
  ) {
    keys = Table(limit: maximumEntries, byteLimit: maximumBytes)
    mentions = Table(
      limit: maximumMentionEntries ?? min(maximumEntries, 32),
      byteLimit: maximumMentionBytes ?? maximumBytes)
  }

  var count: Int { Set(keys.entries.keys).union(mentions.entries.keys).count }
  var estimatedBytes: Int { keys.bytes + mentions.bytes }
  var mentionPageCount: Int { mentions.entries.count }
  var mentionEstimatedBytes: Int { mentions.bytes }
  var keysEntryCount: Int { keys.entries.count }

  mutating func beginBatch() -> UInt64 {
    batchCounter &+= 1
    return batchCounter
  }

  mutating func startScan(for account: AccountID) -> UInt64 {
    let id = beginBatch()
    activeScans[id] = account
    return id
  }

  func isScanning(_ id: UInt64) -> Bool { activeScans[id] != nil }

  mutating func finishScan(_ id: UInt64) { activeScans.removeValue(forKey: id) }

  mutating func invalidateScans(for account: AccountID) {
    for (id, owner) in activeScans where owner == account {
      activeScans.removeValue(forKey: id)
    }
  }

  mutating func keysLookup(
    for account: AccountID, fileName: String, stamp: SnapshotFileStamp, batch: UInt64 = 0
  ) -> KeysSlot? {
    keys.lookup(Key(account: account, fileName: fileName), stamp: stamp, batch: batch)
  }

  mutating func mentionLookup(
    for account: AccountID, fileName: String, stamp: SnapshotFileStamp, batch: UInt64
  ) -> MentionLookup? {
    let key = Key(account: account, fileName: fileName)
    if let page = mentions.lookup(key, stamp: stamp, batch: batch) { return .validated(page) }
    switch keys.lookup(key, stamp: stamp, batch: batch) {
    case .invalid: return .invalid
    case .prefiltered(_, let date, let hasUsers):
      return .prefiltered(storedAt: date, hasUsers: hasUsers)
    case .validatedKeys, nil: return nil
    }
  }

  mutating func storeKeys(
    account: AccountID, fileName: String, stamp: SnapshotFileStamp,
    query: QueryIdentity?, slot: KeysSlot, batch: UInt64 = 0, activeWindow: Set<String> = []
  ) {
    let key = Key(account: account, fileName: fileName)
    if case .invalid = slot { mentions.remove(key) }
    keys.insert(
      slot, for: key, stamp: stamp, query: query, cost: slot.estimatedBytes, batch: batch,
      activeWindow: activeWindow)
  }

  mutating func storeMention(
    account: AccountID, fileName: String, stamp: SnapshotFileStamp,
    query: QueryIdentity?, page: ValidatedMentionPage, batch: UInt64, activeWindow: Set<String>
  ) {
    mentions.insert(
      page, for: Key(account: account, fileName: fileName), stamp: stamp, query: query,
      cost: 256 + page.estimatedBytes, batch: batch, activeWindow: activeWindow)
  }

  mutating func removePages(for account: AccountID? = nil, matching: (QueryIdentity) -> Bool) {
    if let account { invalidateScans(for: account) } else { activeScans.removeAll() }
    keys.removePages(matching: matching)
    mentions.removePages(matching: matching)
  }
}

extension TimelineFileCache {
  enum LookupScanStep: Sendable {
    case afterListSnapshots
    case afterDecodeSnapshot(String)
  }

  private struct RecentSnapshotCandidate: Sendable {
    let url: URL
    let fileName: String
    let size: Int
  }

  private struct ScanAuthorization: Sendable {
    let owner: AccountRef
    let generation: UInt64
    let removalEpoch: UInt64
    let scanID: UInt64
    let overlayRevision: UInt64
  }

  private struct EntityTarget: Sendable {
    let timeline: TimelineKind
    let name: String

    func matches(_ archive: TimelineArchive) -> Bool {
      switch timeline {
      case .post: archive.posts.contains { $0.post.id.postID == name }
      case .user: archive.users.contains { $0.id.userID == name }
      default: archive.users.contains { $0.username?.lowercased() == name }
      }
    }

    func matches(_ keys: SnapshotLookupKeys) -> Bool {
      keys.contains(timeline: timeline, normalizedTarget: name)
    }
  }

  private enum DecodedSnapshot: Sendable {
    case unreadable
    case invalid
    case miss(QueryIdentity, SnapshotLookupKeys, Date, hasUsers: Bool)
    case validated(QueryIdentity, SnapshotLookupKeys?, ValidatedMentionPage, match: Envelope?)
  }

  private struct ScanResult {
    var archive: TimelineArchive?
    var users: [UserIdentity: (ValidatedMentionUser, Date)] = [:]
  }

  var lookupIndexMentionCount: Int { lookupIndex.mentionPageCount }
  var lookupIndexMentionEstimatedBytes: Int { lookupIndex.mentionEstimatedBytes }
  var lookupIndexKeysCount: Int { lookupIndex.keysEntryCount }

  /// Most recent snapshots and bytes a lookup decodes from disk before giving up.
  private static let lookupSnapshots = 16
  private static let lookupBytes = 8 * 1_024 * 1_024

  private static func rejectSymlinkOffActor(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
  }

  /// Saved snapshots of one account partition, newest first, with directory metadata read off-actor.
  @concurrent private static func listRecentSnapshots(
    directory: URL, accountDigest: String, limit: Int,
    stepHook: (@Sendable (LookupScanStep) async -> Void)?
  ) async throws -> [RecentSnapshotCandidate] {
    try Task.checkCancellation()
    let folder = directory.appendingPathComponent(accountDigest, isDirectory: true)
    try rejectSymlinkOffActor(directory)
    try rejectSymlinkOffActor(folder)
    guard FileManager.default.fileExists(atPath: folder.path) else {
      await stepHook?(.afterListSnapshots)
      return []
    }
    struct Snapshot {
      let url: URL
      let modified: Date
      let size: Int
    }
    let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
    let urls: [URL]
    do {
      urls = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: Array(keys))
    } catch CocoaError.fileReadNoSuchFile {
      await stepHook?(.afterListSnapshots)
      return []
    }
    var snapshots: [Snapshot] = []
    for url in urls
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
    let result = snapshots.prefix(limit).map {
      RecentSnapshotCandidate(
        url: $0.url, fileName: $0.url.lastPathComponent, size: $0.size)
    }
    await stepHook?(.afterListSnapshots)
    return result
  }

  /// Decode one file at a time. A cheap negative lookup never admits unvalidated users
  /// into mention suggestions. A mention-only lookup needs no identifier sets.
  @concurrent private static func decodeSnapshot(
    _ file: RecentSnapshotCandidate, size: Int, account: AccountID,
    target: EntityTarget?, knownKeys: SnapshotLookupKeys?,
    stepHook: (@Sendable (LookupScanStep) async -> Void)?
  ) async throws -> DecodedSnapshot {
    try Task.checkCancellation()
    guard let data = try? TimelineCacheNames.boundedRead(file.url, maximumBytes: size),
      data.count == size
    else { return .unreadable }
    try Task.checkCancellation()
    let decoder = JSONDecoder()
    var keys = knownKeys
    if let target, keys == nil {
      guard let summary = try? decoder.decode(SnapshotLookupEnvelope.self, from: data),
        summary.formatVersion == Self.formatVersion, summary.archive.query.account == account
      else { return .invalid }
      let parsed = SnapshotLookupKeys(summary: summary.archive)
      guard target.matches(parsed) else {
        await stepHook?(.afterDecodeSnapshot(file.fileName))
        return .miss(
          summary.archive.query, parsed, summary.storedAt, hasUsers: !summary.archive.users.isEmpty)
      }
      keys = parsed
    }
    try Task.checkCancellation()
    guard let envelope = try? decoder.decode(Envelope.self, from: data),
      envelope.formatVersion == Self.formatVersion, envelope.archive.query.account == account
    else { return .invalid }
    try Task.checkCancellation()
    guard (try? envelope.archive.validate()) != nil else { return .invalid }
    let page = ValidatedMentionPage(envelope: envelope)
    let matched = target?.matches(envelope.archive) == true
    await stepHook?(.afterDecodeSnapshot(file.fileName))
    return .validated(envelope.archive.query, keys, page, match: matched ? envelope : nil)
  }

  private func scanIsCurrent(_ auth: ScanAuthorization) throws -> Bool {
    try Task.checkCancellation()
    try validateOwner(auth.owner)
    let account = auth.owner.id
    guard (generations[account] ?? 0) == auth.generation,
      (credentialAuthority?.removalEpoch(for: account) ?? 0) == auth.removalEpoch
    else { throw TimelineCacheError.superseded }
    return lookupIndex.isScanning(auth.scanID)
      && confirmedFacts.revision(for: account) == auth.overlayRevision
  }

  private func scanRecentSnapshots(
    owner: AccountRef, target: EntityTarget?, now: Date,
    stepHook: (@Sendable (LookupScanStep) async -> Void)?
  ) async throws -> ScanResult {
    let account = owner.id
    let budget = min(policy.byteCapacity, Self.lookupBytes)
    func isRecent(_ storedAt: Date) -> Bool {
      let age = now.timeIntervalSince(storedAt)
      return age.isFinite && age >= 0 && age <= policy.retention
    }

    scan: for _ in 0..<3 {
      try Task.checkCancellation()
      try validateOwner(owner)
      try await ensureConfirmedFactsAsync(
        owner: owner, persistBase: false, pollDisk: false)
      try Task.checkCancellation()
      try validateOwner(owner)
      let revision = confirmedFacts.revision(for: account)
      if let target {
        // Resident pages take priority, including pages installed while a scan was suspended.
        for resident in memoryQueries.reversed() where resident.account == account {
          guard let envelope = memory.value(for: resident), target.matches(envelope.archive)
          else { continue }
          let archive = try confirmedFacts.apply(
            envelope.archive, account: account, pageRevision: envelope.overlayRevision ?? 0)
          return ScanResult(archive: archive)
        }
      } else if let index = mentionIndexes[account], index.overlayRevision == revision,
        now >= index.builtAt, now.timeIntervalSince(index.builtAt) < 60
      {
        return ScanResult(users: index.users)
      }

      let batch = lookupIndex.startScan(for: account)
      defer { lookupIndex.finishScan(batch) }
      let auth = ScanAuthorization(
        owner: owner, generation: generations[account] ?? 0,
        removalEpoch: credentialAuthority?.removalEpoch(for: account) ?? 0,
        scanID: batch, overlayRevision: revision)
      let candidates = try await Self.listRecentSnapshots(
        directory: directory, accountDigest: digest(account), limit: Self.lookupSnapshots,
        stepHook: stepHook)
      guard try scanIsCurrent(auth) else { continue }
      let activeWindow = Set(candidates.map(\.fileName))
      var result = ScanResult()
      var remaining = budget
      for file in candidates {
        try Task.checkCancellation()
        guard let stamp = try SnapshotFileStamp.read(file.url), file.size > 0,
          file.size <= policy.maximumEntryBytes, file.size <= remaining,
          let size = Int(exactly: stamp.size), size > 0, size <= policy.maximumEntryBytes,
          size <= remaining
        else { continue }

        var knownKeys: SnapshotLookupKeys?
        if let target {
          if let slot = lookupIndex.keysLookup(
            for: account, fileName: file.fileName, stamp: stamp, batch: batch)
          {
            switch slot {
            case .invalid:
              remaining -= size
              continue
            case .prefiltered(let keys, _, _), .validatedKeys(let keys):
              guard target.matches(keys) else {
                remaining -= size
                continue
              }
              knownKeys = keys
            }
          }
        } else if let slot = lookupIndex.mentionLookup(
          for: account, fileName: file.fileName, stamp: stamp, batch: batch)
        {
          switch slot {
          case .invalid:
            remaining -= size
            continue
          case .validated(let page):
            if isRecent(page.storedAt), let overlay = confirmedFacts.overlay(for: account) {
              page.collectUsers(applying: overlay, into: &result.users)
            }
            remaining -= size
            continue
          case .prefiltered(let storedAt, let hasUsers):
            guard hasUsers && isRecent(storedAt) else {
              remaining -= size
              continue
            }
          }
        }

        let decoded = try await Self.decodeSnapshot(
          file, size: size, account: account, target: target, knownKeys: knownKeys,
          stepHook: stepHook)
        // Never publish a result decoded before a reset, a page replacement or a new fact.
        guard try scanIsCurrent(auth), try SnapshotFileStamp.read(file.url) == stamp
        else { continue scan }
        switch decoded {
        case .unreadable:
          continue
        case .invalid:
          lookupIndex.storeKeys(
            account: account, fileName: file.fileName, stamp: stamp, query: nil, slot: .invalid,
            batch: batch, activeWindow: activeWindow)
        case .miss(let query, let keys, let storedAt, let hasUsers):
          lookupIndex.storeKeys(
            account: account, fileName: file.fileName, stamp: stamp, query: query,
            slot: .prefiltered(keys, storedAt: storedAt, hasUsers: hasUsers),
            batch: batch, activeWindow: activeWindow)
        case .validated(let query, let keys, let page, let match):
          if let keys, knownKeys == nil {
            lookupIndex.storeKeys(
              account: account, fileName: file.fileName, stamp: stamp, query: query,
              slot: .validatedKeys(keys), batch: batch, activeWindow: activeWindow)
          }
          lookupIndex.storeMention(
            account: account, fileName: file.fileName, stamp: stamp, query: query,
            page: page, batch: batch, activeWindow: activeWindow)
          if let match {
            result.archive = try confirmedFacts.apply(
              match.archive, account: account, pageRevision: match.overlayRevision ?? 0)
            return result
          }
          if target == nil, isRecent(page.storedAt),
            let overlay = confirmedFacts.overlay(for: account)
          {
            page.collectUsers(applying: overlay, into: &result.users)
          }
        }
        remaining -= size
      }
      guard try scanIsCurrent(auth) else { continue }
      if target == nil {
        mentionIndexes[account] = MentionIndex(
          overlayRevision: revision, builtAt: now, users: result.users)
      }
      return result
    }
    // Repeated supersession produces a miss. Never serve a partial stale set of users.
    return ScanResult()
  }

  private static func rankMentionCandidates(
    from users: [UserIdentity: (ValidatedMentionUser, Date)], prefix: String
  ) -> [MentionCandidate] {
    let prefix = prefix.lowercased()
    // A repeated prefix only needs eight results. Fold each handle once, with the same
    // exact-match, prefix and display-name ordering used by the full search.
    typealias Match = (rank: Int, handle: String, id: String, result: MentionCandidate)
    var best: [Match] = []
    best.reserveCapacity(9)
    for (user, _) in users.values {
      guard let username = user.username else { continue }
      let handle = username.lowercased()
      let rank = handle == prefix ? 0 : (handle.hasPrefix(prefix) ? 1 : 2)
      if rank == 2, !(user.name ?? username).localizedStandardContains(prefix) {
        continue
      }
      let order = (rank, handle, user.id.userID)
      let index = best.firstIndex { order < ($0.rank, $0.handle, $0.id) } ?? best.endIndex
      guard index < 8,
        let candidate = MentionCandidate(id: user.id, name: user.name, username: username)
      else { continue }
      best.insert((rank, handle, user.id.userID, candidate), at: index)
      if best.count > 8 { best.removeLast() }
    }
    return best.map(\.result)
  }

  public func entityArchive(query: QueryIdentity, owner: AccountRef) async throws
    -> TimelineArchive?
  {
    try await performEntityArchive(query: query, owner: owner, stepHook: nil)
  }

  func entityArchiveForTesting(
    query: QueryIdentity, owner: AccountRef,
    stepHook: (@Sendable (LookupScanStep) async -> Void)? = nil
  ) async throws -> TimelineArchive? {
    try await performEntityArchive(query: query, owner: owner, stepHook: stepHook)
  }

  private func performEntityArchive(
    query: QueryIdentity, owner: AccountRef,
    stepHook: (@Sendable (LookupScanStep) async -> Void)?
  ) async throws -> TimelineArchive? {
    try Task.checkCancellation()
    try validate(owner, query: query)
    guard [TimelineKind.post, .user, .userName].contains(query.timeline), let target = query.owner
    else {
      return nil
    }
    let entity = EntityTarget(
      timeline: query.timeline, name: query.timeline == .userName ? target.lowercased() : target)
    return try await scanRecentSnapshots(
      owner: owner, target: entity, now: Date(), stepHook: stepHook
    ).archive
  }

  /// Best-effort mention suggestions from this account's saved users. Scan at most 16 recent
  /// snapshots / 8 MiB and keep at most 500 user identities, then return up to 8 matches. The
  /// user set is kept in memory until a page write, clear or confirmation changes it (or a
  /// minute passes), so typing a handle does not decode snapshots per keystroke. Heavy snapshot
  /// reads and decoding run off-actor so concurrent reads are not stalled; no separate persistent
  /// index, network request or touch-on-read extends their cache lifetime.
  public func mentionSuggestions(prefix: String, owner: AccountRef, now: Date = Date())
    async throws -> [MentionCandidate]
  {
    try await performMentionSuggestions(prefix: prefix, owner: owner, now: now, stepHook: nil)
  }

  func mentionSuggestionsForTesting(
    prefix: String, owner: AccountRef, now: Date = Date(),
    stepHook: (@Sendable (LookupScanStep) async -> Void)? = nil
  ) async throws -> [MentionCandidate] {
    try await performMentionSuggestions(prefix: prefix, owner: owner, now: now, stepHook: stepHook)
  }

  private func performMentionSuggestions(
    prefix: String, owner: AccountRef, now: Date,
    stepHook: (@Sendable (LookupScanStep) async -> Void)?
  ) async throws -> [MentionCandidate] {
    try Task.checkCancellation()
    try validateOwner(owner)
    guard prefix.utf8.count <= 15 else { return [] }
    let result = try await scanRecentSnapshots(
      owner: owner, target: nil, now: now, stepHook: stepHook)
    return Self.rankMentionCandidates(from: result.users, prefix: prefix)
  }
}

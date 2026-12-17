public import Foundation
internal import GRDB
public import RoostDomain
public import RoostIdentity

/// Minimal user metadata from a validated page needed by `mentionSuggestions`.
/// Retains no bio, URLs, counts, relationships, or other private profile details.
struct ValidatedMentionUser: Codable, Sendable {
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
}

extension TimelineFileCache {
  private static let lookupSnapshots = 16
  private static let entityCandidateLimit = 8

  private struct EntityTarget: Sendable {
    let timeline: TimelineKind
    let kind: String
    let key: String

    init(timeline: TimelineKind, target: String) {
      self.timeline = timeline
      switch timeline {
      case .post:
        self.kind = EntityKey.post
        self.key = target
      case .user:
        self.kind = EntityKey.user
        self.key = target
      default:
        self.kind = EntityKey.username
        self.key = target.lowercased()
      }
    }

    func matches(_ archive: TimelineArchive) -> Bool {
      switch timeline {
      case .post: archive.posts.contains { $0.post.id.postID == key }
      case .user: archive.users.contains { $0.id.userID == key }
      default: archive.users.contains { $0.username?.lowercased() == key }
      }
    }
  }

  /// Looks up the most recent cached page containing the entity identified by `query` (post ID,
  /// user ID, or lowercased username). Uses resident memory first, then queries the
  /// `timeline_page_entity` SQLite index in a short read transaction and decodes only the matching
  /// `.page` file outside the transaction.
  public func entityArchive(query: QueryIdentity, owner: AccountRef) async throws
    -> TimelineArchive?
  {
    try Task.checkCancellation()
    try validate(owner, query: query)
    guard [TimelineKind.post, .user, .userName].contains(query.timeline),
      let rawTarget = query.owner
    else { return nil }
    let account = owner.id
    let target = EntityTarget(timeline: query.timeline, target: rawTarget)
    guard try ensureConfirmedFacts(owner: owner) == false else { return nil }

    for resident in memoryQueries.reversed() where resident.account == account {
      guard let envelope = memory.value(for: resident), target.matches(envelope.archive) else {
        continue
      }
      return try confirmedFacts.apply(
        envelope.archive, account: account, pageRevision: envelope.overlayRevision ?? 0)
    }

    guard let db = try openExistingDatabase() else { return nil }
    let accountKey = account.storageKey
    let candidates: [PageRow] = try db.read { conn in
      try Row.fetchAll(
        conn,
        sql: """
          SELECT p.account_key, p.query_digest, p.body_digest, p.byte_count, p.format_version,
                 p.saved_at, p.overlay_revision, p.viewport_payload, p.meta_payload
          FROM timeline_page_entity e
          JOIN timeline_page p
            ON p.account_key = e.account_key AND p.query_digest = e.query_digest
          WHERE e.account_key = ? AND e.entity_kind = ? AND e.entity_key = ?
            AND p.format_version = ?
          ORDER BY p.saved_at DESC, p.query_digest ASC
          LIMIT ?
          """,
        arguments: [
          accountKey, target.kind, target.key, Self.formatVersion, Self.entityCandidateLimit,
        ]
      ).map(Self.pageRow(from:))
    }
    guard !candidates.isEmpty else { return nil }
    let accountDigest = try digest(account)
    for row in candidates {
      try Task.checkCancellation()
      guard row.byteCount > 0, row.byteCount <= policy.maximumEntryBytes else { continue }
      let bodyURL = pageFileURL(accountDigest: accountDigest, bodyDigest: row.bodyDigest)
      try rejectSymlink(directory)
      try rejectSymlink(bodyURL.deletingLastPathComponent())
      try rejectSymlink(bodyURL)
      switch try Self.decodePageBody(
        bodyURL, expectedBytes: row.byteCount, query: nil,
        maximumEntryBytes: policy.maximumEntryBytes)
      {
      case .decoded(let body, _):
        guard body.archive.query.account == account, target.matches(body.archive) else { continue }
        let positioned = body.archive.replacingViewport(Self.decodeViewport(row.viewportPayload))
        return try confirmedFacts.apply(
          positioned, account: account, pageRevision: row.overlayRevision)
      case .miss:
        removeCorruptRowIfMatching(db: db, row: row)
      case .unreadable:
        continue
      }
    }
    return nil
  }

  /// Best-effort mention suggestions from this account's 16 most recent cached pages.
  /// Reads only compact `meta_payload` blobs inside a short SQLite read transaction, decodes
  /// outside the transaction, and caches the user set in memory for 60 seconds (invalidated on
  /// page write, clear, or overlay change).
  public func mentionSuggestions(prefix: String, owner: AccountRef, now: Date = Date())
    async throws -> [MentionCandidate]
  {
    try Task.checkCancellation()
    try validateOwner(owner)
    guard prefix.utf8.count <= 15 else { return [] }
    let account = owner.id
    guard try ensureConfirmedFacts(owner: owner) == false else { return [] }
    let revision = confirmedFacts.revision(for: account)
    if let index = mentionIndexes[account], index.overlayRevision == revision,
      now >= index.builtAt, now.timeIntervalSince(index.builtAt) < 60
    {
      return Self.rankMentionCandidates(from: index.users, prefix: prefix)
    }

    guard let db = try openExistingDatabase() else { return [] }
    let accountKey = account.storageKey
    struct RawMetaRow: Sendable {
      let savedAt: Date
      let overlayRevision: UInt64
      let metaPayload: Data?
    }
    let rows: [RawMetaRow] = try db.read { conn in
      try Row.fetchAll(
        conn,
        sql: """
          SELECT saved_at, overlay_revision, meta_payload
          FROM timeline_page
          WHERE account_key = ? AND format_version = ?
          ORDER BY saved_at DESC, query_digest ASC
          LIMIT ?
          """,
        arguments: [accountKey, Self.formatVersion, Self.lookupSnapshots]
      ).map { row in
        let savedTs: Double = row["saved_at"]
        let rev: Int64 = row["overlay_revision"]
        return RawMetaRow(
          savedAt: Date(timeIntervalSince1970: savedTs),
          overlayRevision: UInt64(bitPattern: rev),
          metaPayload: row["meta_payload"])
      }
    }

    guard let overlay = confirmedFacts.overlay(for: account) else { return [] }
    let decoder = JSONDecoder()
    var collected: [UserIdentity: (ValidatedMentionUser, Date)] = [:]
    for row in rows {
      try Task.checkCancellation()
      let age = now.timeIntervalSince(row.savedAt)
      guard age.isFinite, age >= 0, age <= policy.retention else { continue }
      guard row.overlayRevision <= overlay.revision, let payload = row.metaPayload,
        let meta = try? decoder.decode(PageMeta.self, from: payload)
      else { continue }
      if let list = meta.listMembersOwner, let update = overlay.listUpdates[list],
        row.overlayRevision < update.revision, !overlay.deletedLists.contains(list)
      {
        continue
      }
      let ownProfile: ValidatedMentionUser? =
        row.overlayRevision < overlay.revision
        ? overlay.ownProfile.map(ValidatedMentionUser.init) : nil
      for savedUser in meta.users {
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
        let date = effective.fetchedAt ?? meta.fetchedAt ?? row.savedAt
        if let existing = collected[effective.id], existing.1 >= date { continue }
        guard collected[effective.id] != nil || collected.count < 500 else { continue }
        collected[effective.id] = (effective, date)
      }
    }

    mentionIndexes[account] = MentionIndex(
      overlayRevision: revision, builtAt: now, users: collected)
    return Self.rankMentionCandidates(from: collected, prefix: prefix)
  }

  private static func rankMentionCandidates(
    from users: [UserIdentity: (ValidatedMentionUser, Date)], prefix: String
  ) -> [MentionCandidate] {
    let prefix = prefix.lowercased()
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
}

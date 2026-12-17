import Foundation
internal import GRDB
import RoostDiagnostics
import RoostDomain
import RoostIdentity

/// Stores per-account confirmed timeline facts in `roost-cache.sqlite` (`timeline_fact` table).
///
/// Each fact category/object occupies one row so individual confirmations update one row plus the
/// account's monotonic revision row inside a `synchronous = FULL` transaction, without rewriting
/// an entire overlay file or maintaining a separate append journal. Reads fetch raw rows inside a
/// short transaction and decode JSON outside the transaction so checkpoints are never blocked.
///
/// Lock order is strictly `CredentialRevisionAuthority` (or local partition publish lock) first,
/// then SQLite write queue; no database closure ever calls back into `credentialAuthority`.
struct ConfirmedFactsStore {
  static let maximumFactPayloadBytes = 8 * 1_024 * 1_024

  private enum Category {
    static let meta = "meta"
    static let interaction = "interaction"
    static let ownRepost = "own_repost"
    static let removal = "removal"
    static let deletedPost = "deleted_post"
    static let removedRepost = "removed_repost"
    static let deletedList = "deleted_list"
    static let listUpdate = "list_update"
    static let relationship = "relationship"
    static let ownProfile = "own_profile"
    static let management = "management"
  }

  private struct RawFactRow: Sendable {
    let category: String
    let objectID: String
    let revision: UInt64
    let payload: Data
  }

  private let cacheRoot: URL
  private let pagesDirectory: URL
  private let diagnostics: Diagnostics
  private let credentialAuthority: CredentialRevisionAuthority?
  private let names: TimelineCacheNames

  private var overlays: [AccountID: TimelineCacheOverlay] = [:]
  private var observedRebuildGeneration: UInt64 = 0

  init(
    cacheRoot: URL, pagesDirectory: URL, diagnostics: Diagnostics,
    credentialAuthority: CredentialRevisionAuthority? = nil,
    names: TimelineCacheNames = TimelineCacheNames()
  ) {
    self.cacheRoot = cacheRoot
    self.pagesDirectory = pagesDirectory
    self.diagnostics = diagnostics
    self.credentialAuthority = credentialAuthority
    self.names = names
  }

  func revision(for account: AccountID) -> UInt64 {
    overlays[account]?.revision ?? 0
  }

  func overlay(for account: AccountID) -> TimelineCacheOverlay? {
    overlays[account]
  }

  func removedReposts(for account: AccountID) -> Set<PostIdentity> {
    overlays[account]?.removedReposts ?? []
  }

  func needsObservationRetry(for archive: TimelineArchive) -> Bool {
    guard let overlay = overlays[archive.query.account] else { return true }
    guard !overlay.interactions.isEmpty || !overlay.removals.isEmpty else { return false }
    return archive.posts.contains { projection in
      let id = projection.post.id
      return overlay.interactions[id] != nil || overlay.removals[id] != nil
    }
  }

  func apply(
    _ archive: TimelineArchive, account: AccountID, pageRevision: UInt64,
    includingConfirmedFacts: Bool = false
  ) throws -> TimelineArchive? {
    try overlays[account]?.apply(
      archive, pageRevision: pageRevision, includingConfirmedFacts: includingConfirmedFacts)
  }

  mutating func setOverlay(_ overlay: TimelineCacheOverlay, for account: AccountID) {
    overlays[account] = overlay
  }

  mutating func clear(account: AccountID) {
    overlays.removeValue(forKey: account)
  }

  mutating func retainAccounts(_ accounts: Set<AccountID>) {
    overlays = overlays.filter { accounts.contains($0.key) }
  }

  mutating func syncRebuildGeneration(_ db: RoostCacheDatabase) {
    let current = db.rebuildGeneration
    if current != observedRebuildGeneration {
      observedRebuildGeneration = current
      overlays.removeAll()
    }
  }

  func ensureAuthorized(owner: AccountRef, credentialRevision: UInt64?) throws {
    guard let authority = credentialAuthority else { return }
    let current =
      if let credentialRevision {
        authority.isCurrent(account: owner, revision: credentialRevision)
      } else {
        authority.isSessionCurrent(account: owner)
      }
    guard current else { throw TimelineCacheError.superseded }
  }

  /// Ensures `owner`'s overlay is resident in memory, loading raw rows from SQLite and decoding
  /// them outside the read transaction. Returns `true` if a corrupt row was encountered and the
  /// account's disposable timeline partition was reset.
  @discardableResult
  mutating func ensureOverlay(
    owner: AccountRef, credentialRevision: UInt64? = nil
  ) throws -> Bool {
    if let db = try RoostCacheDatabase.existing(root: cacheRoot) {
      syncRebuildGeneration(db)
      if overlays[owner.id] != nil { return false }
      let accountKey = owner.id.storageKey
      let rawRows: [RawFactRow] = try db.read { conn in
        try Row.fetchAll(
          conn,
          sql: """
            SELECT category, object_id, revision, payload
            FROM timeline_fact
            WHERE account_key = ?
            """,
          arguments: [accountKey]
        ).map { row in
          let rev: Int64 = row["revision"]
          return RawFactRow(
            category: row["category"],
            objectID: row["object_id"],
            revision: UInt64(bitPattern: rev),
            payload: row["payload"])
        }
      }
      do {
        let decoded = try Self.decodeOverlay(account: owner.id, rows: rawRows)
        overlays[owner.id] = decoded
        return false
      } catch  where Self.isCorruption(error) {
        diagnostics.record(
          .cacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheOverlay)
        try resetPartition(owner: owner, db: db, credentialRevision: credentialRevision)
        return true
      }
    }
    if overlays[owner.id] == nil {
      overlays[owner.id] = TimelineCacheOverlay(account: owner.id)
    }
    return false
  }

  /// Applies a single confirmed-fact mutation and commits it durably (`synchronous = FULL`)
  /// under the account's publish lock.
  mutating func changeOverlay(
    owner: AccountRef,
    credentialRevision: UInt64? = nil,
    onMutated: () -> Void,
    _ makeChange: (TimelineCacheOverlay) -> TimelineCacheOverlayChange
  ) throws {
    try diagnostics.measure(
      .cacheOverlayCommit, failure: .cacheOverlayCommitFailed, stage: .cacheOverlay,
      classify: classifyPersistenceFailure
    ) {
      try Task.checkCancellation()
      try ensureAuthorized(owner: owner, credentialRevision: credentialRevision)
      _ = try ensureOverlay(owner: owner, credentialRevision: credentialRevision)
      var next = overlays[owner.id] ?? TimelineCacheOverlay(account: owner.id)
      guard next.revision < UInt64.max else { throw TimelineCacheError.oversized }
      let change = makeChange(next)
      let nextRevision = next.revision + 1
      change.apply(to: &next)
      next.revision = nextRevision
      try next.validate()

      let writes = try Self.encodedRows(for: change, in: next)
      for item in writes where (item.payload?.count ?? 0) > Self.maximumFactPayloadBytes {
        throw TimelineCacheError.oversized
      }

      let db = try RoostCacheDatabase.shared(root: cacheRoot)
      syncRebuildGeneration(db)
      let accountKey = owner.id.storageKey
      let generation = owner.sessionGeneration
      let nowTs = Date().timeIntervalSince1970
      let revInt64 = Int64(bitPattern: nextRevision)

      try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
        try db.writeDurable { conn in
          if try RoostCacheDatabase.isFenced(conn, accountKey: accountKey, generation: generation) {
            throw TimelineCacheError.superseded
          }
          try conn.execute(
            sql: """
              INSERT INTO timeline_fact (account_key, category, object_id, revision, updated_at, payload)
              VALUES (?, ?, ?, ?, ?, ?)
              ON CONFLICT(account_key, category, object_id) DO UPDATE SET
                revision = excluded.revision,
                updated_at = excluded.updated_at,
                payload = excluded.payload
              """,
            arguments: [accountKey, Category.meta, "state", revInt64, nowTs, Data()])
          for item in writes {
            if let payload = item.payload {
              try conn.execute(
                sql: """
                  INSERT INTO timeline_fact (account_key, category, object_id, revision, updated_at, payload)
                  VALUES (?, ?, ?, ?, ?, ?)
                  ON CONFLICT(account_key, category, object_id) DO UPDATE SET
                    revision = excluded.revision,
                    updated_at = excluded.updated_at,
                    payload = excluded.payload
                  """,
                arguments: [accountKey, item.category, item.objectID, revInt64, nowTs, payload])
            } else {
              try conn.execute(
                sql: """
                  DELETE FROM timeline_fact
                  WHERE account_key = ? AND category = ? AND object_id = ?
                  """,
                arguments: [accountKey, item.category, item.objectID])
            }
          }
        }
      }
      onMutated()
      overlays[owner.id] = next
    }
  }

  /// Persists the diff produced by `TimelineCacheOverlay.observe(_:)` inside the caller's page
  /// publication transaction.
  static func persistObservedDiff(
    from previous: TimelineCacheOverlay, to updated: TimelineCacheOverlay,
    accountKey: String, nowTs: Double, in conn: Database
  ) throws {
    let rev = Int64(bitPattern: updated.revision)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys

    func upsert(_ category: String, _ objectID: String, _ payload: Data) throws {
      try conn.execute(
        sql: """
          INSERT INTO timeline_fact (account_key, category, object_id, revision, updated_at, payload)
          VALUES (?, ?, ?, ?, ?, ?)
          ON CONFLICT(account_key, category, object_id) DO UPDATE SET
            revision = excluded.revision,
            updated_at = excluded.updated_at,
            payload = excluded.payload
          """,
        arguments: [accountKey, category, objectID, rev, nowTs, payload])
    }
    func delete(_ category: String, _ objectID: String) throws {
      try conn.execute(
        sql: """
          DELETE FROM timeline_fact
          WHERE account_key = ? AND category = ? AND object_id = ?
          """,
        arguments: [accountKey, category, objectID])
    }

    for id in updated.deletedPosts.subtracting(previous.deletedPosts) {
      try upsert(Category.deletedPost, id.postID, Data())
    }
    for id in updated.removedReposts.subtracting(previous.removedReposts) {
      try upsert(Category.removedRepost, id.postID, Data())
    }
    for list in updated.deletedLists.subtracting(previous.deletedLists) {
      try upsert(Category.deletedList, list, Data())
    }
    for (id, outers) in updated.ownReposts where previous.ownReposts[id] != outers {
      try upsert(Category.ownRepost, id.postID, try encoder.encode(outers))
    }
    for id in previous.removals.keys where updated.removals[id] == nil {
      try delete(Category.removal, id.postID)
    }
    for (id, interaction) in updated.interactions {
      let encoded = try encoder.encode(interaction)
      if let old = previous.interactions[id], (try? encoder.encode(old)) == encoded { continue }
      try upsert(Category.interaction, id.postID, encoded)
    }
    for (list, update) in updated.listUpdates {
      let encoded = try encoder.encode(update)
      if let old = previous.listUpdates[list], (try? encoder.encode(old)) == encoded { continue }
      try upsert(Category.listUpdate, list, encoded)
    }
  }

  private struct EncodedFactWrite {
    let category: String
    let objectID: String
    let payload: Data?
  }

  private static func encodedRows(
    for change: TimelineCacheOverlayChange, in overlay: TimelineCacheOverlay
  ) throws -> [EncodedFactWrite] {
    let encoder = JSONEncoder()
    switch change {
    case .ownProfile:
      let data = try overlay.ownProfile.map { try encoder.encode($0) }
      return [EncodedFactWrite(category: Category.ownProfile, objectID: "self", payload: data)]
    case .relationship(let value):
      let data = try overlay.relationships[value.user].map { try encoder.encode($0) }
      return [
        EncodedFactWrite(
          category: Category.relationship, objectID: value.user.userID, payload: data)
      ]
    case .interaction(let value):
      let id = value.projection.post.id
      let data = try overlay.interactions[id].map { try encoder.encode($0) }
      return [EncodedFactWrite(category: Category.interaction, objectID: id.postID, payload: data)]
    case .removal(let value):
      var rows: [EncodedFactWrite] = []
      if let saved = overlay.removals[value.original] {
        rows.append(
          EncodedFactWrite(
            category: Category.removal, objectID: value.original.postID,
            payload: try encoder.encode(saved)))
      }
      for outer in value.outerPosts {
        rows.append(
          EncodedFactWrite(
            category: Category.removedRepost, objectID: outer.postID, payload: Data()))
      }
      return rows
    case .deletion(let post):
      return [
        EncodedFactWrite(category: Category.deletedPost, objectID: post.postID, payload: Data())
      ]
    case .listUpdate(let value):
      let data = try overlay.listUpdates[value.summary.id].map { try encoder.encode($0) }
      return [
        EncodedFactWrite(category: Category.listUpdate, objectID: value.summary.id, payload: data)
      ]
    case .listDeletion(let list):
      return [
        EncodedFactWrite(category: Category.deletedList, objectID: list, payload: Data()),
        EncodedFactWrite(category: Category.listUpdate, objectID: list, payload: nil),
      ]
    case .management(let post, _):
      let data = try overlay.management[post].map { try encoder.encode($0) }
      return [EncodedFactWrite(category: Category.management, objectID: post.postID, payload: data)]
    }
  }

  private static func decodeOverlay(account: AccountID, rows: [RawFactRow]) throws
    -> TimelineCacheOverlay
  {
    var overlay = TimelineCacheOverlay(account: account)
    let decoder = JSONDecoder()
    var maxRevision: UInt64 = 0
    for row in rows {
      if row.revision > maxRevision { maxRevision = row.revision }
      switch row.category {
      case Category.meta:
        continue
      case Category.interaction:
        let value = try decoder.decode(TimelineCacheOverlay.Interaction.self, from: row.payload)
        overlay.interactions[PostIdentity(provider: account.provider, postID: row.objectID)] = value
      case Category.ownRepost:
        let value = try decoder.decode(Set<PostIdentity>.self, from: row.payload)
        overlay.ownReposts[PostIdentity(provider: account.provider, postID: row.objectID)] = value
      case Category.removal:
        let value = try decoder.decode(TimelineCacheOverlay.Removal.self, from: row.payload)
        overlay.removals[PostIdentity(provider: account.provider, postID: row.objectID)] = value
      case Category.deletedPost:
        overlay.deletedPosts.insert(PostIdentity(provider: account.provider, postID: row.objectID))
      case Category.removedRepost:
        overlay.removedReposts.insert(
          PostIdentity(provider: account.provider, postID: row.objectID))
      case Category.deletedList:
        overlay.deletedLists.insert(row.objectID)
      case Category.listUpdate:
        let value = try decoder.decode(TimelineCacheOverlay.ListUpdate.self, from: row.payload)
        overlay.listUpdates[row.objectID] = value
      case Category.relationship:
        let value = try decoder.decode(UserRelationship.self, from: row.payload)
        overlay.relationships[UserIdentity(provider: account.provider, userID: row.objectID)] =
          value
      case Category.ownProfile:
        overlay.ownProfile = try decoder.decode(UserRecord.self, from: row.payload)
      case Category.management:
        let value = try decoder.decode(TimelineCacheOverlay.Management.self, from: row.payload)
        overlay.management[PostIdentity(provider: account.provider, postID: row.objectID)] = value
      default:
        throw CocoaError(.fileReadCorruptFile)
      }
    }
    overlay.revision = maxRevision
    try overlay.validate()
    return overlay
  }

  private mutating func resetPartition(
    owner: AccountRef, db: RoostCacheDatabase, credentialRevision: UInt64?
  ) throws {
    let accountKey = owner.id.storageKey
    let partition = pagesDirectory.appendingPathComponent(
      try names.account(owner.id), isDirectory: true)
    try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
      try db.writeDurable { conn in
        try conn.execute(
          sql: "DELETE FROM timeline_fact WHERE account_key = ?", arguments: [accountKey])
        try conn.execute(
          sql: "DELETE FROM timeline_page WHERE account_key = ?", arguments: [accountKey])
        try conn.execute(
          sql: "DELETE FROM timeline_page_entity WHERE account_key = ?", arguments: [accountKey])
      }
      if FileManager.default.fileExists(atPath: partition.path) {
        try TimelineFileCache.stageAndRemoveDirectory(partition, under: pagesDirectory)
      }
    }
    overlays[owner.id] = TimelineCacheOverlay(account: owner.id)
  }

  private func authorizePublish(
    owner: AccountRef, credentialRevision: UInt64?, _ publish: () throws -> Void
  ) throws {
    if let authority = credentialAuthority {
      do {
        if let credentialRevision {
          try authority.withAuthorizedPublish(
            account: owner, revision: credentialRevision, publish)
        } else {
          try authority.withAuthorizedSessionPublish(account: owner, publish)
        }
      } catch OwnershipError.superseded {
        throw TimelineCacheError.superseded
      }
    } else {
      try TimelineFileCache.withLocalPartitionPublishLock(
        directory: pagesDirectory, partitionDigest: try names.account(owner.id), publish)
    }
  }

  static func isCorruption(_ error: any Error) -> Bool {
    switch error {
    case is DecodingError: true
    case let error as TimelineCacheError: error == .wrongOwner || error == .oversized
    case let error as CocoaError: error.code == .fileReadCorruptFile
    default: false
    }
  }
}

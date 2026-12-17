import Foundation
import RoostDomain
import RoostIdentity

extension TimelineFileCache {
  enum ReadStep: Sendable {
    case afterDecode(QueryIdentity)
    case joinedDecode(QueryIdentity)
  }

  enum WriteStep: Sendable {
    case afterPrepare(QueryIdentity)
  }

  /// Immutable on-disk content of `roost-timeline-pages-v1/<accountDigest>/<bodyDigest>.page`.
  /// Saved timestamp, viewport anchor, and overlay revision live in `timeline_page` so unchanged
  /// refreshes reuse the existing body file without rewriting it.
  struct PageBody: Codable, Sendable {
    let formatVersion: Int
    let archive: TimelineArchive
  }

  /// Raw metadata row fetched inside a short SQLite read transaction (no JSON decode inside).
  struct PageRow: Sendable {
    let accountKey: String
    let queryDigest: String
    let bodyDigest: String
    let byteCount: Int
    let formatVersion: Int
    let savedAt: Date
    let overlayRevision: UInt64
    let viewportPayload: Data?
    let metaPayload: Data?
  }

  /// Compact page metadata stored in `timeline_page.meta_payload` so `mentionSuggestions` can
  /// assemble candidates without decoding full page body files from disk.
  struct PageMeta: Codable, Sendable {
    let query: QueryIdentity
    let fetchedAt: Date?
    let listMembersOwner: String?
    let users: [ValidatedMentionUser]
  }

  /// Entity index row written into `timeline_page_entity` in the same publish transaction.
  struct EntityKey: Hashable, Sendable {
    static let post = "p"
    static let user = "u"
    static let username = "n"
    let kind: String
    let key: String
  }

  /// Viewport payload stored in `timeline_page.viewport_payload`.
  struct StoredViewport: Codable, Equatable, Sendable {
    let anchor: ViewportAnchor?
  }

  enum PageBodyRead: Sendable {
    case decoded(PageBody, cost: Int)
    case miss(CacheMiss)
    case unreadable(FailureCategory)
  }

  static let maximumViewportBytes = 8_192

  static func extractEntityKeys(from archive: TimelineArchive) -> [EntityKey] {
    var keys: Set<EntityKey> = []
    keys.reserveCapacity(archive.posts.count + archive.users.count * 2)
    for projection in archive.posts {
      keys.insert(EntityKey(kind: EntityKey.post, key: projection.post.id.postID))
    }
    for user in archive.users {
      keys.insert(EntityKey(kind: EntityKey.user, key: user.id.userID))
      if let username = user.username?.lowercased(), !username.isEmpty {
        keys.insert(EntityKey(kind: EntityKey.username, key: username))
      }
    }
    return Array(keys)
  }

  static func decodePageBody(
    _ path: URL, expectedBytes: Int, query: QueryIdentity?, maximumEntryBytes: Int
  ) throws -> PageBodyRead {
    try Task.checkCancellation()
    let data: Data
    do {
      data = try TimelineCacheNames.boundedRead(path, maximumBytes: maximumEntryBytes)
    } catch CocoaError.fileReadNoSuchFile {
      return .miss(.absent)
    } catch {
      try Task.checkCancellation()
      if (error as NSError).domain == NSPOSIXErrorDomain, (error as NSError).code == Int(ENOENT) {
        return .miss(.absent)
      }
      return .unreadable(classifyPersistenceFailure(error))
    }
    try Task.checkCancellation()
    guard data.count <= maximumEntryBytes else { return .miss(.oversized) }
    guard data.count == expectedBytes else { return .miss(.corrupt) }
    let decoder = JSONDecoder()
    guard let body = try? decoder.decode(PageBody.self, from: data) else {
      try Task.checkCancellation()
      if let header = try? decoder.decode(Header.self, from: data),
        header.formatVersion != formatVersion
      {
        return .miss(.incompatible)
      }
      return .miss(.corrupt)
    }
    try Task.checkCancellation()
    guard body.formatVersion == formatVersion else { return .miss(.incompatible) }
    if let query, body.archive.query != query { return .miss(.corrupt) }
    guard (try? body.archive.validate()) != nil else { return .miss(.corrupt) }
    return .decoded(body, cost: data.count)
  }

  @concurrent static func decodeLargePageBody(
    _ path: URL, expectedBytes: Int, query: QueryIdentity, maximumEntryBytes: Int,
    afterDecode: (@Sendable () async -> Void)? = nil
  ) async throws -> PageBodyRead {
    let decoded = try decodePageBody(
      path, expectedBytes: expectedBytes, query: query, maximumEntryBytes: maximumEntryBytes)
    if let afterDecode {
      await afterDecode()
      try Task.checkCancellation()
    }
    return decoded
  }

  static func decodeViewport(_ data: Data?) -> ViewportAnchor? {
    guard let data, !data.isEmpty, data.count <= maximumViewportBytes else { return nil }
    return try? JSONDecoder().decode(StoredViewport.self, from: data).anchor
  }

  static func encodeViewport(_ anchor: ViewportAnchor?) throws -> Data {
    let data = try JSONEncoder().encode(StoredViewport(anchor: anchor))
    guard data.count <= maximumViewportBytes else { throw TimelineCacheError.oversized }
    return data
  }

  struct PreparedPageWrite: Sendable {
    let incoming: TimelineArchive
    let updatedOverlay: TimelineCacheOverlay
    let overlayChanged: Bool
    let envelope: Envelope
    let bodyData: Data
    let bodyDigest: String
    let viewportData: Data
    let metaData: Data
    let entityKeys: [EntityKey]
    let coldReadFailure: FailureCategory?
  }

  /// Prepares page encoding, digesting, entity extraction, and compact metadata completely
  /// outside SQLite transactions and (for large pages) off the actor.
  struct PageWriteInput: Sendable {
    let archive: TimelineArchive
    let cached: Envelope?
    let existingRow: PageRow?
    let existingBodyURL: URL?
    let overlay: TimelineCacheOverlay
    let latestViewport: LatestViewport?
    let now: Date
    let policy: TimelineCachePolicy

    @concurrent func prepareInBackground() async throws -> PreparedPageWrite {
      try prepare()
    }

    func prepare() throws -> PreparedPageWrite {
      try Task.checkCancellation()
      try archive.validate()
      var previous = cached
      var coldReadFailure: FailureCategory?
      if cached == nil, let row = existingRow, let bodyURL = existingBodyURL,
        row.formatVersion == formatVersion, row.byteCount <= policy.maximumEntryBytes
      {
        switch try decodePageBody(
          bodyURL, expectedBytes: row.byteCount, query: archive.query,
          maximumEntryBytes: policy.maximumEntryBytes)
        {
        case .decoded(let oldBody, _):
          let restored = oldBody.archive.replacingViewport(decodeViewport(row.viewportPayload))
          previous = Envelope(
            formatVersion: row.formatVersion, storedAt: row.savedAt, archive: restored,
            overlayRevision: row.overlayRevision)
        case .unreadable(let failure):
          coldReadFailure = failure
        case .miss:
          break
        }
      }
      try Task.checkCancellation()
      let saved = try previous.flatMap {
        try overlay.apply($0.archive, pageRevision: $0.overlayRevision ?? 0)?.boundedWindow()
      }
      let incoming = saved.map { archive.preservingNewerPosts(from: $0) } ?? archive
      var workingOverlay = overlay
      let overlayChanged = workingOverlay.observe(incoming)
      let revision = workingOverlay.revision
      guard
        let applied = try workingOverlay.apply(
          incoming, pageRevision: revision, includingConfirmedFacts: true)
      else { throw TimelineCacheError.superseded }
      let effectiveAnchor = latestViewport.map(\.anchor) ?? applied.viewport
      let effective = applied.replacingViewport(effectiveAnchor)
      let envelope = Envelope(
        formatVersion: formatVersion, storedAt: now, archive: effective, overlayRevision: revision)
      let bodyArchive = applied.replacingViewport(nil)
      let body = PageBody(formatVersion: formatVersion, archive: bodyArchive)
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      try Task.checkCancellation()
      let bodyData = try encoder.encode(body)
      guard bodyData.count <= policy.maximumEntryBytes, bodyData.count <= policy.byteCapacity else {
        throw TimelineCacheError.oversized
      }
      let bodyDigest = bodyData.sha256Hex
      let viewportData = try encodeViewport(effectiveAnchor)
      let meta = PageMeta(
        query: bodyArchive.query,
        fetchedAt: bodyArchive.fetchedAt,
        listMembersOwner: bodyArchive.query.timeline == .listMembers
          ? bodyArchive.query.owner : nil,
        users: bodyArchive.users.map(ValidatedMentionUser.init))
      let metaData = try JSONEncoder().encode(meta)
      let entityKeys = extractEntityKeys(from: bodyArchive)
      return PreparedPageWrite(
        incoming: incoming,
        updatedOverlay: workingOverlay,
        overlayChanged: overlayChanged,
        envelope: envelope,
        bodyData: bodyData,
        bodyDigest: bodyDigest,
        viewportData: viewportData,
        metaData: metaData,
        entityKeys: entityKeys,
        coldReadFailure: coldReadFailure)
    }
  }
}

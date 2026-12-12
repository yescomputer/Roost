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

  enum PageRead: Sendable {
    case decoded(Envelope, cost: Int, viewportStamp: SnapshotFileStamp?)
    case miss(CacheMiss)
    case unreadable(FailureCategory)
  }

  /// The actor checks the snapshot's identity on return, even for failures. Invalid sidecars
  /// are disposable and never cause a valid page to be rejected.
  static func decodePage(
    _ path: URL, query: QueryIdentity, maximumEntryBytes: Int, includeViewport: Bool
  ) throws -> PageRead {
    try Task.checkCancellation()
    let data: Data
    do {
      data = try TimelineCacheNames.boundedRead(path, maximumBytes: maximumEntryBytes)
    } catch {
      try Task.checkCancellation()
      return .unreadable(classifyPersistenceFailure(error))
    }
    try Task.checkCancellation()
    guard data.count <= maximumEntryBytes else { return .miss(.oversized) }
    let decoder = JSONDecoder()
    guard var envelope = try? decoder.decode(Envelope.self, from: data) else {
      try Task.checkCancellation()
      if let header = try? decoder.decode(Header.self, from: data),
        header.formatVersion != formatVersion
      {
        return .miss(.incompatible)
      }
      return .miss(.corrupt)
    }
    try Task.checkCancellation()
    guard envelope.formatVersion == formatVersion else { return .miss(.incompatible) }
    guard envelope.archive.query == query, (try? envelope.archive.validate()) != nil
    else { return .miss(.corrupt) }
    try Task.checkCancellation()
    var viewportStamp: SnapshotFileStamp?
    if includeViewport {
      let viewportPath = TimelineViewportFile.location(path)
      viewportStamp = try? SnapshotFileStamp.read(viewportPath)
      if let stamp = viewportStamp, stamp.size <= Int64(TimelineViewportFile.maximumBytes) {
        try Task.checkCancellation()
        if let bytes = try? TimelineCacheNames.boundedRead(
          viewportPath, maximumBytes: TimelineViewportFile.maximumBytes),
          let identity = try? TimelineViewportFile.ContentIdentity(
            path, maximumBytes: maximumEntryBytes)
        {
          try Task.checkCancellation()
          let archive = viewportAware(
            envelope.archive, snapshotIdentity: identity, viewportData: bytes)
          envelope = replacingArchive(envelope, with: archive)
        }
      }
    }
    return .decoded(envelope, cost: data.count, viewportStamp: viewportStamp)
  }

  @concurrent static func decodeLargePage(
    _ path: URL, query: QueryIdentity, maximumEntryBytes: Int,
    afterDecode: (@Sendable () async -> Void)? = nil
  ) async throws -> PageRead {
    let decoded = try decodePage(
      path, query: query, maximumEntryBytes: maximumEntryBytes, includeViewport: true)
    if let afterDecode {
      await afterDecode()
      try Task.checkCancellation()
    }
    return decoded
  }

  struct PreparedPageWrite: Sendable {
    let incoming: TimelineArchive
    let envelope: Envelope
    let data: Data
    let coldReadFailure: FailureCategory?
  }

  /// Only values cross the actor boundary. Observing the write here affects a local copy.
  /// Shared observations, publication and the LRU change together after ticket validation.
  struct PageWriteInput: Sendable {
    let archive: TimelineArchive
    let cached: Envelope?
    let path: URL
    let stamp: SnapshotFileStamp?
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
      if cached == nil, let stamp, stamp.size <= Int64(policy.maximumEntryBytes) {
        let read = try decodePage(
          path, query: archive.query,
          maximumEntryBytes: policy.maximumEntryBytes, includeViewport: false)
        switch read {
        case .decoded(let old, _, _): previous = old
        case .unreadable(let failure): coldReadFailure = failure
        case .miss: break
        }
      }
      try Task.checkCancellation()
      let saved = try previous.flatMap {
        try overlay.apply($0.archive, pageRevision: $0.overlayRevision ?? 0)?.boundedWindow()
      }
      let incoming = saved.map { archive.preservingNewerPosts(from: $0) } ?? archive
      var workingOverlay = overlay
      workingOverlay.observe(incoming)
      let revision = workingOverlay.revision
      guard
        let body = try workingOverlay.apply(
          incoming, pageRevision: revision, includingConfirmedFacts: true)
      else { throw TimelineCacheError.superseded }
      let effective = latestViewport.map { body.replacingViewport($0.anchor) } ?? body
      let envelope = Envelope(
        formatVersion: formatVersion, storedAt: now, archive: effective, overlayRevision: revision)
      try Task.checkCancellation()
      let data = try JSONEncoder().encode(envelope)
      guard data.count <= policy.maximumEntryBytes, data.count <= policy.byteCapacity else {
        throw TimelineCacheError.oversized
      }
      return PreparedPageWrite(
        incoming: incoming, envelope: envelope, data: data, coldReadFailure: coldReadFailure)
    }
  }

  static func replacingArchive(_ envelope: Envelope, with archive: TimelineArchive)
    -> Envelope
  {
    Envelope(
      formatVersion: envelope.formatVersion, storedAt: envelope.storedAt, archive: archive,
      overlayRevision: envelope.overlayRevision)
  }
}

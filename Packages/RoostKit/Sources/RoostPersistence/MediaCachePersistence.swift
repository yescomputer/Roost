import Foundation
import RoostDiagnostics
import RoostIdentity
import RoostMedia
import SwiftData

extension MediaPersistenceActor {
  func synchronizeMedia(_ owner: AccountRef) {
    if owner.sessionGeneration > (mediaGenerations[owner.id] ?? 0) {
      mediaGenerations[owner.id] = owner.sessionGeneration
    }
  }
  private func validateMedia(_ scope: MediaCacheScope, owner: AccountRef?) throws {
    try Task.checkCancellation()
    switch scope {
    case .publicResource: guard owner == nil else { throw MediaCacheError.wrongOwner }
    case .account(let id):
      guard let owner, owner.id == id else { throw MediaCacheError.wrongOwner }
      guard owner.sessionGeneration >= (mediaGenerations[id] ?? 0) else {
        throw MediaCacheError.superseded
      }
      if let retired = retiredGenerations[id], owner.sessionGeneration <= retired {
        throw MediaCacheError.superseded
      }
      synchronizeMedia(owner)
    }
  }
  private func mediaRow(_ key: String) throws -> MediaCacheEntry? {
    var descriptor = FetchDescriptor<MediaCacheEntry>(
      predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    return try modelContext.fetch(descriptor).first
  }
  private func mediaRows() throws -> [MediaCacheEntry] {
    fullMediaScans += 1
    return try modelContext.fetch(
      FetchDescriptor(sortBy: [
        SortDescriptor(\MediaCacheEntry.accessOrder), SortDescriptor(\.key),
      ]))
  }
  private func mediaSequence() throws -> MediaCacheSequence {
    if let row = try modelContext.fetch(FetchDescriptor<MediaCacheSequence>()).first {
      return row
    }
    let sequence = MediaCacheSequence()
    var newest = FetchDescriptor<MediaCacheEntry>(sortBy: [
      SortDescriptor(\.accessOrder, order: .reverse)
    ])
    newest.fetchLimit = 1
    sequence.value = try modelContext.fetch(newest).first?.accessOrder ?? 0
    modelContext.insert(sequence)
    return sequence
  }
  private func nextMediaOrder() throws -> Int64 {
    let sequence = try mediaSequence()
    guard sequence.value >= 0, sequence.value < Int64.max else {
      throw MediaCacheError.sequenceExhausted
    }
    sequence.value += 1
    return sequence.value
  }
  private func mediaTransaction<T>(_ operation: () throws -> T) throws -> T {
    do {
      let result = try operation()
      try Task.checkCancellation()
      if modelContext.hasChanges {
        try modelContext.saveRecordingFailure()
        mediaCommits += 1
      }
      pendingMediaTouches = 0
      mediaTouchFlush?.cancel()
      mediaTouchFlush = nil
      return result
    } catch {
      modelContext.rollback()
      Diagnostics(category: .persistence).record(
        .persistenceTransactionFailed, cause: classifyPersistenceFailure(error),
        stage: .databaseCommit)
      mediaBudget = nil
      pendingMediaTouches = 0
      mediaTouchFlush?.cancel()
      mediaTouchFlush = nil
      throw error
    }
  }
  private typealias Blob = MediaBlobIdentity
  private func blob(_ row: MediaCacheEntry) -> Blob {
    Blob(namespace: row.namespace, hash: row.blob)
  }
  private func checkMediaRow(_ row: MediaCacheEntry) throws {
    guard MediaCacheFiles.validDigest(row.key), MediaCacheFiles.validDigest(row.namespace),
      MediaCacheFiles.validDigest(row.blob),
      row.byteCount >= 0, row.accessOrder > 0, row.storedAt.timeIntervalSince1970.isFinite,
      row.expiresAt.timeIntervalSince1970.isFinite
    else { throw MediaCacheError.corruptIndex }
  }
  private func prepareMediaBudget() throws {
    guard mediaBudget == nil else { return }
    var index = MediaBudgetIndex()
    for row in try mediaRows() {
      try checkMediaRow(row)
      try index.insert(blob(row), bytes: row.byteCount)
    }
    mediaBudget = index
  }
  private func overMediaBudget(_ capacity: Int, _ maximumEntries: Int) -> Bool {
    (mediaBudget?.bytes ?? 0) > Int64(capacity) || (mediaBudget?.count ?? 0) > maximumEntries
  }
  private func pruneMediaBudget(_ capacity: Int, maximumEntries: Int) throws -> [Blob] {
    try prepareMediaBudget()
    var removed: [Blob] = []
    while overMediaBudget(capacity, maximumEntries) {
      var descriptor = FetchDescriptor<MediaCacheEntry>(sortBy: [
        SortDescriptor(\.accessOrder), SortDescriptor(\.key),
      ])
      descriptor.fetchLimit = 64
      let rows = try modelContext.fetch(descriptor)
      evictionFetches += 1
      guard !rows.isEmpty else { throw MediaCacheError.corruptIndex }
      for row in rows where overMediaBudget(capacity, maximumEntries) {
        try checkMediaRow(row)
        let id = blob(row)
        modelContext.delete(row)
        if try mediaBudget?.remove(id) == true { removed.append(id) }
      }
    }
    return removed
  }
  private func removeUnreferenced(_ blobs: [Blob], files: MediaCacheFiles) throws {
    for item in Set(blobs) {
      let namespace = item.namespace
      let hash = item.hash
      let references = try modelContext.fetchCount(
        FetchDescriptor<MediaCacheEntry>(
          predicate: #Predicate { $0.namespace == namespace && $0.blob == hash }))
      if references == 0 { try files.remove(namespace: item.namespace, blob: item.hash) }
    }
  }
  func flushMediaAccesses() throws {
    guard pendingMediaTouches > 0 else { return }
    do { try mediaTransaction {} } catch {
      Diagnostics(category: .persistence).record(.mediaCacheAccessFlushFailed)
      throw error
    }
  }
  private func recordMediaAccess(_ row: MediaCacheEntry) throws {
    row.accessOrder = try nextMediaOrder()
    pendingMediaTouches += 1
    if pendingMediaTouches >= 256 {
      try flushMediaAccesses()
    } else if mediaTouchFlush == nil {
      mediaTouchFlush = Task { [weak self] in
        do {
          try await Task.sleep(for: .seconds(30))
          try await self?.flushMediaAccesses()
        } catch {}
      }
    }
  }

  func loadMedia(
    _ key: MediaByteKey, owner: AccountRef?, configuration: MediaCacheConfiguration, now: Date
  ) throws -> MediaCachedBytes? {
    try validateMedia(key.scope, owner: owner)
    guard let row = try mediaRow(key.digest), row.namespace == key.namespaceDigest else {
      return nil
    }
    guard (try? checkMediaRow(row)) != nil, row.byteCount <= configuration.policy.maximumEntryBytes
    else { return nil }
    // A hit checks the indexed size, not a digest of every byte: blobs are only ever published
    // complete, and damaged content fails image decoding, which evicts the entry.
    let data: Data
    do {
      guard
        let bytes = try configuration.files.read(
          namespace: row.namespace, blob: row.blob, expectedBytes: Int(row.byteCount))
      else { return nil }
      data = bytes
    } catch is CancellationError { throw CancellationError() } catch {
      Diagnostics(category: .persistence).record(
        .mediaCacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheRead)
      return nil
    }
    try recordMediaAccess(row)
    return MediaCachedBytes(data: data, expiresAt: row.expiresAt)
  }

  func storeMedia(
    _ data: Data, key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?,
    configuration: MediaCacheConfiguration, now: Date
  ) throws -> MediaCachedBytes {
    return try Diagnostics(category: .persistence).measure(
      .mediaCacheStore, failure: .mediaCacheStoreFailed, stage: .mediaStore,
      classify: classifyPersistenceFailure
    ) {
      try validateMedia(key.scope, owner: owner)
      let policy = configuration.policy
      guard !data.isEmpty else { throw MediaCacheError.invalidData }
      guard data.count <= policy.maximumEntryBytes, data.count <= policy.byteCapacity else {
        throw MediaCacheError.oversized
      }
      guard now.timeIntervalSince1970.isFinite, maxAge.map({ $0.isFinite && $0 >= 0 }) ?? true
      else {
        throw MediaCacheError.invalidPolicy
      }
      let expires = now.addingTimeInterval(
        min(maxAge ?? policy.readFreshness, policy.readFreshness))
      try prepareMediaBudget()
      let contentHash = MediaCacheFiles.digest(data)
      try configuration.files.write(data, namespace: key.namespaceDigest, blob: contentHash)
      var oldBlob: Blob?
      let removed = try mediaTransaction {
        let order = try nextMediaOrder()
        if let row = try mediaRow(key.digest) {
          oldBlob = blob(row)
          _ = try mediaBudget?.remove(blob(row))
          row.namespace = key.namespaceDigest
          row.blob = contentHash
          row.byteCount = Int64(data.count)
          row.storedAt = now
          row.expiresAt = expires
          row.accessOrder = order
        } else {
          modelContext.insert(
            MediaCacheEntry(
              key: key.digest, namespace: key.namespaceDigest,
              blob: contentHash, byteCount: Int64(data.count), storedAt: now, expiresAt: expires,
              accessOrder: order))
        }
        try mediaBudget?.insert(
          Blob(namespace: key.namespaceDigest, hash: contentHash), bytes: Int64(data.count))
        let removed = try pruneMediaBudget(
          policy.byteCapacity, maximumEntries: policy.maximumEntries)
        try configuration.beforeIndexCommit()
        return removed
      }
      try removeUnreferenced(removed + [oldBlob].compactMap { $0 }, files: configuration.files)
      return MediaCachedBytes(data: data, expiresAt: expires)
    }
  }
  func removeMedia(_ key: MediaByteKey, owner: AccountRef?, configuration: MediaCacheConfiguration)
    throws
  {
    try validateMedia(key.scope, owner: owner)
    guard let row = try mediaRow(key.digest), row.namespace == key.namespaceDigest else { return }
    try prepareMediaBudget()
    let old = blob(row)
    try mediaTransaction {
      modelContext.delete(row)
      _ = try mediaBudget?.remove(old)
    }
    try removeUnreferenced([old], files: configuration.files)
  }
  func clearMedia(
    scope: MediaCacheScope, owner: AccountRef?, configuration: MediaCacheConfiguration
  ) throws {
    try validateMedia(scope, owner: owner)
    let namespace = MediaByteKey(scope: scope, resource: "", variant: "").namespaceDigest
    let rows = try modelContext.fetch(
      FetchDescriptor<MediaCacheEntry>(
        predicate: #Predicate { $0.namespace == namespace }))
    try mediaTransaction { for row in rows { modelContext.delete(row) } }
    mediaBudget = nil
    try configuration.files.removeNamespace(namespace)
  }
  func cleanupMedia(configuration: MediaCacheConfiguration, now: Date, force: Bool) throws
    -> MediaCacheCleanup
  {
    try Task.checkCancellation()
    guard now.timeIntervalSince1970.isFinite else { throw MediaCacheError.invalidPolicy }
    let policy = configuration.policy
    try flushMediaAccesses()
    // One pass over the index: expired and invalid rows go, the rest rebuild the byte budget,
    // and the surviving blob set answers both file removal and the orphan sweep.
    var scanned = 0
    var kept = Set<Blob>()
    var skipped = false
    let removed: [Blob] = try mediaTransaction {
      let sequence = try mediaSequence()
      if !force, let last = sequence.lastCleanup, now >= last,
        now.timeIntervalSince(last) < policy.cleanupInterval
      {
        skipped = true
        return []
      }
      var deleted: [Blob] = []
      var index = MediaBudgetIndex()
      for row in try mediaRows() {
        scanned += 1
        let invalid = (try? checkMediaRow(row)) == nil
        if invalid || now.timeIntervalSince(row.storedAt) > policy.retention {
          if !invalid { deleted.append(blob(row)) }
          modelContext.delete(row)
        } else {
          try index.insert(blob(row), bytes: row.byteCount)
          kept.insert(blob(row))
        }
      }
      mediaBudget = index
      let pruned = try pruneMediaBudget(policy.byteCapacity, maximumEntries: policy.maximumEntries)
      kept.subtract(pruned)
      sequence.lastCleanup = now
      return deleted + pruned
    }
    if skipped {
      return MediaCacheCleanup(
        removedEntries: 0, removedOrphans: 0, indexedBytes: nil, skipped: true)
    }
    for item in Set(removed) where !kept.contains(item) {
      try configuration.files.remove(namespace: item.namespace, blob: item.hash)
    }
    let orphans = try configuration.files.sweep(
      references: Set(kept.map { $0.namespace + "/" + $0.hash }), now: now,
      grace: policy.orphanGrace)
    return MediaCacheCleanup(
      removedEntries: scanned - (mediaBudget?.count ?? 0), removedOrphans: orphans,
      indexedBytes: mediaBudget.map { Int($0.bytes) }, skipped: false)
  }
}

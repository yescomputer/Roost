import Foundation
import RoostDiagnostics
import RoostIdentity
import RoostMedia
import SwiftData

extension MediaPersistenceActor {
  func synchronizeMedia(_ owner: AccountRef) {
    if owner.sessionGeneration > (mediaGenerations[owner.id] ?? 0) {
      mediaGenerations[owner.id] = owner.sessionGeneration
      invalidateActiveMediaWrites {
        $0.owner?.id == owner.id
          && ($0.owner?.sessionGeneration ?? 0) < owner.sessionGeneration
      }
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
    var descriptor = FetchDescriptor<MediaCacheEntry>()
    descriptor.includePendingChanges = false
    return try modelContext.fetch(descriptor)
  }
  private func mediaSequence() throws -> MediaCacheSequence {
    if let cached = pendingMediaSequence {
      return cached
    }
    mediaSequenceFetches += 1
    if let row = try modelContext.fetch(FetchDescriptor<MediaCacheSequence>()).first {
      pendingMediaSequence = row
      return row
    }
    let sequence = MediaCacheSequence()
    var newest = FetchDescriptor<MediaCacheEntry>(sortBy: [
      SortDescriptor(\.accessOrder, order: .reverse)
    ])
    newest.fetchLimit = 1
    sequence.value = try modelContext.fetch(newest).first?.accessOrder ?? 0
    modelContext.insert(sequence)
    pendingMediaSequence = sequence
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
        mediaIndexMutationEpoch &+= 1
        cancelInFlightMediaBudgetBuild()
      }
      clearPendingMediaTouches()
      return result
    } catch {
      modelContext.rollback()
      Diagnostics(category: .persistence).record(
        .persistenceTransactionFailed, cause: classifyPersistenceFailure(error),
        stage: .databaseCommit)
      invalidateMediaBudget()
      clearPendingMediaTouches()
      throw error
    }
  }
  private typealias Blob = MediaBlobIdentity
  private struct ValidatedMediaEntry {
    let blob: Blob
    let byteCount: Int64
    let accessOrder: Int64
    let storedAt: Date
    let expiresAt: Date
  }
  private func blob(_ row: MediaCacheEntry) -> Blob {
    Blob(namespace: row.namespace, hash: row.blob)
  }
  private func validatedMediaEntry(
    _ row: MediaCacheEntry, key knownKey: String? = nil,
    validateBlob: (Blob) throws -> Void = {
      guard MediaCacheFiles.validDigest($0.namespace), MediaCacheFiles.validDigest($0.hash)
      else { throw MediaCacheError.corruptIndex }
    }
  ) throws -> ValidatedMediaEntry {
    let key = knownKey ?? row.key
    let byteCount = row.byteCount
    let accessOrder = row.accessOrder
    let storedAt = row.storedAt
    let expiresAt = row.expiresAt
    guard MediaCacheFiles.validDigest(key),
      byteCount >= 0, accessOrder > 0,
      storedAt.timeIntervalSince1970.isFinite,
      expiresAt.timeIntervalSince1970.isFinite
    else { throw MediaCacheError.corruptIndex }
    let id = Blob(namespace: row.namespace, hash: row.blob)
    try validateBlob(id)
    return ValidatedMediaEntry(
      blob: id, byteCount: byteCount, accessOrder: accessOrder, storedAt: storedAt,
      expiresAt: expiresAt)
  }
  private func validatedMediaEntry(
    _ row: MediaCacheEntry, validNamespaces: inout Set<String>, budget: MediaBudgetIndex
  ) throws -> ValidatedMediaEntry {
    try validatedMediaEntry(row) { id in
      guard !budget.contains(id) else { return }
      if !validNamespaces.contains(id.namespace) {
        guard MediaCacheFiles.validDigest(id.namespace) else { throw MediaCacheError.corruptIndex }
        validNamespaces.insert(id.namespace)
      }
      guard MediaCacheFiles.validDigest(id.hash) else { throw MediaCacheError.corruptIndex }
    }
  }
  private struct EvictionPlan {
    var victims: [MediaCacheEntry] = []
    var removedBlobs: [Blob] = []
  }
  private struct MediaBudgetScanFilter {
    let policy: MediaCachePolicy
    let now: Date
    let allowExpired: Bool
  }
  private enum ChunkedBudgetScanOutcome {
    case built(MediaBudgetIndex, hasExpired: Bool)
    case invalidated
    case fallbackRequired
  }
  private enum WarmExpiredCleanupOutcome {
    case completed(MediaCacheCleanup)
    case fallbackRequired(removedEntries: Int)
  }
  private func loadMediaBudgetSynchronously() throws -> MediaBudgetIndex {
    var index = MediaBudgetIndex()
    var validNamespaces = Set<String>()
    let rows = try mediaRows()
    index.reserveCapacity(rows.count)
    for row in rows {
      let entry = try validatedMediaEntry(row, validNamespaces: &validNamespaces, budget: index)
      try index.insert(entry.blob, bytes: entry.byteCount)
    }
    return index
  }
  private func prepareMediaBudget(
    scope: MediaCacheScope, owner: AccountRef?, namespace: String
  ) async throws {
    guard mediaBudget == nil else { return }
    nextMediaWriteID &+= 1
    let requestID = nextMediaWriteID
    activeMediaWrites[requestID] = ActiveMediaWrite(namespace: namespace, owner: owner)
    defer { activeMediaWrites.removeValue(forKey: requestID) }

    while mediaBudget == nil {
      try validateMedia(scope, owner: owner)
      guard activeMediaWrites[requestID]?.invalidated != true else {
        throw MediaCacheError.superseded
      }
      var estimatedCount: Int?
      if mediaBudgetBuild == nil {
        let count = try mediaRowCount()
        if count == 0 {
          mediaBudget = MediaBudgetIndex()
          fullMediaScans += 1
          return
        }
        estimatedCount = count
      }
      try await joinOrStartMediaBudgetBuild(requestID: requestID, estimatedCount: estimatedCount)
    }
    try validateMedia(scope, owner: owner)
    guard activeMediaWrites[requestID]?.invalidated != true else {
      throw MediaCacheError.superseded
    }
  }
  private func joinOrStartMediaBudgetBuild(requestID: UInt64, estimatedCount: Int?) async throws {
    try Task.checkCancellation()
    let buildID: UInt64
    if let existing = mediaBudgetBuild {
      buildID = existing.id
    } else {
      nextMediaBudgetBuildID &+= 1
      let id = nextMediaBudgetBuildID
      let startEpoch = mediaIndexMutationEpoch
      let task = Task<Void, Never> { [weak self] in
        await self?.runMediaBudgetBuild(
          id: id, startEpoch: startEpoch, estimatedCount: estimatedCount)
      }
      mediaBudgetBuild = MediaBudgetBuild(id: id, startEpoch: startEpoch, task: task)
      buildID = id
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, any Error>) in
        guard !Task.isCancelled else {
          continuation.resume(throwing: CancellationError())
          cancelMediaBudgetBuildIfAbandoned(id: buildID)
          return
        }
        guard activeMediaWrites[requestID]?.invalidated != true else {
          continuation.resume(throwing: MediaCacheError.superseded)
          cancelMediaBudgetBuildIfAbandoned(id: buildID)
          return
        }
        guard mediaBudgetBuild?.id == buildID else {
          continuation.resume()
          return
        }
        mediaBudgetBuild?.waiters[requestID] = continuation
        mediaWork.onMediaBudgetWaiterJoined?(mediaBudgetWaiterCount)
      }
    } onCancel: {
      Task { [weak self] in
        await self?.cancelMediaBudgetWaiter(buildID: buildID, requestID: requestID)
      }
    }
  }
  private func runMediaBudgetBuild(id: UInt64, startEpoch: UInt64, estimatedCount: Int?) async {
    let result: Result<Void, any Error>
    do {
      let outcome = try await scanMediaBudgetChunked(
        startEpoch: startEpoch, stopWhenWarm: true, filter: nil, estimatedCount: estimatedCount)
      guard mediaBudgetBuild?.id == id else { return }
      switch outcome {
      case .built(let index, _):
        mediaBudget = index
        fullMediaScans += 1
        result = .success(())
      case .invalidated:
        result = .success(())
      case .fallbackRequired:
        guard mediaIndexMutationEpoch == startEpoch, mediaBudget == nil else {
          result = .success(())
          break
        }
        mediaBudget = try loadMediaBudgetSynchronously()
        result = .success(())
      }
    } catch is CancellationError {
      guard mediaBudgetBuild?.id == id else { return }
      result = .success(())
    } catch {
      guard mediaBudgetBuild?.id == id else { return }
      result = .failure(error)
    }
    finishMediaBudgetBuild(id: id, result: result)
  }
  private func finishMediaBudgetBuild(id: UInt64, result: Result<Void, any Error>) {
    guard let build = mediaBudgetBuild, build.id == id else { return }
    mediaBudgetBuild = nil
    for (requestID, continuation) in build.waiters {
      if activeMediaWrites[requestID]?.invalidated == true {
        continuation.resume(throwing: MediaCacheError.superseded)
      } else {
        continuation.resume(with: result)
      }
    }
  }
  private func cancelMediaBudgetWaiter(buildID: UInt64, requestID: UInt64) {
    guard mediaBudgetBuild?.id == buildID,
      let continuation = mediaBudgetBuild?.waiters.removeValue(forKey: requestID)
    else { return }
    cancelMediaBudgetBuildIfAbandoned(id: buildID)
    continuation.resume(throwing: CancellationError())
  }
  private func cancelMediaBudgetBuildIfAbandoned(id: UInt64) {
    guard let build = mediaBudgetBuild, build.id == id, build.waiters.isEmpty else { return }
    mediaBudgetBuild = nil
    build.task.cancel()
  }
  private func overMediaBudget(_ capacity: Int, _ maximumEntries: Int) -> Bool {
    (mediaBudget?.bytes ?? 0) > Int64(capacity) || (mediaBudget?.count ?? 0) > maximumEntries
  }
  private func planMediaEviction(
    capacity: Int, maximumEntries: Int, protectedKey: String
  ) throws -> EvictionPlan {
    guard mediaBudget != nil else { throw MediaCacheError.corruptIndex }
    guard overMediaBudget(capacity, maximumEntries) else { return EvictionPlan() }
    var plan = EvictionPlan()
    var deferredTouched: [(order: Int64, key: String, blob: Blob, row: MediaCacheEntry)] = []
    var cursorOrder: Int64?
    var offsetAtCursorOrder = 0
    var batchLimit = 64
    let sortBy: [SortDescriptor<MediaCacheEntry>] = [
      SortDescriptor(\.accessOrder), SortDescriptor(\.key),
    ]
    // Select victims before mutating or inserting any MediaCacheEntry in this context so
    // committed-only paginated queries cannot overwrite pending writes or LRU touch orders.
    while overMediaBudget(capacity, maximumEntries) {
      try Task.checkCancellation()
      let neededEntries = max(0, (mediaBudget?.count ?? 0) - maximumEntries)
      let limit = min(256, max(batchLimit, neededEntries))
      var descriptor: FetchDescriptor<MediaCacheEntry>
      if let cursorOrder {
        descriptor = FetchDescriptor<MediaCacheEntry>(
          predicate: #Predicate { $0.accessOrder >= cursorOrder && $0.key != protectedKey },
          sortBy: sortBy)
        descriptor.fetchOffset = offsetAtCursorOrder
      } else {
        descriptor = FetchDescriptor<MediaCacheEntry>(
          predicate: #Predicate { $0.key != protectedKey }, sortBy: sortBy)
      }
      descriptor.fetchLimit = limit
      descriptor.includePendingChanges = false
      let rows = try modelContext.fetch(descriptor)
      evictionFetches += 1
      if rows.isEmpty { break }
      for row in rows {
        guard overMediaBudget(capacity, maximumEntries) else { break }
        let key = row.key
        let entry = try validatedMediaEntry(row, key: key)
        let committedOrder = entry.accessOrder
        if cursorOrder == committedOrder {
          offsetAtCursorOrder += 1
        } else {
          cursorOrder = committedOrder
          offsetAtCursorOrder = 1
        }
        if let pending = pendingMediaTouchOrders[key] {
          deferredTouched.append((order: pending.order, key: key, blob: entry.blob, row: row))
          continue
        }
        plan.victims.append(row)
        if try mediaBudget?.remove(entry.blob) == true { plan.removedBlobs.append(entry.blob) }
      }
      if rows.count < limit { break }
      batchLimit = min(256, batchLimit * 2)
    }
    if !deferredTouched.isEmpty, overMediaBudget(capacity, maximumEntries) {
      deferredTouched.sort {
        if $0.order != $1.order { return $0.order < $1.order }
        return $0.key < $1.key
      }
      for item in deferredTouched where overMediaBudget(capacity, maximumEntries) {
        plan.victims.append(item.row)
        if try mediaBudget?.remove(item.blob) == true { plan.removedBlobs.append(item.blob) }
      }
    }
    guard !overMediaBudget(capacity, maximumEntries) else { throw MediaCacheError.corruptIndex }
    return plan
  }
  func applyPendingMediaTouches() {
    for item in pendingMediaTouchOrders.values {
      item.row.accessOrder = item.order
    }
  }
  private func pruneSurvivors(
    _ survivors: [(row: MediaCacheEntry, blob: Blob)], capacity: Int, maximumEntries: Int
  ) throws -> [Blob] {
    guard overMediaBudget(capacity, maximumEntries) else { return [] }
    var ordered = survivors.map {
      (order: $0.row.accessOrder, key: $0.row.key, blob: $0.blob, row: $0.row)
    }
    ordered.sort {
      if $0.order != $1.order { return $0.order < $1.order }
      return $0.key < $1.key
    }
    var removed: [Blob] = []
    for item in ordered where overMediaBudget(capacity, maximumEntries) {
      modelContext.delete(item.row)
      if try mediaBudget?.remove(item.blob) == true { removed.append(item.blob) }
    }
    guard !overMediaBudget(capacity, maximumEntries) else { throw MediaCacheError.corruptIndex }
    return removed
  }
  private static let fileRemovalChunkSize = 16

  private func removeUnreferenced(_ blobs: [Blob], files: MediaCacheFiles) throws {
    let candidates = Set(blobs)
    guard !candidates.isEmpty, let budget = mediaBudget else { return }
    for item in candidates where !budget.contains(item) {
      try files.remove(namespace: item.namespace, blob: item.hash)
    }
  }
  private func removeUnreferencedChunked(_ blobs: [Blob], files: MediaCacheFiles) async throws {
    guard !blobs.isEmpty else { return }
    let startInvalidationEpoch = mediaBudgetInvalidationEpoch
    // Separate the preceding SQLite commit from the first batch of file unlinks.
    await Task.yield()
    try Task.checkCancellation()
    guard mediaBudgetInvalidationEpoch == startInvalidationEpoch, mediaBudget != nil else { return }
    var candidates: [Blob] = []
    candidates.reserveCapacity(blobs.count)
    var seen = Set<Blob>(minimumCapacity: blobs.count)
    for blob in blobs where seen.insert(blob).inserted {
      candidates.append(blob)
    }
    let chunkSize = Self.fileRemovalChunkSize
    var offset = 0
    while offset < candidates.count {
      try Task.checkCancellation()
      guard mediaBudgetInvalidationEpoch == startInvalidationEpoch,
        let budget = mediaBudget
      else { return }
      let end = min(offset + chunkSize, candidates.count)
      let unreferenced = candidates[offset..<end].filter { !budget.contains($0) }
      if !unreferenced.isEmpty {
        try files.remove(unreferenced)
      }
      offset = end
      if offset < candidates.count {
        await mediaWork.beforeMediaCleanupYield?()
        await Task.yield()
      }
    }
  }
  func flushMediaAccesses() throws {
    guard pendingMediaTouches > 0 else { return }
    do {
      try mediaTransaction {
        applyPendingMediaTouches()
      }
    } catch {
      Diagnostics(category: .persistence).record(.mediaCacheAccessFlushFailed)
      throw error
    }
  }

  /// SwiftData can apply a batch delete immediately. Commit touch ordering first, then
  /// invalidate the budget on either success or failure before admitting another writer.
  func batchDeleteMediaEntries(where predicate: Predicate<MediaCacheEntry>) throws {
    try Task.checkCancellation()
    var descriptor = FetchDescriptor<MediaCacheEntry>(predicate: predicate)
    descriptor.includePendingChanges = false
    guard try modelContext.fetchCount(descriptor) > 0 else { return }
    try flushMediaAccesses()
    try Task.checkCancellation()
    defer {
      invalidateMediaBudget()
      clearPendingMediaTouches()
    }
    do {
      try modelContext.delete(model: MediaCacheEntry.self, where: predicate)
      if modelContext.hasChanges {
        try modelContext.saveRecordingFailure()
      }
      mediaCommits += 1
    } catch {
      modelContext.rollback()
      Diagnostics(category: .persistence).record(
        .persistenceTransactionFailed, cause: classifyPersistenceFailure(error),
        stage: .databaseCommit)
      throw error
    }
  }

  /// A renamed directory can no longer receive new writes. Keep ownership through
  /// recursive removal, even when the caller is cancelled after the index commit.
  @discardableResult
  func removeRetiredMediaDirectories(_ directories: [String], files: MediaCacheFiles) async throws
    -> Int
  {
    let claimed = directories.filter { activeRetiredMediaDirectories.insert($0).inserted }
    guard !claimed.isEmpty else { return 0 }
    defer { activeRetiredMediaDirectories.subtract(claimed) }
    await mediaWork.beforeRetiredDirectoryRemoval?()
    return try await files.removeRetiredDirectories(claimed)
  }
  private func recordMediaAccess(key: String, row: MediaCacheEntry) throws {
    let nextOrder = try nextMediaOrder()
    pendingMediaTouchOrders[key] = (row: row, order: nextOrder)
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
    let keyDigest = key.digest
    let namespaceDigest = key.namespaceDigest
    guard let row = try mediaRow(keyDigest), row.namespace == namespaceDigest else {
      return nil
    }
    guard let entry = try? validatedMediaEntry(row, key: keyDigest),
      entry.byteCount <= configuration.policy.maximumEntryBytes
    else { return nil }
    // A hit checks the indexed size, not a digest of every byte: blobs are only ever published
    // complete, and damaged content fails image decoding, which evicts the entry.
    let data: Data
    do {
      guard
        let bytes = try configuration.files.read(
          namespace: entry.blob.namespace, blob: entry.blob.hash,
          expectedBytes: Int(entry.byteCount))
      else { return nil }
      data = bytes
    } catch is CancellationError { throw CancellationError() } catch {
      Diagnostics(category: .persistence).record(
        .mediaCacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheRead)
      return nil
    }
    try recordMediaAccess(key: keyDigest, row: row)
    return MediaCachedBytes(data: data, expiresAt: entry.expiresAt)
  }

  private func validatedStoreExpiration(
    data: Data, policy: MediaCachePolicy, now: Date, maxAge: TimeInterval?
  ) throws -> Date {
    guard !data.isEmpty else { throw MediaCacheError.invalidData }
    guard data.count <= policy.maximumEntryBytes, data.count <= policy.byteCapacity else {
      throw MediaCacheError.oversized
    }
    guard now.timeIntervalSince1970.isFinite, maxAge.map({ $0.isFinite && $0 >= 0 }) ?? true else {
      throw MediaCacheError.invalidPolicy
    }
    return now.addingTimeInterval(min(maxAge ?? policy.readFreshness, policy.readFreshness))
  }

  func storeMedia(
    _ data: Data, key: MediaByteKey, owner: AccountRef?, maxAge: TimeInterval?,
    configuration: MediaCacheConfiguration, now: Date
  ) async throws -> MediaCachedBytes {
    let policy = configuration.policy
    let keyDigest = key.digest
    let namespaceDigest = key.namespaceDigest
    var preparedExpires: Date?
    if mediaBudget == nil {
      do {
        try validateMedia(key.scope, owner: owner)
        preparedExpires = try validatedStoreExpiration(
          data: data, policy: policy, now: now, maxAge: maxAge)
        try await prepareMediaBudget(scope: key.scope, owner: owner, namespace: namespaceDigest)
      } catch {
        Diagnostics(category: .persistence).record(
          .mediaCacheStoreFailed, cause: classifyPersistenceFailure(error), stage: .mediaStore)
        throw error
      }
    }
    return try Diagnostics(category: .persistence).measure(
      .mediaCacheStore, failure: .mediaCacheStoreFailed, stage: .mediaStore,
      classify: classifyPersistenceFailure
    ) {
      try validateMedia(key.scope, owner: owner)
      let expires: Date
      if let preparedExpires {
        expires = preparedExpires
      } else {
        expires = try validatedStoreExpiration(
          data: data, policy: policy, now: now, maxAge: maxAge)
      }
      let contentHash = MediaCacheFiles.digest(data)
      try configuration.files.write(data, namespace: namespaceDigest, blob: contentHash)
      var oldBlob: Blob?
      let removed = try mediaTransaction {
        let existingRow = try mediaRow(keyDigest)
        let order = try nextMediaOrder()
        if let existingRow {
          let existingBlob = blob(existingRow)
          oldBlob = existingBlob
          _ = try mediaBudget?.remove(existingBlob)
        }
        try mediaBudget?.insert(
          Blob(namespace: namespaceDigest, hash: contentHash), bytes: Int64(data.count))
        let plan = try planMediaEviction(
          capacity: policy.byteCapacity, maximumEntries: policy.maximumEntries,
          protectedKey: keyDigest)
        applyPendingMediaTouches()
        for row in plan.victims { modelContext.delete(row) }
        if let existingRow {
          existingRow.namespace = namespaceDigest
          existingRow.blob = contentHash
          existingRow.byteCount = Int64(data.count)
          existingRow.storedAt = now
          existingRow.expiresAt = expires
          existingRow.accessOrder = order
        } else {
          modelContext.insert(
            MediaCacheEntry(
              key: keyDigest, namespace: namespaceDigest,
              blob: contentHash, byteCount: Int64(data.count), storedAt: now, expiresAt: expires,
              accessOrder: order))
        }
        try configuration.beforeIndexCommit()
        return plan.removedBlobs
      }
      var candidates = removed
      if let oldBlob { candidates.append(oldBlob) }
      try removeUnreferenced(candidates, files: configuration.files)
      return MediaCachedBytes(data: data, expiresAt: expires)
    }
  }
  func removeMedia(_ key: MediaByteKey, owner: AccountRef?, configuration: MediaCacheConfiguration)
    async throws
  {
    try validateMedia(key.scope, owner: owner)
    let keyDigest = key.digest
    let namespaceDigest = key.namespaceDigest
    guard let initialRow = try mediaRow(keyDigest), initialRow.namespace == namespaceDigest else {
      return
    }
    let row: MediaCacheEntry
    if mediaBudget == nil {
      try await prepareMediaBudget(scope: key.scope, owner: owner, namespace: namespaceDigest)
      guard let refreshed = try mediaRow(keyDigest), refreshed.namespace == namespaceDigest else {
        return
      }
      row = refreshed
    } else {
      row = initialRow
    }
    let old = blob(row)
    try mediaTransaction {
      applyPendingMediaTouches()
      modelContext.delete(row)
      _ = try mediaBudget?.remove(old)
    }
    try removeUnreferenced([old], files: configuration.files)
  }
  func clearMedia(
    scope: MediaCacheScope, owner: AccountRef?, configuration: MediaCacheConfiguration
  ) async throws {
    try validateMedia(scope, owner: owner)
    let namespace = MediaByteKey(scope: scope, resource: "", variant: "").namespaceDigest
    let candidates = try configuration.files.removalCandidates { $0 == namespace }
    invalidateActiveMediaWrites { $0.namespace == namespace }
    let predicate = #Predicate<MediaCacheEntry> { $0.namespace == namespace }
    try batchDeleteMediaEntries(where: predicate)
    let retired = try configuration.files.stageRemoval(candidates)
    try await removeRetiredMediaDirectories(retired, files: configuration.files)
  }

  private static let budgetScanChunkSize = 256
  // Committing deletions is more expensive than visiting rows during a cold scan.
  private static let expirationBatchSize = 96

  private func mediaRowCount() throws -> Int {
    var descriptor = FetchDescriptor<MediaCacheEntry>()
    descriptor.includePendingChanges = false
    return try modelContext.fetchCount(descriptor)
  }

  private func conservativeExpirationCutoff(now: Date, retention: TimeInterval) -> Date? {
    let cutoff = now.addingTimeInterval(-retention)
    guard cutoff.timeIntervalSince1970.isFinite else { return nil }
    let adjusted = cutoff.timeIntervalSinceReferenceDate.nextUp.nextUp
    guard adjusted.isFinite else { return nil }
    return Date(timeIntervalSinceReferenceDate: adjusted)
  }

  private func hasInvalidMediaRows() throws -> Bool {
    var descriptor = FetchDescriptor<MediaCacheEntry>(
      predicate: #Predicate { $0.byteCount < 0 || $0.accessOrder <= 0 })
    descriptor.includePendingChanges = false
    return try modelContext.fetchCount(descriptor) > 0
  }

  private func hasExpiredOrInvalidMediaRows(policy: MediaCachePolicy, now: Date) throws -> Bool {
    guard let cutoff = conservativeExpirationCutoff(now: now, retention: policy.retention) else {
      return true
    }
    var descriptor = FetchDescriptor<MediaCacheEntry>(
      predicate: #Predicate {
        $0.storedAt <= cutoff || $0.byteCount < 0 || $0.accessOrder <= 0
      })
    descriptor.includePendingChanges = false
    return try modelContext.fetchCount(descriptor) > 0
  }

  private func shouldSkipCleanup(now: Date, policy: MediaCachePolicy, force: Bool) throws -> Bool {
    guard !force else { return false }
    let existingSequence: MediaCacheSequence?
    if let cached = pendingMediaSequence {
      existingSequence = cached
    } else {
      var descriptor = FetchDescriptor<MediaCacheSequence>()
      descriptor.fetchLimit = 1
      existingSequence = try modelContext.fetch(descriptor).first
    }
    guard let last = existingSequence?.lastCleanup, now >= last,
      now.timeIntervalSince(last) < policy.cleanupInterval
    else { return false }
    return true
  }

  private func scanMediaBudgetChunked(
    startEpoch: UInt64,
    stopWhenWarm: Bool,
    filter: MediaBudgetScanFilter?,
    estimatedCount: Int? = nil
  ) async throws -> ChunkedBudgetScanOutcome {
    try Task.checkCancellation()
    guard mediaIndexMutationEpoch == startEpoch else { return .invalidated }
    if stopWhenWarm, mediaBudget != nil { return .invalidated }
    let initialCount: Int
    if let estimatedCount {
      initialCount = estimatedCount
    } else {
      initialCount = try mediaRowCount()
    }
    if let filter, initialCount > filter.policy.maximumEntries {
      return .fallbackRequired
    }
    var index = MediaBudgetIndex()
    if initialCount == 0 {
      return .built(index, hasExpired: false)
    }
    if let filter {
      if filter.allowExpired {
        guard
          conservativeExpirationCutoff(now: filter.now, retention: filter.policy.retention) != nil
        else {
          return .fallbackRequired
        }
        if try hasInvalidMediaRows() {
          return .fallbackRequired
        }
      } else if try hasExpiredOrInvalidMediaRows(policy: filter.policy, now: filter.now) {
        return .fallbackRequired
      }
    }
    index.reserveCapacity(initialCount)
    var validNamespaces = Set<String>()
    var hasExpired = false
    var cursorOrder: Int64?
    var offsetAtCursorOrder = 0
    let sortBy: [SortDescriptor<MediaCacheEntry>] = [
      SortDescriptor(\.accessOrder), SortDescriptor(\.key),
    ]
    let chunkSize = Self.budgetScanChunkSize
    while true {
      try Task.checkCancellation()
      guard mediaIndexMutationEpoch == startEpoch else { return .invalidated }
      if stopWhenWarm, mediaBudget != nil { return .invalidated }
      var descriptor: FetchDescriptor<MediaCacheEntry>
      if let cursorOrder {
        descriptor = FetchDescriptor<MediaCacheEntry>(
          predicate: #Predicate { $0.accessOrder >= cursorOrder },
          sortBy: sortBy)
        descriptor.fetchOffset = offsetAtCursorOrder
      } else {
        descriptor = FetchDescriptor<MediaCacheEntry>(sortBy: sortBy)
      }
      descriptor.fetchLimit = chunkSize
      descriptor.includePendingChanges = false
      let rows = try modelContext.fetch(descriptor)
      if rows.isEmpty { break }
      for row in rows {
        let entry: ValidatedMediaEntry
        do {
          entry = try validatedMediaEntry(row, validNamespaces: &validNamespaces, budget: index)
          try index.insert(entry.blob, bytes: entry.byteCount)
        } catch {
          // Maintenance can repair damaged rows. A writer must reject a damaged index.
          guard filter != nil else { throw error }
          return .fallbackRequired
        }
        if let filter {
          if filter.now.timeIntervalSince(entry.storedAt) > filter.policy.retention {
            guard filter.allowExpired else { return .fallbackRequired }
            hasExpired = true
          }
          if index.bytes > Int64(filter.policy.byteCapacity)
            || index.count > filter.policy.maximumEntries
          {
            return .fallbackRequired
          }
        }
        if cursorOrder == entry.accessOrder {
          offsetAtCursorOrder += 1
        } else {
          cursorOrder = entry.accessOrder
          offsetAtCursorOrder = 1
        }
      }
      if rows.count < chunkSize { break }
      await mediaWork.beforeMediaBudgetScanYield?()
      await Task.yield()
    }
    try Task.checkCancellation()
    guard mediaIndexMutationEpoch == startEpoch else { return .invalidated }
    if stopWhenWarm, mediaBudget != nil { return .invalidated }
    guard try mediaRowCount() == index.count else { return .fallbackRequired }
    return .built(index, hasExpired: hasExpired)
  }

  /// Only the cursor and the identities of deleted blobs cross suspension points. All model
  /// objects stay in the transaction that fetched them, so later writes can safely reuse a key.
  private struct ExpirationCursor {
    var order: Int64?
    var retainedAtOrder = 0
    var epoch: UInt64
  }

  private func removeExpiredBatch(
    cutoff: Date, now: Date, policy: MediaCachePolicy, cursor: inout ExpirationCursor
  ) throws -> (removed: Int, unreferenced: [Blob], hasMore: Bool)? {
    guard let count = mediaBudget?.count,
      !overMediaBudget(policy.byteCapacity, policy.maximumEntries),
      try mediaRowCount() == count
    else { return nil }
    // Dates within the rounding margin must stay at the cutoff. A writer or a touch flush
    // may have changed their ordering between batches, so rescan ties in that case.
    if cursor.epoch != mediaIndexMutationEpoch { cursor.retainedAtOrder = 0 }
    let sortBy: [SortDescriptor<MediaCacheEntry>] = [
      SortDescriptor(\.accessOrder), SortDescriptor(\.key),
    ]
    var descriptor: FetchDescriptor<MediaCacheEntry>
    if let order = cursor.order {
      descriptor = FetchDescriptor(
        predicate: #Predicate { $0.storedAt <= cutoff && $0.accessOrder >= order },
        sortBy: sortBy)
      descriptor.fetchOffset = cursor.retainedAtOrder
    } else {
      descriptor = FetchDescriptor(predicate: #Predicate { $0.storedAt <= cutoff }, sortBy: sortBy)
    }
    let limit = Self.expirationBatchSize
    descriptor.fetchLimit = limit + 1
    descriptor.includePendingChanges = false
    let rows = try modelContext.fetch(descriptor)
    let hasMore = rows.count > limit
    var expired: [(row: MediaCacheEntry, blob: Blob)] = []
    expired.reserveCapacity(min(rows.count, limit))
    for row in rows.prefix(limit) {
      guard let entry = try? validatedMediaEntry(row) else {
        invalidateMediaBudget()
        return nil
      }
      if cursor.order != entry.accessOrder {
        cursor.order = entry.accessOrder
        cursor.retainedAtOrder = 0
      }
      if now.timeIntervalSince(entry.storedAt) > policy.retention {
        expired.append((row, entry.blob))
      } else {
        cursor.retainedAtOrder += 1
      }
    }

    let removed = expired.count
    if removed == 0 && hasMore { return (0, [], true) }
    let unreferenced: [Blob]
    do {
      unreferenced = try mediaTransaction {
        applyPendingMediaTouches()
        let sequence = try mediaSequence()
        var unreferenced: [Blob] = []
        for (row, blob) in expired {
          modelContext.delete(row)
          if try mediaBudget?.remove(blob) == true { unreferenced.append(blob) }
        }
        if !hasMore { sequence.lastCleanup = now }
        try mediaWork.beforeMediaCleanupCommit?()
        return unreferenced
      }
    } catch MediaCacheError.corruptIndex {
      return nil
    }
    cursor.epoch = mediaIndexMutationEpoch
    return (removed, unreferenced, hasMore)
  }

  private func cleanupExpiredWarmChunked(
    cutoff: Date, configuration: MediaCacheConfiguration, now: Date
  ) async throws -> WarmExpiredCleanupOutcome {
    let policy = configuration.policy
    var cursor = ExpirationCursor(epoch: mediaIndexMutationEpoch)
    var total = 0
    while true {
      try Task.checkCancellation()
      if try shouldSkipCleanup(now: now, policy: policy, force: false) {
        return .completed(
          MediaCacheCleanup(
            removedEntries: total, removedOrphans: 0,
            indexedBytes: total == 0 ? nil : mediaBudget.map { Int($0.bytes) },
            skipped: total == 0))
      }
      guard
        let batch = try removeExpiredBatch(
          cutoff: cutoff, now: now, policy: policy, cursor: &cursor)
      else { return .fallbackRequired(removedEntries: total) }
      total += batch.removed
      let bytes = mediaBudget.map { Int($0.bytes) }
      try await removeUnreferencedChunked(batch.unreferenced, files: configuration.files)
      if !batch.hasMore {
        return .completed(
          try await cleanupResult(
            removed: total, bytes: bytes, configuration: configuration, now: now))
      }
      await mediaWork.beforeMediaCleanupYield?()
      await Task.yield()
    }
  }

  private func sweepMediaOrphans(
    configuration: MediaCacheConfiguration, now: Date
  ) async throws -> Int {
    try Task.checkCancellation()
    let startInvalidationEpoch = mediaBudgetInvalidationEpoch
    guard let snapshot = mediaBudget else { return 0 }
    let grace = configuration.policy.orphanGrace
    let scan = try await configuration.files.findSweepWork(
      references: snapshot, now: now, grace: grace)
    await mediaWork.duringMediaSweepScan?()
    try Task.checkCancellation()
    guard !scan.candidates.isEmpty || !scan.retiredDirectories.isEmpty else { return 0 }
    let chunkSize = Self.fileRemovalChunkSize
    var removed = 0
    var offset = 0
    while offset < scan.candidates.count {
      try Task.checkCancellation()
      guard mediaBudgetInvalidationEpoch == startInvalidationEpoch,
        let latestBudget = mediaBudget
      else { return removed }
      let end = min(offset + chunkSize, scan.candidates.count)
      removed += try configuration.files.removeSweepCandidates(
        scan.candidates[offset..<end], references: latestBudget, now: now, grace: grace)
      offset = end
      if offset < scan.candidates.count {
        await mediaWork.beforeMediaCleanupYield?()
        await Task.yield()
      }
    }
    guard !scan.retiredDirectories.isEmpty else { return removed }
    try Task.checkCancellation()
    guard mediaBudgetInvalidationEpoch == startInvalidationEpoch, mediaBudget != nil else {
      return removed
    }
    return try await removed
      + removeRetiredMediaDirectories(
        scan.retiredDirectories, files: configuration.files)
  }

  private func cleanupResult(
    removed: Int, bytes: Int?, configuration: MediaCacheConfiguration, now: Date
  ) async throws -> MediaCacheCleanup {
    let orphans = try await sweepMediaOrphans(configuration: configuration, now: now)
    return MediaCacheCleanup(
      removedEntries: removed, removedOrphans: orphans, indexedBytes: bytes, skipped: false)
  }

  private enum CleanupPlan {
    case skip, audit, retainAll
    case expire(through: Date)
  }

  /// Return only the work that remains. In particular, release the scanned value before
  /// changing the installed budget so the first batch of deletions can mutate it in place.
  private func planCleanup(now: Date, policy: MediaCachePolicy, force: Bool) async throws
    -> CleanupPlan
  {
    if try shouldSkipCleanup(now: now, policy: policy, force: force) { return .skip }
    if force || mediaBudget == nil {
      let outcome = try await scanMediaBudgetChunked(
        startEpoch: mediaIndexMutationEpoch, stopWhenWarm: !force,
        filter: MediaBudgetScanFilter(policy: policy, now: now, allowExpired: !force))
      if try shouldSkipCleanup(now: now, policy: policy, force: force) { return .skip }
      switch outcome {
      case .built(let scanned, let hasExpired):
        mediaBudget = scanned
        fullMediaScans += 1
        cancelInFlightMediaBudgetBuild()
        if !hasExpired { return .retainAll }
        guard let cutoff = conservativeExpirationCutoff(now: now, retention: policy.retention)
        else { return .audit }
        return .expire(through: cutoff)
      case .invalidated, .fallbackRequired:
        // A writer may have finished its own admission scan while this scan yielded.
        if force { return .audit }
      }
    }
    guard let budget = mediaBudget, budget.bytes <= Int64(policy.byteCapacity),
      budget.count <= policy.maximumEntries,
      let cutoff = conservativeExpirationCutoff(now: now, retention: policy.retention),
      try mediaRowCount() == budget.count
    else { return .audit }
    if try budget.count == 0 || !hasExpiredOrInvalidMediaRows(policy: policy, now: now) {
      return .retainAll
    }
    return try hasInvalidMediaRows() ? .audit : .expire(through: cutoff)
  }

  func cleanupMedia(configuration: MediaCacheConfiguration, now: Date, force: Bool) async throws
    -> MediaCacheCleanup
  {
    try Task.checkCancellation()
    guard now.timeIntervalSince1970.isFinite else { throw MediaCacheError.invalidPolicy }
    let policy = configuration.policy
    let removedBeforeFallback: Int
    switch try await planCleanup(now: now, policy: policy, force: force) {
    case .skip:
      return MediaCacheCleanup(
        removedEntries: 0, removedOrphans: 0, indexedBytes: nil, skipped: true)
    case .retainAll:
      try mediaTransaction {
        applyPendingMediaTouches()
        try mediaSequence().lastCleanup = now
      }
      return try await cleanupResult(
        removed: 0, bytes: mediaBudget.map { Int($0.bytes) }, configuration: configuration, now: now
      )
    case .expire(let cutoff):
      switch try await cleanupExpiredWarmChunked(
        cutoff: cutoff, configuration: configuration, now: now)
      {
      case .completed(let result): return result
      case .fallbackRequired(let removed): removedBeforeFallback = removed
      }
    case .audit:
      removedBeforeFallback = 0
    }

    // A forced prune or a corrupt or over-capacity index needs one atomic audit.
    try flushMediaAccesses()
    var scanned = 0
    let removed: [Blob] = try mediaTransaction {
      let sequence = try mediaSequence()
      var deleted: [Blob] = []
      var index = MediaBudgetIndex()
      var validNamespaces = Set<String>()
      var survivors: [(row: MediaCacheEntry, blob: Blob)] = []
      let rows = try mediaRows()
      index.reserveCapacity(rows.count)
      for row in rows {
        scanned += 1
        if let entry = try? validatedMediaEntry(
          row, validNamespaces: &validNamespaces, budget: index)
        {
          if now.timeIntervalSince(entry.storedAt) > policy.retention {
            deleted.append(entry.blob)
            modelContext.delete(row)
          } else {
            try index.insert(entry.blob, bytes: entry.byteCount)
            survivors.append((row: row, blob: entry.blob))
          }
        } else {
          modelContext.delete(row)
        }
      }
      mediaBudget = index
      let pruned = try pruneSurvivors(
        survivors, capacity: policy.byteCapacity, maximumEntries: policy.maximumEntries)
      sequence.lastCleanup = now
      return deleted + pruned
    }
    let kept = mediaBudget ?? MediaBudgetIndex()
    let removedEntries = removedBeforeFallback + (scanned - kept.count)
    let indexedBytes = Int(kept.bytes)
    try await removeUnreferencedChunked(removed, files: configuration.files)
    return try await cleanupResult(
      removed: removedEntries, bytes: indexedBytes, configuration: configuration, now: now)
  }
}

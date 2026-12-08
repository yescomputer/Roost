import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import Synchronization

/// Owns the per-account confirmed-facts overlay (`confirmations.overlay`) and append-only journal
/// (`confirmations.journal`) inside the timeline cache directory. Preserves symlink rejection and
/// backup exclusion on the shared cache root.
///
/// The overlay base is rewritten only when a field stored on disk changed (`dirtyOverlays`), and
/// it is flushed only when it consumes a journal or retains facts whose journal append failed.
/// A base written without a flush is synchronized before the next journal append. Journal
/// appends flush after the partition publish lock is released.
struct ConfirmedFactsStore {
  private struct Header: Decodable { let formatVersion: Int }
  private struct FileStamp: Equatable {
    let dev: dev_t
    let ino: ino_t
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
  }
  private struct DiskStamps: Equatable {
    let overlay: FileStamp?
    let journal: FileStamp?
  }
  static let maximumOverlayBytes = 8 * 1_024 * 1_024

  private let directory: URL
  private let writer: AtomicCacheFile
  private let diagnostics: Diagnostics
  private let credentialAuthority: CredentialRevisionAuthority?
  private let names: TimelineCacheNames

  private var persistedBases: Set<AccountID> = []
  private var overlays: [AccountID: TimelineCacheOverlay] = [:]
  private var pendingJournalBytes: [AccountID: Data] = [:]
  private var requiredOverlayWrites: Set<AccountID> = []
  /// Overlays whose stored fields changed since the base was last written or read.
  private var dirtyOverlays: Set<AccountID> = []
  private var disposableOverlayWrites: Set<AccountID> = []
  private var observedDiskStamps: [AccountID: DiskStamps] = [:]

  private static func fileStamp(_ url: URL) -> FileStamp? {
    var info = stat()
    guard unsafe lstat(url.path, &info) == 0 else { return nil }
    guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
    return FileStamp(
      dev: info.st_dev, ino: info.st_ino, size: info.st_size,
      mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec)
  }

  private func currentDiskStamps(for account: AccountID) throws -> DiskStamps {
    let file = try overlayLocation(account)
    let journal = try journalLocation(account)
    return DiskStamps(overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
  }

  init(
    directory: URL, writer: AtomicCacheFile, diagnostics: Diagnostics,
    credentialAuthority: CredentialRevisionAuthority? = nil,
    names: TimelineCacheNames = TimelineCacheNames()
  ) {
    self.directory = directory
    self.writer = writer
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

  mutating func observe(_ archive: TimelineArchive, account: AccountID) {
    if overlays[account, default: TimelineCacheOverlay(account: account)].observe(archive) {
      dirtyOverlays.insert(account)
    }
  }

  func apply(
    _ archive: TimelineArchive, account: AccountID, pageRevision: UInt64,
    includingConfirmedFacts: Bool = false
  ) throws -> TimelineArchive? {
    try overlays[account]?.apply(
      archive, pageRevision: pageRevision, includingConfirmedFacts: includingConfirmedFacts)
  }

  /// Replaces the in-memory overlay with one read from disk, keeping memory-only observations.
  private mutating func install(_ overlay: TimelineCacheOverlay, for account: AccountID) {
    var value = overlay
    if let previous = overlays[account] { value.carryObservations(from: previous) }
    overlays[account] = value
    dirtyOverlays.remove(account)
  }

  private mutating func syncFromDiskIfChanged(owner: AccountRef) throws {
    guard overlays[owner.id] != nil,
      pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
    else { return }
    let currentStamps = try currentDiskStamps(for: owner.id)
    guard observedDiskStamps[owner.id] != currentStamps else { return }
    // Adopt externally updated disk state whenever it decodes cleanly; corrupt or padded journals
    // keep the valid in-memory overlay on the bounded compaction path.
    if let reloaded = try? readOverlayFromDisk(owner: owner) {
      if let existing = overlays[owner.id], reloaded.revision < existing.revision {
        return
      }
      install(reloaded, for: owner.id)
      persistedBases.insert(owner.id)
      observedDiskStamps[owner.id] = currentStamps
    } else if currentStamps.overlay == nil && currentStamps.journal == nil {
      install(TimelineCacheOverlay(account: owner.id), for: owner.id)
      persistedBases.remove(owner.id)
      observedDiskStamps[owner.id] = currentStamps
    }
  }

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
      if let authority = credentialAuthority {
        let current =
          if let credentialRevision {
            authority.isCurrent(account: owner, revision: credentialRevision)
          } else {
            authority.isSessionCurrent(account: owner)
          }
        guard current else { throw TimelineCacheError.superseded }
      }
      try ensureOverlay(owner: owner, credentialRevision: credentialRevision)
      let previousOverlay = overlays[owner.id]
      let previousPending = pendingJournalBytes[owner.id]
      let previousRequired = requiredOverlayWrites.contains(owner.id)
      let previousStamps = observedDiskStamps[owner.id]

      do {
        if disposableOverlayWrites.contains(owner.id) {
          do {
            let base = try overlayLocation(owner.id)
            try rejectSymlink(base)
            guard try base.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
              throw TimelineCacheError.unsafePath
            }
            try writer.synchronizeExisting(base)
            disposableOverlayWrites.remove(owner.id)
          } catch {
            // Retain the confirmed fact in memory with `requiredOverlayWrites` so a subsequent
            // durable save commits it without losing the confirmation (`TimelineFileWorkloadTests`).
            if var old = overlays[owner.id], old.revision < UInt64.max {
              let change = makeChange(old)
              onMutated()
              change.apply(to: &old)
              old.revision += 1
              overlays[owner.id] = old
            }
            requiredOverlayWrites.insert(owner.id)
            throw error
          }
        }

        // Fast path: when there is no prior accumulated failed-compaction state, assign the
        // monotonic revision and append the journal frame atomically INSIDE the per-partition
        // publish lock so concurrent instances sharing one root never allocate duplicate revisions.
        let overlayFile = try overlayLocation(owner.id)
        let journalFile = try journalLocation(owner.id)
        let hadAccumulatedState =
          requiredOverlayWrites.contains(owner.id)
          || pendingJournalBytes[owner.id]?.isEmpty == false

        if !hadAccumulatedState {
          for _ in 0..<8 {
            try Task.checkCancellation()
            var appendedOverlay: TimelineCacheOverlay?
            var appendedStamps: DiskStamps?
            var appendedFromDisk = false
            var appendedHandle: FileHandle?
            var failedAppendState: (overlay: TimelineCacheOverlay, frame: Data)?
            var needsCompaction = false
            var compactionBaseOverlay: TimelineCacheOverlay?
            var compactionExpectedStamps: DiskStamps?

            try ensureSafeDirectory(journalFile.deletingLastPathComponent())
            try rejectSymlink(overlayFile)
            try rejectSymlink(journalFile)
            do {
              try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
                let liveStamps = DiskStamps(
                  overlay: Self.fileStamp(overlayFile), journal: Self.fileStamp(journalFile))
                var working: TimelineCacheOverlay
                var fromDisk = false
                if liveStamps != self.observedDiskStamps[owner.id] {
                  if let reloaded = try? self.readOverlayFromDisk(owner: owner) {
                    working = reloaded
                    fromDisk = true
                  } else if liveStamps.overlay == nil && liveStamps.journal == nil {
                    working = TimelineCacheOverlay(account: owner.id)
                    fromDisk = true
                  } else {
                    // Journal is unreadable/corrupt (e.g. padded 8 MiB journal) -> compact using
                    // our valid in-memory overlay anchored to `liveStamps`.
                    working = self.overlays[owner.id] ?? TimelineCacheOverlay(account: owner.id)
                    compactionBaseOverlay = working
                    compactionExpectedStamps = liveStamps
                    needsCompaction = true
                    return
                  }
                } else {
                  working = self.overlays[owner.id] ?? TimelineCacheOverlay(account: owner.id)
                }
                guard working.revision < UInt64.max else {
                  throw TimelineCacheError.oversized
                }
                let nextRevision = working.revision + 1
                let change = makeChange(working)
                let frame = try TimelineCacheOverlayJournalRecord(
                  account: owner.id, revision: nextRevision, change: change
                ).frame()
                guard frame.count <= Self.maximumOverlayBytes else {
                  throw TimelineCacheError.oversized
                }
                let journalSize = liveStamps.journal.map { Int($0.size) } ?? 0
                if liveStamps.overlay == nil
                  || journalSize > Self.maximumOverlayBytes - frame.count
                {
                  compactionBaseOverlay = working
                  compactionExpectedStamps = liveStamps
                  needsCompaction = true
                  return
                }
                try FileManager.default.createDirectory(
                  at: journalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                  appendedHandle = try TimelineCacheOverlayJournalRecord.append(
                    frame, to: journalFile, maximumBytes: Self.maximumOverlayBytes)
                } catch {
                  var retained = working
                  change.apply(to: &retained)
                  retained.revision = nextRevision
                  failedAppendState = (retained, frame)
                  throw error
                }
                change.apply(to: &working)
                working.revision = nextRevision
                appendedOverlay = working
                appendedFromDisk = fromDisk
                appendedStamps = DiskStamps(
                  overlay: Self.fileStamp(overlayFile), journal: Self.fileStamp(journalFile))
              }
            } catch TimelineCacheError.superseded {
              throw TimelineCacheError.superseded
            } catch {
              if let failed = failedAppendState {
                onMutated()
                overlays[owner.id] = failed.overlay
                pendingJournalBytes[owner.id, default: Data()].append(failed.frame)
              }
              throw error
            }

            if let committedOverlay = appendedOverlay, let committedStamps = appendedStamps {
              onMutated()
              if appendedFromDisk {
                install(committedOverlay, for: owner.id)
              } else {
                overlays[owner.id] = committedOverlay
              }
              observedDiskStamps[owner.id] = committedStamps
              persistedBases.insert(owner.id)
              if let appendedHandle {
                do {
                  try TimelineCacheOverlayJournalRecord.synchronize(appendedHandle)
                } catch {
                  // The frame may not be durable; the next save compacts the base with a flush.
                  requiredOverlayWrites.insert(owner.id)
                  throw error
                }
              }
              return
            }

            if needsCompaction, var baseOverlay = compactionBaseOverlay,
              let expectedStamps = compactionExpectedStamps
            {
              guard baseOverlay.revision < UInt64.max else { throw TimelineCacheError.oversized }
              let nextRevision = baseOverlay.revision + 1
              let change = makeChange(baseOverlay)
              let frame = try TimelineCacheOverlayJournalRecord(
                account: owner.id, revision: nextRevision, change: change
              ).frame()
              guard frame.count <= Self.maximumOverlayBytes else {
                throw TimelineCacheError.oversized
              }
              onMutated()
              change.apply(to: &baseOverlay)
              baseOverlay.revision = nextRevision
              // Stage & commit compacted overlay anchored to `expectedStamps`. If a real I/O error
              // occurs in `writer.write`, preserve `baseOverlay` + `requiredOverlayWrites` so
              // subsequent writes can compact without a revision gap (TimelineOverlayTests).
              overlays[owner.id] = baseOverlay
              observedDiskStamps[owner.id] = expectedStamps
              requiredOverlayWrites.insert(owner.id)
              let didPublish = try publishOverlayAnchored(
                owner: owner, overlay: baseOverlay, expectedStamps: expectedStamps,
                durable: true, credentialRevision: credentialRevision)
              if didPublish {
                return
              }
              // CAS conflict (another instance modified overlay/journal while we staged): restore
              // clean state and retry on the latest disk state!
              if let previousOverlay {
                overlays[owner.id] = previousOverlay
              } else {
                overlays.removeValue(forKey: owner.id)
              }
              requiredOverlayWrites.remove(owner.id)
              observedDiskStamps[owner.id] = nil
              continue
            }
          }
          // All 8 CAS compaction attempts raced with concurrent writers: never falsely report
          // success when the confirmed mutation was not persisted!
          if let previousOverlay {
            overlays[owner.id] = previousOverlay
          } else {
            overlays.removeValue(forKey: owner.id)
          }
          if !previousRequired { requiredOverlayWrites.remove(owner.id) }
          observedDiskStamps[owner.id] = previousStamps
          throw CocoaError(.fileWriteUnknown)
        }

        // Accumulated failed-append / failed-compaction retry path: apply the new fact on top of
        // the retained in-memory overlay and flush pending frames (or compact cleanly) without a
        // revision gap.
        guard let old = overlays[owner.id], old.revision < UInt64.max else {
          throw TimelineCacheError.oversized
        }
        let revision = old.revision + 1
        let change = makeChange(old)
        let frame = try TimelineCacheOverlayJournalRecord(
          account: owner.id, revision: revision, change: change
        ).frame()
        guard frame.count <= Self.maximumOverlayBytes else { throw TimelineCacheError.oversized }
        onMutated()
        change.apply(to: &overlays[owner.id, default: TimelineCacheOverlay(account: owner.id)])
        overlays[owner.id]?.revision = revision
        if !requiredOverlayWrites.contains(owner.id),
          frame.count <= Self.maximumOverlayBytes - (pendingJournalBytes[owner.id]?.count ?? 0)
        {
          pendingJournalBytes[owner.id, default: Data()].append(frame)
          try ensureSafeDirectory(journalFile.deletingLastPathComponent())
          try rejectSymlink(journalFile)
          let size = Self.fileStamp(journalFile).map { Int($0.size) } ?? 0
          let pending = pendingJournalBytes[owner.id] ?? Data()
          if size <= Self.maximumOverlayBytes - pending.count {
            var handle: FileHandle?
            try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
              handle = try TimelineCacheOverlayJournalRecord.append(
                pending, to: journalFile, maximumBytes: Self.maximumOverlayBytes)
            }
            if let handle { try TimelineCacheOverlayJournalRecord.synchronize(handle) }
            pendingJournalBytes.removeValue(forKey: owner.id)
            observedDiskStamps[owner.id] = DiskStamps(
              overlay: Self.fileStamp(overlayFile), journal: Self.fileStamp(journalFile))
            return
          }
        }
        requiredOverlayWrites.insert(owner.id)
        let expected = try observedDiskStamps[owner.id] ?? currentDiskStamps(for: owner.id)
        let didPublish = try publishOverlayAnchored(
          owner: owner, overlay: overlays[owner.id]!, expectedStamps: expected,
          durable: true, credentialRevision: credentialRevision)
        if !didPublish {
          throw CocoaError(.fileWriteUnknown)
        }
      } catch TimelineCacheError.superseded {
        // Restore pre-mutation in-memory overlay state if ownership was revoked mid-commit so
        // superseded writes never poison subsequent generations' overlays or pending journal bytes.
        if let previousOverlay {
          overlays[owner.id] = previousOverlay
        } else {
          overlays.removeValue(forKey: owner.id)
        }
        if let previousPending {
          pendingJournalBytes[owner.id] = previousPending
        } else {
          pendingJournalBytes.removeValue(forKey: owner.id)
        }
        if !previousRequired { requiredOverlayWrites.remove(owner.id) }
        observedDiskStamps[owner.id] = previousStamps
        throw TimelineCacheError.superseded
      }
    }
  }

  /// Loads the account's overlay (or refreshes it from disk when `pollDisk` is set) and, when
  /// `persistBase` is set, writes its first base. Returns `true` when the stored overlay or
  /// journal could not be decoded and the account's disposable partition was reset instead.
  @discardableResult
  mutating func ensureOverlay(
    owner: AccountRef, persistBase: Bool = true, credentialRevision: UInt64? = nil,
    pollDisk: Bool = true
  ) throws -> Bool {
    var reset = false
    if overlays[owner.id] != nil {
      if pollDisk { try syncFromDiskIfChanged(owner: owner) }
    } else {
      do {
        try loadOverlay(owner: owner)
      } catch  where Self.isCorruption(error) {
        diagnostics.record(
          .cacheReadFailed, cause: classifyPersistenceFailure(error), stage: .cacheOverlay)
        try resetPartition(owner: owner, credentialRevision: credentialRevision)
        reset = true
      }
    }
    guard persistBase, !persistedBases.contains(owner.id) else { return reset }
    try persistOverlay(owner: owner, credentialRevision: credentialRevision)
    let baseFile = try overlayLocation(owner.id)
    if FileManager.default.fileExists(atPath: baseFile.path) {
      persistedBases.insert(owner.id)
    }
    return reset
  }

  /// Decoding and validation failures of the disposable overlay or journal. Storage and
  /// permission errors are not corruption and keep failing closed.
  static func isCorruption(_ error: any Error) -> Bool {
    switch error {
    case is DecodingError: true
    case let error as TimelineCacheError: error == .wrongOwner || error == .oversized
    case let error as CocoaError: error.code == .fileReadCorruptFile
    default: false
    }
  }

  /// Deletes the account's whole cache partition (pages, viewports, overlay and journal) under
  /// its publish lock, so a damaged overlay cannot expose pages it no longer describes.
  private mutating func resetPartition(owner: AccountRef, credentialRevision: UInt64?) throws {
    let partition = directory.appendingPathComponent(
      try names.account(owner.id), isDirectory: true)
    try rejectSymlink(directory)
    try rejectSymlink(partition)
    try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
      if FileManager.default.fileExists(atPath: partition.path) {
        try FileManager.default.removeItem(at: partition)
      }
    }
    clear(account: owner.id)
    overlays[owner.id] = TimelineCacheOverlay(account: owner.id)
    observedDiskStamps[owner.id] = DiskStamps(overlay: nil, journal: nil)
  }

  private static func encoded(_ overlay: TimelineCacheOverlay) throws -> Data {
    try overlay.validate()
    let data = try JSONEncoder().encode(overlay)
    guard data.count <= maximumOverlayBytes else { throw TimelineCacheError.oversized }
    return data
  }

  private mutating func publishOverlayAnchored(
    owner: AccountRef, overlay: TimelineCacheOverlay, data: Data? = nil,
    expectedStamps: DiskStamps, durable: Bool, credentialRevision: UInt64?
  ) throws -> Bool {
    let data = try data ?? Self.encoded(overlay)
    let file = try overlayLocation(owner.id)
    try ensureSafeDirectory(file.deletingLastPathComponent())
    try rejectSymlink(file)
    let journal = try journalLocation(owner.id)
    try rejectSymlink(journal)
    let hasJournal = expectedStamps.journal != nil
    // A flush is needed only when this base replaces a journal or carries facts whose journal
    // append failed; otherwise the base is a disposable rewrite synchronized before the next
    // journal append.
    let needsDurability =
      durable || hasJournal
      || pendingJournalBytes[owner.id]?.isEmpty == false || requiredOverlayWrites.contains(owner.id)
    let authority = credentialAuthority
    let cacheDirectory = directory
    let partitionDigest = try names.account(owner.id)
    let published = Mutex(false)
    try writer.write(
      data, to: file, durable: needsDurability, stagingDirectory: cacheDirectory,
      publishGate: { publish in
        try Self.authorizePublish(
          authority: authority, directory: cacheDirectory, partitionDigest: partitionDigest,
          owner: owner, credentialRevision: credentialRevision
        ) {
          // Verify BOTH `confirmations.overlay` AND `confirmations.journal` still match the exact
          // `expectedStamps` from which `overlay` was derived, then atomically replace the overlay
          // and unlink the consumed journal inside the same per-partition publish lock.
          let liveStamps = DiskStamps(
            overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
          guard liveStamps == expectedStamps else { return }
          try publish()
          if hasJournal {
            guard try journal.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
            else {
              throw TimelineCacheError.unsafePath
            }
            try FileManager.default.removeItem(at: journal)
          }
          published.withLock { $0 = true }
        }
      })
    if published.withLock({ $0 }) {
      pendingJournalBytes.removeValue(forKey: owner.id)
      requiredOverlayWrites.remove(owner.id)
      dirtyOverlays.remove(owner.id)
      persistedBases.insert(owner.id)
      observedDiskStamps[owner.id] = DiskStamps(
        overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
      if needsDurability {
        disposableOverlayWrites.remove(owner.id)
      } else {
        disposableOverlayWrites.insert(owner.id)
      }
      return true
    }
    return false
  }

  mutating func persistOverlay(
    owner: AccountRef, durable: Bool = true, credentialRevision: UInt64? = nil
  ) throws {
    // Sync from disk FIRST so `overlays[owner.id]` always incorporates any confirmations appended
    // by another cache instance BEFORE `persistOverlay` was even called (Race A).
    try syncFromDiskIfChanged(owner: owner)
    guard let overlay = overlays[owner.id] else { throw TimelineCacheError.wrongOwner }
    let expectedStamps = try observedDiskStamps[owner.id] ?? currentDiskStamps(for: owner.id)
    let file = try overlayLocation(owner.id)
    let journal = try journalLocation(owner.id)
    let liveStamps = DiskStamps(overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
    guard liveStamps == expectedStamps else {
      // Disk changed outside our known stamps; refresh from disk and leave newer files intact.
      if pendingJournalBytes[owner.id]?.isEmpty != false
        && !requiredOverlayWrites.contains(owner.id)
      {
        try reloadOverlay(owner: owner)
      }
      return
    }
    if !dirtyOverlays.contains(owner.id),
      expectedStamps.overlay != nil, expectedStamps.journal == nil,
      pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
        && (!durable || !disposableOverlayWrites.contains(owner.id))
    {
      return
    }
    let published = try publishOverlayAnchored(
      owner: owner, overlay: overlay, data: Self.encoded(overlay), expectedStamps: expectedStamps,
      durable: durable, credentialRevision: credentialRevision)
    if !published, pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
    {
      // Another cache instance appended a newer confirmation or compacted the overlay while we
      // were staging. Leave the newer disk state intact and refresh our in-memory overlay from it.
      try reloadOverlay(owner: owner)
    }
  }

  private mutating func reloadOverlay(owner: AccountRef) throws {
    let previous = overlays.removeValue(forKey: owner.id)
    dirtyOverlays.remove(owner.id)
    try loadOverlay(owner: owner)
    if let previous { overlays[owner.id]?.carryObservations(from: previous) }
  }

  private func authorizePublish(
    owner: AccountRef, credentialRevision: UInt64?, _ publish: () throws -> Void
  ) throws {
    try Self.authorizePublish(
      authority: credentialAuthority, directory: directory,
      partitionDigest: try names.account(owner.id), owner: owner,
      credentialRevision: credentialRevision, publish)
  }

  private static func authorizePublish(
    authority: CredentialRevisionAuthority?, directory: URL, partitionDigest: String,
    owner: AccountRef, credentialRevision: UInt64?, _ publish: () throws -> Void
  ) throws {
    guard let authority else {
      try TimelineFileCache.withLocalPartitionPublishLock(
        directory: directory, partitionDigest: partitionDigest, publish)
      return
    }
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
  }

  mutating func clear(account: AccountID) {
    persistedBases.remove(account)
    overlays.removeValue(forKey: account)
    pendingJournalBytes.removeValue(forKey: account)
    requiredOverlayWrites.remove(account)
    dirtyOverlays.remove(account)
    disposableOverlayWrites.remove(account)
    observedDiskStamps.removeValue(forKey: account)
  }

  mutating func retainAccounts(_ accounts: Set<AccountID>) {
    persistedBases.formIntersection(accounts)
    overlays = overlays.filter { accounts.contains($0.key) }
    pendingJournalBytes = pendingJournalBytes.filter { accounts.contains($0.key) }
    requiredOverlayWrites.formIntersection(accounts)
    dirtyOverlays.formIntersection(accounts)
    disposableOverlayWrites.formIntersection(accounts)
    observedDiskStamps = observedDiskStamps.filter { accounts.contains($0.key) }
  }

  func overlayBytes(in partition: URL) throws -> Int {
    var total = 0
    for name in ["confirmations.overlay", "confirmations.journal"] {
      let file = partition.appendingPathComponent(name)
      try rejectSymlink(file)
      if let stamp = Self.fileStamp(file), stamp.size > 0 {
        total += Int(stamp.size)
      }
    }
    return total
  }

  private func readOverlayFromDisk(owner: AccountRef) throws -> TimelineCacheOverlay? {
    let file = try overlayLocation(owner.id)
    try rejectSymlink(directory)
    try rejectSymlink(file.deletingLastPathComponent())
    try rejectSymlink(file)
    let journal = try journalLocation(owner.id)
    try rejectSymlink(journal)
    guard FileManager.default.fileExists(atPath: file.path) else { return nil }
    let data = try boundedRead(file, maximumBytes: Self.maximumOverlayBytes)
    guard data.count <= Self.maximumOverlayBytes else { throw TimelineCacheError.oversized }
    var overlay = try JSONDecoder().decode(TimelineCacheOverlay.self, from: data)
    try overlay.validate()
    guard overlay.account == owner.id else { throw TimelineCacheError.wrongOwner }
    if FileManager.default.fileExists(atPath: journal.path) {
      let changes = try boundedRead(journal, maximumBytes: Self.maximumOverlayBytes)
      guard changes.count <= Self.maximumOverlayBytes else { throw TimelineCacheError.oversized }
      try TimelineCacheOverlayJournalRecord.replay(changes, into: &overlay)
    }
    return overlay
  }

  private mutating func loadOverlay(owner: AccountRef) throws {
    guard overlays[owner.id] == nil else { return }
    let file = try overlayLocation(owner.id)
    try rejectSymlink(directory)
    try rejectSymlink(file.deletingLastPathComponent())
    try rejectSymlink(file)
    let journal = try journalLocation(owner.id)
    try rejectSymlink(journal)
    guard FileManager.default.fileExists(atPath: file.path) else {
      guard !FileManager.default.fileExists(atPath: journal.path) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      overlays[owner.id] = TimelineCacheOverlay(account: owner.id)
      observedDiskStamps[owner.id] = DiskStamps(overlay: nil, journal: nil)
      return
    }
    let data = try boundedRead(file, maximumBytes: Self.maximumOverlayBytes)
    guard data.count <= Self.maximumOverlayBytes else { throw TimelineCacheError.oversized }
    if let header = try? JSONDecoder().decode(Header.self, from: data),
      header.formatVersion < TimelineCacheOverlay.currentFormat
    {
      if FileManager.default.fileExists(atPath: journal.path) {
        try FileManager.default.removeItem(at: journal)
      }
      try FileManager.default.removeItem(at: file)
      overlays[owner.id] = TimelineCacheOverlay(account: owner.id)
      return
    }
    var overlay = try JSONDecoder().decode(TimelineCacheOverlay.self, from: data)
    try overlay.validate()
    guard overlay.account == owner.id else { throw TimelineCacheError.wrongOwner }
    if !overlay.hasConfirmedFacts, !overlay.ownReposts.isEmpty {
      disposableOverlayWrites.insert(owner.id)
    }
    if FileManager.default.fileExists(atPath: journal.path) {
      let changes = try boundedRead(journal, maximumBytes: Self.maximumOverlayBytes)
      guard changes.count <= Self.maximumOverlayBytes else { throw TimelineCacheError.oversized }
      try TimelineCacheOverlayJournalRecord.replay(changes, into: &overlay)
    }
    overlays[owner.id] = overlay
    dirtyOverlays.remove(owner.id)
    persistedBases.insert(owner.id)
    observedDiskStamps[owner.id] = DiskStamps(
      overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
  }

  private func journalLocation(_ account: AccountID) throws -> URL {
    directory.appendingPathComponent(try names.account(account), isDirectory: true)
      .appendingPathComponent("confirmations.journal")
  }

  private func overlayLocation(_ account: AccountID) throws -> URL {
    directory.appendingPathComponent(try names.account(account), isDirectory: true)
      .appendingPathComponent("confirmations.overlay")
  }

  private func boundedRead(_ url: URL, maximumBytes: Int) throws -> Data {
    try TimelineCacheNames.boundedRead(url, maximumBytes: maximumBytes)
  }

  private func rejectSymlink(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
  }

  private func ensureSafeDirectory(_ url: URL) throws {
    try rejectSymlink(directory)
    try rejectSymlink(url)
    try names.createDirectory(url, root: directory)
  }
}

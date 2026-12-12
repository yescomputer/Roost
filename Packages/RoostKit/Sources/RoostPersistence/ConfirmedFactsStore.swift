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
/// Ordinary page writes (`persistOverlay(durable: false)`) defer folding a clean, trusted,
/// synchronized short journal over a large base until durable persistence/cleanup, dirty base
/// changes, or the journal threshold is reached. A base written without a flush is synchronized
/// before the next journal append. Journal appends flush after the partition publish lock is
/// released.
struct ConfirmedFactsStore {
  private struct Header: Decodable { let formatVersion: Int }
  struct FileStamp: Hashable, Sendable {
    let dev: dev_t
    let ino: ino_t
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int
  }
  struct DiskStamps: Hashable, Sendable {
    let overlay: FileStamp?
    let journal: FileStamp?
  }
  struct ColdOverlayLoadRequest: Sendable {
    let account: AccountID
    let directory: URL
    let file: URL
    let journal: URL
    let stamps: DiskStamps

    var liveStamps: DiskStamps {
      DiskStamps(
        overlay: ConfirmedFactsStore.fileStamp(file),
        journal: ConfirmedFactsStore.fileStamp(journal))
    }

    func matchesFiles() throws -> Bool {
      try ConfirmedFactsStore.rejectSymlink(directory)
      try ConfirmedFactsStore.rejectSymlink(file.deletingLastPathComponent())
      try ConfirmedFactsStore.rejectSymlink(file)
      try ConfirmedFactsStore.rejectSymlink(journal)
      let manager = FileManager.default
      return liveStamps == stamps
        && manager.fileExists(atPath: file.path) == (stamps.overlay != nil)
        && manager.fileExists(atPath: journal.path) == (stamps.journal != nil)
    }
  }
  enum PreparedColdOverlayLoad: Sendable {
    case decoded(DecodedOverlayFile)
    case corrupt(cause: FailureCategory)
    case changedDuringRead
  }
  enum ColdOverlayInstallResult: Sendable {
    case installed(reset: Bool)
    case alreadyLoaded
    case staleDisk
  }
  enum DecodedOverlayFile: Sendable {
    case absent
    case olderFormat
    case loaded(overlay: TimelineCacheOverlay, disposableBase: Bool, stamps: DiskStamps)
  }
  struct PreparedOverlayPersist: Sendable {
    let owner: AccountRef
    let overlay: TimelineCacheOverlay
    fileprivate let observedStamps: DiskStamps?
    fileprivate let expectedStamps: DiskStamps
    fileprivate let durable: Bool
    fileprivate let credentialRevision: UInt64?
  }
  static let maximumOverlayBytes = 8 * 1_024 * 1_024
  static let offActorLoadMinimumBytes = 16 * 1_024
  static let deferredCompactionMinimumBaseBytes = 128 * 1_024
  static let deferredCompactionMaximumJournalBytes = 64 * 1_024
  static let deferredCompactionBaseToJournalRatio = 4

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
      mtimeSec: info.st_mtimespec.tv_sec, mtimeNsec: info.st_mtimespec.tv_nsec,
      ctimeSec: info.st_ctimespec.tv_sec, ctimeNsec: info.st_ctimespec.tv_nsec)
  }

  func currentDiskStamps(for account: AccountID) throws -> DiskStamps {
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

  func diskVersion(for account: AccountID) -> some Equatable & Sendable {
    observedDiskStamps[account]
  }

  /// After a concurrent observation, only a relevant interaction or removal can change
  /// the result without changing the persisted overlay's disk identity.
  func needsObservationRetry(for archive: TimelineArchive) -> Bool {
    let account = archive.query.account
    guard !dirtyOverlays.contains(account), let overlay = overlays[account] else { return true }
    guard !overlay.interactions.isEmpty || !overlay.removals.isEmpty else { return false }
    return archive.posts.contains { projection in
      let id = projection.post.id
      return overlay.interactions[id] != nil || overlay.removals[id] != nil
    }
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

  private static func apply(
    _ change: TimelineCacheOverlayChange, revision: UInt64,
    to overlay: inout TimelineCacheOverlay
  ) {
    change.apply(to: &overlay)
    overlay.revision = revision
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

  /// Replaces the in-memory overlay with one read from disk, keeping memory-only observations.
  private mutating func install(_ overlay: TimelineCacheOverlay, for account: AccountID) {
    var value = overlay
    if let previous = overlays[account] { value.carryObservations(from: previous) }
    overlays[account] = value
    dirtyOverlays.remove(account)
  }

  @discardableResult
  private mutating func syncFromDiskIfChanged(owner: AccountRef) throws -> DiskStamps? {
    guard overlays[owner.id] != nil,
      pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
    else { return nil }
    let currentStamps = try currentDiskStamps(for: owner.id)
    guard observedDiskStamps[owner.id] != currentStamps else { return currentStamps }
    // Adopt externally updated disk state whenever it decodes cleanly; corrupt or padded journals
    // keep the valid in-memory overlay on the bounded compaction path.
    if let reloaded = try? readOverlayFromDisk(owner: owner) {
      if let existing = overlays[owner.id], reloaded.revision < existing.revision {
        return currentStamps
      }
      install(reloaded, for: owner.id)
      persistedBases.insert(owner.id)
      observedDiskStamps[owner.id] = currentStamps
    } else if currentStamps.overlay == nil && currentStamps.journal == nil {
      install(TimelineCacheOverlay(account: owner.id), for: owner.id)
      persistedBases.remove(owner.id)
      observedDiskStamps[owner.id] = currentStamps
    }
    return currentStamps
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
      try ensureAuthorized(owner: owner, credentialRevision: credentialRevision)
      try ensureOverlay(owner: owner, credentialRevision: credentialRevision)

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
          if (error as? TimelineCacheError) != .superseded {
            let pendingMutation: (change: TimelineCacheOverlayChange, revision: UInt64)? =
              overlays[owner.id].flatMap { current in
                guard current.revision < UInt64.max else { return nil }
                return (makeChange(current), current.revision + 1)
              }
            if let pendingMutation {
              onMutated()
              Self.apply(
                pendingMutation.change, revision: pendingMutation.revision,
                to: &overlays[owner.id, default: TimelineCacheOverlay(account: owner.id)])
            }
            requiredOverlayWrites.insert(owner.id)
          }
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
        // Captured lazily only if compaction runs, so the common loaded-and-unchanged journal
        // append never retains a second reference to `overlays[owner.id]` (preventing full
        // dictionary CoW and avoiding any copy while holding the partition publish lock).
        var compactionRollback: (overlay: TimelineCacheOverlay?, stamps: DiskStamps?)?
        do {
          for _ in 0..<8 {
            try Task.checkCancellation()
            var appended:
              (
                change: TimelineCacheOverlayChange, revision: UInt64,
                reloadedOverlay: TimelineCacheOverlay?, stamps: DiskStamps
              )?
            var appendedHandle: FileHandle?
            var failedAppend:
              (
                change: TimelineCacheOverlayChange, revision: UInt64, frame: Data,
                reloadedOverlay: TimelineCacheOverlay?
              )?
            var compaction:
              (
                reloadedOverlay: TimelineCacheOverlay?, expectedStamps: DiskStamps,
                prepared: (change: TimelineCacheOverlayChange, revision: UInt64)?
              )?

            try ensureSafeDirectory(journalFile.deletingLastPathComponent())
            try rejectSymlink(overlayFile)
            try rejectSymlink(journalFile)
            do {
              try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
                let liveStamps = DiskStamps(
                  overlay: Self.fileStamp(overlayFile), journal: Self.fileStamp(journalFile))
                var reloadedOverlay: TimelineCacheOverlay?
                if liveStamps != self.observedDiskStamps[owner.id] {
                  if let reloaded = try? self.readOverlayFromDisk(owner: owner) {
                    reloadedOverlay = reloaded
                  } else if liveStamps.overlay == nil && liveStamps.journal == nil {
                    reloadedOverlay = TimelineCacheOverlay(account: owner.id)
                  } else {
                    // Journal is unreadable/corrupt (e.g. padded 8 MiB journal) -> compact using
                    // our valid in-memory overlay anchored to `liveStamps`.
                    compaction = (nil, liveStamps, nil)
                    return
                  }
                }
                let nextRevision: UInt64
                let change: TimelineCacheOverlayChange
                if let reloaded = reloadedOverlay {
                  guard reloaded.revision < UInt64.max else {
                    throw TimelineCacheError.oversized
                  }
                  nextRevision = reloaded.revision + 1
                  change = makeChange(reloaded)
                } else if let existing = self.overlays[owner.id] {
                  guard existing.revision < UInt64.max else {
                    throw TimelineCacheError.oversized
                  }
                  nextRevision = existing.revision + 1
                  change = makeChange(existing)
                } else {
                  let empty = TimelineCacheOverlay(account: owner.id)
                  nextRevision = 1
                  change = makeChange(empty)
                }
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
                  compaction = (reloadedOverlay, liveStamps, (change, nextRevision))
                  return
                }
                try FileManager.default.createDirectory(
                  at: journalFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                do {
                  appendedHandle = try TimelineCacheOverlayJournalRecord.append(
                    frame, to: journalFile, maximumBytes: Self.maximumOverlayBytes)
                } catch {
                  failedAppend = (change, nextRevision, frame, reloadedOverlay)
                  throw error
                }
                appended = (
                  change, nextRevision, reloadedOverlay,
                  DiskStamps(
                    overlay: Self.fileStamp(overlayFile), journal: Self.fileStamp(journalFile))
                )
              }
            } catch TimelineCacheError.superseded {
              throw TimelineCacheError.superseded
            } catch {
              if let failed = failedAppend {
                onMutated()
                if var reloaded = failed.reloadedOverlay {
                  Self.apply(failed.change, revision: failed.revision, to: &reloaded)
                  install(reloaded, for: owner.id)
                } else {
                  Self.apply(
                    failed.change, revision: failed.revision,
                    to: &overlays[owner.id, default: TimelineCacheOverlay(account: owner.id)])
                }
                pendingJournalBytes[owner.id, default: Data()].append(failed.frame)
              }
              throw error
            }

            if let appended {
              onMutated()
              if var reloaded = appended.reloadedOverlay {
                Self.apply(appended.change, revision: appended.revision, to: &reloaded)
                install(reloaded, for: owner.id)
              } else {
                Self.apply(
                  appended.change, revision: appended.revision,
                  to: &overlays[owner.id, default: TimelineCacheOverlay(account: owner.id)])
              }
              observedDiskStamps[owner.id] = appended.stamps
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

            if let compaction {
              if compactionRollback == nil {
                compactionRollback = (overlays[owner.id], observedDiskStamps[owner.id])
              }
              var baseOverlay: TimelineCacheOverlay
              if var reloaded = compaction.reloadedOverlay {
                if let existing = overlays[owner.id] {
                  reloaded.carryObservations(from: existing)
                }
                baseOverlay = reloaded
              } else {
                baseOverlay = overlays[owner.id] ?? TimelineCacheOverlay(account: owner.id)
              }
              let nextRevision: UInt64
              let change: TimelineCacheOverlayChange
              if let prepared = compaction.prepared {
                change = prepared.change
                nextRevision = prepared.revision
              } else {
                guard baseOverlay.revision < UInt64.max else { throw TimelineCacheError.oversized }
                nextRevision = baseOverlay.revision + 1
                change = makeChange(baseOverlay)
                let frame = try TimelineCacheOverlayJournalRecord(
                  account: owner.id, revision: nextRevision, change: change
                ).frame()
                guard frame.count <= Self.maximumOverlayBytes else {
                  throw TimelineCacheError.oversized
                }
              }
              onMutated()
              Self.apply(change, revision: nextRevision, to: &baseOverlay)
              // Stage & commit compacted overlay anchored to `expectedStamps`. If a real I/O error
              // occurs in `writer.write`, preserve `baseOverlay` + `requiredOverlayWrites` so
              // subsequent writes can compact without a revision gap (TimelineOverlayTests).
              overlays[owner.id] = baseOverlay
              observedDiskStamps[owner.id] = compaction.expectedStamps
              requiredOverlayWrites.insert(owner.id)
              let didPublish = try publishOverlayAnchored(
                owner: owner, overlay: baseOverlay, expectedStamps: compaction.expectedStamps,
                durable: true, credentialRevision: credentialRevision)
              if didPublish {
                return
              }
              // CAS conflict (another instance modified overlay/journal while we staged): restore
              // clean state and retry on the latest disk state!
              if let previousOverlay = compactionRollback?.overlay {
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
          if let compactionRollback {
            if let previousOverlay = compactionRollback.overlay {
              overlays[owner.id] = previousOverlay
            } else {
              overlays.removeValue(forKey: owner.id)
            }
            requiredOverlayWrites.remove(owner.id)
            observedDiskStamps[owner.id] = compactionRollback.stamps
          }
          throw CocoaError(.fileWriteUnknown)
        } catch TimelineCacheError.superseded {
          if let compactionRollback {
            if let previousOverlay = compactionRollback.overlay {
              overlays[owner.id] = previousOverlay
            } else {
              overlays.removeValue(forKey: owner.id)
            }
            requiredOverlayWrites.remove(owner.id)
            observedDiskStamps[owner.id] = compactionRollback.stamps
          }
          throw TimelineCacheError.superseded
        }
      }

      // Accumulated failed-append / failed-compaction retry path: apply the new fact on top of
      // the retained in-memory overlay and flush pending frames (or compact cleanly) without a
      // revision gap.
      let previousOverlay = overlays[owner.id]
      let previousPending = pendingJournalBytes[owner.id]
      let previousRequired = requiredOverlayWrites.contains(owner.id)
      let previousStamps = observedDiskStamps[owner.id]
      do {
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
        Self.apply(
          change, revision: revision,
          to: &overlays[owner.id, default: TimelineCacheOverlay(account: owner.id)])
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
            if let handle {
              do {
                try TimelineCacheOverlayJournalRecord.synchronize(handle)
              } catch {
                requiredOverlayWrites.insert(owner.id)
                throw error
              }
            }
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

  static func encodeOverlay(_ overlay: TimelineCacheOverlay) throws -> Data {
    try overlay.validate()
    let data = try JSONEncoder().encode(overlay)
    guard data.count <= maximumOverlayBytes else { throw TimelineCacheError.oversized }
    return data
  }

  private mutating func publishOverlayAnchored(
    owner: AccountRef, overlay: TimelineCacheOverlay, data: Data? = nil,
    expectedStamps: DiskStamps, durable: Bool, credentialRevision: UInt64?
  ) throws -> Bool {
    let data = try data ?? Self.encodeOverlay(overlay)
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

  private func canDeferJournalCompaction(
    owner: AccountRef, overlay: TimelineCacheOverlay, observedStamps: DiskStamps?,
    file: URL, journal: URL, durable: Bool
  ) throws -> Bool {
    guard !durable,
      persistedBases.contains(owner.id),
      !dirtyOverlays.contains(owner.id),
      pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id),
      !disposableOverlayWrites.contains(owner.id),
      overlay.revision > 0,
      let observedStamps,
      let overlayStamp = observedStamps.overlay,
      let journalStamp = observedStamps.journal
    else {
      return false
    }
    let baseBytes = overlayStamp.size
    let journalBytes = journalStamp.size
    guard baseBytes >= Int64(Self.deferredCompactionMinimumBaseBytes),
      journalBytes > 0,
      journalBytes <= Int64(Self.deferredCompactionMaximumJournalBytes),
      journalBytes <= baseBytes / Int64(Self.deferredCompactionBaseToJournalRatio)
    else {
      return false
    }
    try rejectSymlink(directory)
    try rejectSymlink(file.deletingLastPathComponent())
    try rejectSymlink(file)
    try rejectSymlink(journal)
    return true
  }

  mutating func preparePersistOverlay(
    owner: AccountRef, durable: Bool = true, credentialRevision: UInt64? = nil
  ) throws -> PreparedOverlayPersist? {
    // Sync from disk FIRST so `overlays[owner.id]` always incorporates any confirmations appended
    // by another cache instance BEFORE `persistOverlay` was even called (Race A).
    let syncedStamps = try syncFromDiskIfChanged(owner: owner)
    guard let overlay = overlays[owner.id] else { throw TimelineCacheError.wrongOwner }
    let file = try overlayLocation(owner.id)
    let journal = try journalLocation(owner.id)
    let liveStamps =
      syncedStamps
      ?? DiskStamps(overlay: Self.fileStamp(file), journal: Self.fileStamp(journal))
    let expectedStamps = observedDiskStamps[owner.id] ?? liveStamps
    guard liveStamps == expectedStamps else {
      // Disk changed outside our known stamps; refresh from disk and leave newer files intact.
      if pendingJournalBytes[owner.id]?.isEmpty != false
        && !requiredOverlayWrites.contains(owner.id)
      {
        try reloadOverlay(owner: owner)
      }
      return nil
    }
    if !dirtyOverlays.contains(owner.id),
      expectedStamps.overlay != nil, expectedStamps.journal == nil,
      pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
        && (!durable || !disposableOverlayWrites.contains(owner.id))
    {
      return nil
    }
    if try canDeferJournalCompaction(
      owner: owner, overlay: overlay, observedStamps: observedDiskStamps[owner.id],
      file: file, journal: journal, durable: durable)
    {
      try ensureAuthorized(owner: owner, credentialRevision: credentialRevision)
      return nil
    }
    return PreparedOverlayPersist(
      owner: owner, overlay: overlay, observedStamps: observedDiskStamps[owner.id],
      expectedStamps: expectedStamps, durable: durable, credentialRevision: credentialRevision)
  }

  /// The caller guards local writes during off-actor encoding. A disk reload may also have
  /// replaced the overlay. The final cross-process comparison runs under the publish lock.
  @discardableResult
  mutating func commitPreparedOverlay(
    _ prepared: PreparedOverlayPersist, encodedData: Data
  ) throws -> Bool {
    let owner = prepared.owner
    guard overlays[owner.id]?.revision == prepared.overlay.revision,
      observedDiskStamps[owner.id] == prepared.observedStamps
    else { return false }
    let published = try publishOverlayAnchored(
      owner: owner, overlay: prepared.overlay, data: encodedData,
      expectedStamps: prepared.expectedStamps, durable: prepared.durable,
      credentialRevision: prepared.credentialRevision)
    if !published, pendingJournalBytes[owner.id]?.isEmpty != false,
      !requiredOverlayWrites.contains(owner.id)
    {
      try reloadOverlay(owner: owner)
      let stamps = observedDiskStamps[owner.id]
      if stamps?.overlay == nil && stamps?.journal == nil {
        // An external clear wins. A retry here would recreate the base.
        persistedBases.remove(owner.id)
        return true
      }
    }
    return published
  }

  mutating func persistOverlay(
    owner: AccountRef, durable: Bool = true, credentialRevision: UInt64? = nil
  ) throws {
    guard
      let prepared = try preparePersistOverlay(
        owner: owner, durable: durable, credentialRevision: credentialRevision)
    else { return }
    try commitPreparedOverlay(prepared, encodedData: Self.encodeOverlay(prepared.overlay))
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

  /// Inspects an unloaded account's overlay and journal on disk without reading their contents.
  /// Returns a bounded read-only request only when the account is not yet resident and the
  /// on-disk files reach `offActorLoadMinimumBytes` (or `forceOffActor` is set for tests).
  func coldOverlayLoadRequest(for account: AccountID, forceOffActor: Bool = false) throws
    -> ColdOverlayLoadRequest?
  {
    guard overlays[account] == nil else { return nil }
    let file = try overlayLocation(account)
    let journal = try journalLocation(account)
    try rejectSymlink(directory)
    try rejectSymlink(file.deletingLastPathComponent())
    try rejectSymlink(file)
    try rejectSymlink(journal)
    let manager = FileManager.default
    let overlayExists = manager.fileExists(atPath: file.path)
    let journalExists = manager.fileExists(atPath: journal.path)
    if !overlayExists && !journalExists { return nil }
    let overlayStamp = Self.fileStamp(file)
    let journalStamp = Self.fileStamp(journal)
    // Non-regular entries (e.g. a directory blocking a path) stay on the synchronous fail-closed
    // path instead of spawning a background task.
    if overlayExists && overlayStamp == nil { return nil }
    if journalExists && journalStamp == nil { return nil }
    let overlayBytes = max(0, overlayStamp?.size ?? 0)
    let journalBytes = max(0, journalStamp?.size ?? 0)
    let threshold = Int64(Self.offActorLoadMinimumBytes)
    let isLarge =
      overlayBytes >= threshold || journalBytes >= threshold
      || overlayBytes >= threshold - journalBytes
    guard forceOffActor || isLarge else { return nil }
    return ColdOverlayLoadRequest(
      account: account, directory: directory, file: file, journal: journal,
      stamps: DiskStamps(overlay: overlayStamp, journal: journalStamp))
  }

  /// Strictly read-only, bounded off-actor preparation for a cold account overlay and journal.
  /// Never touches disk state or captures the full multi-account `ConfirmedFactsStore`.
  @concurrent static func prepareColdOverlayLoad(
    _ request: ColdOverlayLoadRequest,
    afterLoad: (@Sendable () async -> Void)? = nil
  ) async throws -> PreparedColdOverlayLoad {
    try Task.checkCancellation()
    guard request.liveStamps == request.stamps else { return .changedDuringRead }
    let result: PreparedColdOverlayLoad
    do {
      let decoded = try decodeOverlayFromDisk(
        account: request.account, directory: request.directory,
        file: request.file, journal: request.journal, checkCancellation: true)
      try Task.checkCancellation()
      result = .decoded(decoded)
    } catch {
      try Task.checkCancellation()
      guard isCorruption(error) else { throw error }
      result = .corrupt(cause: classifyPersistenceFailure(error))
    }
    guard request.liveStamps == request.stamps else { return .changedDuringRead }
    await afterLoad?()
    return result
  }

  /// Installs a prepared cold-load result inside the actor only if no overlay was loaded/written
  /// concurrently and the live on-disk file identities still match `expectedStamps`. Any actual
  /// deletion of older overlays or corrupt partitions happens under the partition publish lock
  /// after re-verifying file identities.
  mutating func installPreparedColdOverlayLoad(
    _ prepared: PreparedColdOverlayLoad,
    request: ColdOverlayLoadRequest,
    owner: AccountRef,
    credentialRevision: UInt64? = nil
  ) throws -> ColdOverlayInstallResult {
    guard request.account == owner.id else { throw TimelineCacheError.wrongOwner }
    guard overlays[owner.id] == nil else { return .alreadyLoaded }
    guard try request.matchesFiles() else { return .staleDisk }
    let resetCause: FailureCategory?
    switch prepared {
    case .changedDuringRead:
      return .staleDisk
    case .decoded(.olderFormat):
      resetCause = nil
    case .corrupt(let cause):
      resetCause = cause
    case .decoded(let decoded):
      guard case .loaded(let overlay, let disposable, let stamps) = decoded,
        stamps == request.stamps
      else { return .staleDisk }
      acceptLoadedOverlay(overlay, disposable: disposable, stamps: stamps)
      return .installed(reset: false)
    }

    // Recheck under the same publish lock as other writers before destructive recovery.
    var discarded = false
    try authorizePublish(owner: owner, credentialRevision: credentialRevision) {
      guard try request.matchesFiles() else { return }
      let manager = FileManager.default
      if resetCause != nil {
        try manager.removeItem(at: request.file.deletingLastPathComponent())
      } else {
        try Self.discardFiles(file: request.file, journal: request.journal)
      }
      discarded = true
    }
    guard discarded else { return .staleDisk }
    if let resetCause {
      diagnostics.record(.cacheReadFailed, cause: resetCause, stage: .cacheOverlay)
      clear(account: owner.id)
    }
    installEmptyOverlay(for: owner.id)
    return .installed(reset: resetCause != nil)
  }

  /// Shared read-only parser used by both synchronous `loadOverlay`/`readOverlayFromDisk` and
  /// off-actor cold overlay preparation so there is only one set of decoding and validation rules.
  private static func decodeOverlayFromDisk(
    account: AccountID, directory: URL, file: URL, journal: URL, checkCancellation: Bool = false
  ) throws -> DecodedOverlayFile {
    if checkCancellation { try Task.checkCancellation() }
    try rejectSymlink(directory)
    try rejectSymlink(file.deletingLastPathComponent())
    try rejectSymlink(file)
    try rejectSymlink(journal)
    let manager = FileManager.default
    guard manager.fileExists(atPath: file.path) else {
      guard !manager.fileExists(atPath: journal.path) else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return .absent
    }
    let data = try TimelineCacheNames.boundedRead(file, maximumBytes: maximumOverlayBytes)
    guard data.count <= maximumOverlayBytes else { throw TimelineCacheError.oversized }
    if checkCancellation { try Task.checkCancellation() }
    // One decode on the normal path; only a failed decode reads the header to distinguish an
    // older format from a corrupt overlay.
    var overlay: TimelineCacheOverlay
    do {
      overlay = try JSONDecoder().decode(TimelineCacheOverlay.self, from: data)
    } catch {
      if let header = try? JSONDecoder().decode(Header.self, from: data),
        header.formatVersion < TimelineCacheOverlay.currentFormat
      {
        return .olderFormat
      }
      throw error
    }
    if overlay.formatVersion < TimelineCacheOverlay.currentFormat {
      return .olderFormat
    }
    try overlay.validate()
    guard overlay.account == account else { throw TimelineCacheError.wrongOwner }
    let disposableBase = !overlay.hasConfirmedFacts && !overlay.ownReposts.isEmpty
    if checkCancellation { try Task.checkCancellation() }
    if manager.fileExists(atPath: journal.path) {
      let changes = try TimelineCacheNames.boundedRead(journal, maximumBytes: maximumOverlayBytes)
      guard changes.count <= maximumOverlayBytes else { throw TimelineCacheError.oversized }
      if checkCancellation { try Task.checkCancellation() }
      try TimelineCacheOverlayJournalRecord.replay(changes, into: &overlay)
    }
    return .loaded(
      overlay: overlay, disposableBase: disposableBase,
      stamps: DiskStamps(overlay: fileStamp(file), journal: fileStamp(journal)))
  }

  private func readOverlayFromDisk(owner: AccountRef) throws -> TimelineCacheOverlay? {
    let file = try overlayLocation(owner.id)
    let journal = try journalLocation(owner.id)
    switch try Self.decodeOverlayFromDisk(
      account: owner.id, directory: directory, file: file, journal: journal)
    {
    case .loaded(let overlay, _, _):
      return overlay
    case .absent, .olderFormat:
      return nil
    }
  }

  private static func discardFiles(file: URL, journal: URL) throws {
    if FileManager.default.fileExists(atPath: journal.path) {
      try FileManager.default.removeItem(at: journal)
    }
    try FileManager.default.removeItem(at: file)
  }

  private mutating func installEmptyOverlay(for account: AccountID) {
    overlays[account] = TimelineCacheOverlay(account: account)
    observedDiskStamps[account] = DiskStamps(overlay: nil, journal: nil)
  }

  private mutating func acceptLoadedOverlay(
    _ overlay: TimelineCacheOverlay, disposable: Bool, stamps: DiskStamps
  ) {
    let account = overlay.account
    if disposable { disposableOverlayWrites.insert(account) }
    overlays[account] = overlay
    dirtyOverlays.remove(account)
    persistedBases.insert(account)
    observedDiskStamps[account] = stamps
  }

  private mutating func loadOverlay(owner: AccountRef) throws {
    guard overlays[owner.id] == nil else { return }
    let file = try overlayLocation(owner.id)
    let journal = try journalLocation(owner.id)
    switch try Self.decodeOverlayFromDisk(
      account: owner.id, directory: directory, file: file, journal: journal)
    {
    case .absent:
      installEmptyOverlay(for: owner.id)
    case .olderFormat:
      try Self.discardFiles(file: file, journal: journal)
      installEmptyOverlay(for: owner.id)
    case .loaded(let overlay, let disposableBase, let stamps):
      acceptLoadedOverlay(overlay, disposable: disposableBase, stamps: stamps)
    }
  }

  private func journalLocation(_ account: AccountID) throws -> URL {
    directory.appendingPathComponent(try names.account(account), isDirectory: true)
      .appendingPathComponent("confirmations.journal")
  }

  private func overlayLocation(_ account: AccountID) throws -> URL {
    directory.appendingPathComponent(try names.account(account), isDirectory: true)
      .appendingPathComponent("confirmations.overlay")
  }

  private static func rejectSymlink(_ url: URL) throws {
    if (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true {
      throw TimelineCacheError.unsafePath
    }
  }

  private func rejectSymlink(_ url: URL) throws {
    try Self.rejectSymlink(url)
  }

  private func ensureSafeDirectory(_ url: URL) throws {
    try rejectSymlink(directory)
    try rejectSymlink(url)
    try names.createDirectory(url, root: directory)
  }
}

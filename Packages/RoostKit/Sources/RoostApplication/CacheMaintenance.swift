public import Foundation
import RoostDiagnostics
public import RoostDomain
public import RoostIdentity
import RoostMedia
public import RoostPersistence
import RoostPlatform

/// Applies the product retention (D6) to what Roost keeps on the device: timeline snapshots and
/// media for 60 days within their size budgets, and reading history for 90 days.
/// Passes run at launch and when the app returns to the foreground, never on a timer, and each
/// cache skips a pass within a day of its last one. Removed accounts are cleaned elsewhere.
public actor CacheMaintenance {
  private let timelines: TimelineFileCache
  private let media: MediaDiskCache
  private let seen: SeenStore
  private let mediaLayouts: MediaLayoutLockStore?
  private let translations: PersistentTranslationCache?
  private let persistence: PersistenceActor?
  private let diagnostics = Diagnostics(category: .persistence)
  private var busy = false
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var lastHistoryPrune: Date?
  private static let persistentHistoryRetention: TimeInterval = 7 * 24 * 60 * 60
  private static let historyPruneInterval: TimeInterval = 24 * 60 * 60

  public init(
    timelines: TimelineFileCache, media: MediaDiskCache, seen: SeenStore,
    mediaLayouts: MediaLayoutLockStore? = nil,
    translations: PersistentTranslationCache? = nil,
    persistence: PersistenceActor? = nil
  ) {
    self.timelines = timelines
    self.media = media
    self.seen = seen
    self.mediaLayouts = mediaLayouts
    self.translations = translations
    self.persistence = persistence
  }

  /// Nil when another pass or a clear is still running.
  @discardableResult
  public func run(accounts: [AccountRef], now: Date = Date()) async -> CacheMaintenanceReport? {
    guard !busy else { return nil }
    busy = true
    defer { release() }
    var failures = 0
    var timelineFiles: Int?
    do {
      let result = try await timelines.cleanup(now: now)
      timelineFiles = result.skipped ? nil : result.removedFiles
    } catch { failures += 1 }
    var mediaEntries: Int?
    do {
      let result = try await media.cleanup()
      mediaEntries = result.skipped ? nil : result.removedEntries + result.removedOrphans
    } catch { failures += 1 }
    var seenOccurrences = 0
    for account in accounts {
      guard !Task.isCancelled else { break }
      do {
        seenOccurrences += try await seen.cleanup(owner: account, now: now).occurrences
      } catch { failures += 1 }
      do { try await seen.readingHistory.cleanup(owner: account, now: now) } catch { failures += 1 }
    }
    if let translations {
      await translations.cleanup(now: now)
    }
    if let persistence,
      lastHistoryPrune.map({ now.timeIntervalSince($0) >= Self.historyPruneInterval }) ?? true
    {
      do {
        try await persistence.prunePersistentHistory(
          olderThan: now.addingTimeInterval(-Self.persistentHistoryRetention))
        lastHistoryPrune = now
      } catch { failures += 1 }
    }
    diagnostics.record(failures == 0 ? .cacheCleaned : .cacheCleanupFailed)
    return CacheMaintenanceReport(
      timelineFiles: timelineFiles, mediaEntries: mediaEntries, seenOccurrences: seenOccurrences,
      failures: failures)
  }

  /// Disk space taken by saved pages and cached media; nil when it cannot be read.
  public func usage() async -> Int? {
    await usageBreakdown().totalBytes
  }

  /// An estimate rather than a promise of exact bytes to be released: cache writes, a pass or a
  /// clear may change disk usage while it is measured, so it does not wait behind them.
  public func usageBreakdown() async -> CacheStorageUsage {
    let pages = try? await timelines.storedBytes()
    let mediaBytes = try? media.storedBytes()
    let layoutBytes = try? await mediaLayouts?.storedBytes()
    let combinedMedia: Int? =
      if let mediaBytes {
        mediaBytes + (layoutBytes ?? 0)
      } else {
        nil
      }
    let translationBytes: Int? =
      if let translations {
        await translations.storedBytes()
      } else {
        0
      }
    return CacheStorageUsage(
      pagesBytes: pages, mediaBytes: combinedMedia, translationsBytes: translationBytes)
  }

  /// Removes every saved page and cached media file for `accounts` and public media, waiting for
  /// a pass in progress. Drafts, reading history, preferences and credentials are not caches and
  /// stay. Returns whether everything was removed.
  public func clear(accounts: [AccountRef]) async -> Bool {
    if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
    defer { release() }
    var cleared = true
    for account in accounts {
      do { try await timelines.clear(account: account.id) } catch { cleared = false }
      do { try await media.clear(scope: .account(account.id), owner: account) } catch {
        cleared = false
      }
      if let mediaLayouts {
        do { try await mediaLayouts.clear(account: account.id) } catch { cleared = false }
      }
    }
    do { try await media.clear(scope: .publicResource) } catch { cleared = false }
    if let mediaLayouts {
      do { try await mediaLayouts.clear(account: nil) } catch { cleared = false }
    }
    if let translations {
      await translations.clearAll()
    }
    diagnostics.record(cleared ? .cacheCleaned : .cacheCleanupFailed)
    return cleared
  }

  /// Hands the caches to the next waiting clear, or frees them.
  private func release() {
    if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
  }
}

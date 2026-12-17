import Foundation
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostPersistence

struct MediaCacheExpiredCleanupTests {
  private let base = Date(timeIntervalSince1970: 1_760_000_000)

  private func key(_ resource: String, scope: MediaCacheScope = .publicResource) -> MediaByteKey {
    MediaByteKey(scope: scope, resource: resource, variant: "original")
  }

  private func makePolicy(
    retention: TimeInterval = 60, cleanupInterval: TimeInterval = 30, orphanGrace: TimeInterval = 10,
    capacity: Int = 1024 * 1024, entries: Int = 100
  ) -> MediaCachePolicy {
    MediaCachePolicy(
      readFreshness: 60, retention: retention, cleanupInterval: cleanupInterval,
      orphanGrace: orphanGrace, byteCapacity: capacity, maximumEntryBytes: 4_096,
      maximumEntries: entries)
  }

  @Test func cleanupExpiresOldEntriesPreservesSharedBlobsAndSkipsWithinInterval() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let shared = Data("shared-blob-bytes".utf8)
    let oldOnly = Data("old-only-bytes".utf8)
    let policy = makePolicy(retention: 60, cleanupInterval: 30, orphanGrace: 0)

    let early = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base })
    try await early.store(shared, for: key("old-shared"))
    try await early.store(oldOnly, for: key("old-only"))

    let later = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base.addingTimeInterval(50) })
    try await later.store(shared, for: key("fresh-shared"))

    let atCleanup = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base.addingTimeInterval(80) })
    let result = try await atCleanup.cleanup()
    #expect(!result.skipped)
    #expect(result.removedEntries == 2)
    #expect(result.indexedBytes == shared.count)
    #expect(try await atCleanup.load(key("old-only")) == nil)
    #expect(try await atCleanup.load(key("old-shared")) == nil)
    #expect(try await atCleanup.load(key("fresh-shared"))?.data == shared)

    // Subsequent cleanup within interval skips without touching entries.
    let soon = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base.addingTimeInterval(90) })
    let skipped = try await soon.cleanup()
    #expect(skipped.skipped)

    // Force cleanup runs even within interval.
    let forced = try await soon.cleanup(force: true)
    #expect(!forced.skipped)
  }

  @Test func cleanupSweepsExpiredOrphansAndRespectsGracePeriod() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let policy = makePolicy(retention: 3_600, cleanupInterval: 0, orphanGrace: 60)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base })
    let live = Data("live-bytes".utf8)
    try await cache.store(live, for: key("live"))

    let files = MediaCacheFiles(root: root)
    let ns = key("live").namespaceDigest
    let orphanData = Data("orphan-bytes".utf8)
    let orphanHash = MediaCacheFiles.digest(orphanData)
    try files.write(orphanData, namespace: ns, blob: orphanHash)
    let orphanURL = try files.location(namespace: ns, blob: orphanHash)
    try FileManager.default.setAttributes(
      [.modificationDate: base.addingTimeInterval(-10)], ofItemAtPath: orphanURL.path)

    // Within grace period: orphan stays.
    let first = try await cache.cleanup(force: true)
    #expect(first.removedOrphans == 0)
    #expect(FileManager.default.fileExists(atPath: orphanURL.path))

    // Past grace period: orphan is removed while live blob stays.
    let future = try MediaDiskCache(
      persistence: database, root: root, policy: policy, clock: { base.addingTimeInterval(120) })
    let second = try await future.cleanup(force: true)
    #expect(second.removedOrphans == 1)
    #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
    #expect(try await future.load(key("live"))?.data == live)
  }

  @Test func cleanupHonorsPreCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(persistence: database, root: root, clock: { base })
    let task = Task {
      try await cache.cleanup(force: true)
    }
    task.cancel()
    do {
      _ = try await task.value
    } catch is CancellationError {
      // Expected.
    }
  }
}

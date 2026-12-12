import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostNetworking
import SwiftData
import Testing
import UniformTypeIdentifiers

@testable import RoostMedia
@testable import RoostPersistence

private enum MediaFixtureError: Error { case halfWrite, indexCommit, unexpectedNetwork }
private actor MediaCacheTransport: HTTPTransport {
  var calls = 0
  let data: Data?
  init(_ data: Data? = nil) { self.data = data }
  func send(_ request: URLRequest, maximumBytes: Int) throws -> NetworkResponse {
    calls += 1
    guard let data else { throw MediaFixtureError.unexpectedNetwork }
    return NetworkResponse(
      url: try #require(request.url), status: 200,
      headers: ["Cache-Control": "max-age=60", "Vary": "origin"], body: data)
  }
}
actor MediaCacheWorkGate {
  private var pausedOnce = false
  private var entered = false
  private var released = false
  private var maxWaiters = 0
  private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
  private var waiterCountWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] =
    []
  private var releaseWaiter: CheckedContinuation<Void, Never>?

  func pauseOnFirstYield() async {
    guard !pausedOnce else { return }
    pausedOnce = true
    entered = true
    let waiters = enteredWaiters
    enteredWaiters.removeAll()
    for waiter in waiters { waiter.resume() }
    guard !released, !Task.isCancelled else { return }
    await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        if released || Task.isCancelled {
          continuation.resume()
        } else {
          releaseWaiter = continuation
        }
      }
    } onCancel: {
      Task { await self.cancelPause() }
    }
  }

  func recordWaiterCount(_ count: Int) {
    if count > maxWaiters {
      maxWaiters = count
    }
    var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    for waiter in waiterCountWaiters {
      if maxWaiters >= waiter.target {
        waiter.continuation.resume()
      } else {
        remaining.append(waiter)
      }
    }
    waiterCountWaiters = remaining
  }

  func waitUntilEntered() async {
    guard !entered else { return }
    await withCheckedContinuation { enteredWaiters.append($0) }
  }

  func waitUntilWaiters(_ target: Int) async {
    guard maxWaiters < target else { return }
    await withCheckedContinuation {
      waiterCountWaiters.append((target: target, continuation: $0))
    }
  }

  func release() {
    released = true
    releaseWaiter?.resume()
    releaseWaiter = nil
  }

  private func cancelPause() {
    releaseWaiter?.resume()
    releaseWaiter = nil
  }
}

struct MediaCacheTests {
  @Test func pendingReadOrderStillGuidesEvictionInTheCurrentProcess() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try MediaDiskCache(
      persistence: await PersistenceActor.open(inMemory: true), root: root,
      policy: policy(capacity: 8))
    try await cache.store(Data("aaaa".utf8), for: key("A"))
    try await cache.store(Data("bbbb".utf8), for: key("B"))
    _ = try await cache.load(key("A"))
    try await cache.store(Data("cccc".utf8), for: key("C"))
    #expect(try await cache.load(key("B")) == nil)
    #expect(try await cache.load(key("A"))?.data == Data("aaaa".utf8))
  }
  private let instant = Date(timeIntervalSince1970: 1_000)
  private func key(_ value: String, scope: MediaCacheScope = .publicResource) -> MediaByteKey {
    MediaByteKey(scope: scope, resource: "fixture:" + value, variant: "original")
  }
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
  private func policy(
    capacity: Int = 1_000, entries: Int = 10, maximumEntryBytes: Int = 1_000
  ) -> MediaCachePolicy {
    MediaCachePolicy(
      readFreshness: 10, retention: 100, cleanupInterval: 50, orphanGrace: 10,
      byteCapacity: capacity, maximumEntryBytes: maximumEntryBytes, maximumEntries: entries)
  }
  private func fixedBytes(_ size: Int, tag: Int) -> Data {
    var bytes = Data(repeating: UInt8(tag % 251), count: size)
    var value = UInt64(bitPattern: Int64(tag))
    for offset in 0..<min(size, 8) {
      bytes[offset] = UInt8(truncatingIfNeeded: value)
      value >>= 8
    }
    return bytes
  }

  @Test func diskLRUPersistsReadOrderAndBudgetsUniqueBlobBytes() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("database.store")
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: policy(capacity: 8), clock: { instant })
    try await cache.store(Data("aaaa".utf8), for: key("A"))
    try await cache.store(Data("bbbb".utf8), for: key("B"))
    #expect(try await cache.load(key("A"))?.data == Data("aaaa".utf8))
    try await cache.flushAccesses()
    let restarted = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: policy(capacity: 8),
      clock: { instant })
    try await restarted.store(Data("cccc".utf8), for: key("C"))
    #expect(try await restarted.load(key("B")) == nil)
    #expect(try await restarted.load(key("A"))?.data == Data("aaaa".utf8))
    try await restarted.store(Data("aaaa".utf8), for: key("same-bytes"))
    #expect(try await restarted.cleanup(force: true).indexedBytes == 8)
    #expect(try await restarted.load(key("same-bytes"))?.data == Data("aaaa".utf8))
  }

  @Test func halfWrittenBlobAndFailedIndexCommitBothPreservePreviousBytes() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(persistence: database, root: root, policy: policy())
    let original = Data("previous complete bytes".utf8)
    try await cache.store(original, for: key("same"))
    let failingFile = try MediaDiskCache(
      persistence: database, root: root, policy: policy(),
      writer: AtomicCacheFile { bytes, url in
        try Data(bytes.prefix(3)).write(to: url)
        throw MediaFixtureError.halfWrite
      }, beforeIndexCommit: {})
    await #expect(throws: MediaFixtureError.self) {
      try await failingFile.store(Data("partial replacement".utf8), for: key("same"))
    }
    #expect(try await cache.load(key("same"))?.data == original)
    let failingIndex = try MediaDiskCache(
      persistence: database, root: root, policy: policy(),
      beforeIndexCommit: { throw MediaFixtureError.indexCommit })
    await #expect(throws: MediaFixtureError.self) {
      try await failingIndex.store(Data("new complete blob".utf8), for: key("same"))
    }
    let restarted = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: root.appendingPathComponent("db.store")),
      root: root, policy: policy())
    #expect(try await restarted.load(key("same"))?.data == original)
  }

  @Test func privateNamespacesRequireCapturedOwnerAndRejectOldGenerations() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(persistence: database, root: root, policy: policy())
    let a = AccountRef(id: AccountID(userID: "A"), sessionGeneration: 1)
    let b = AccountRef(id: AccountID(userID: "B"), sessionGeneration: 1)
    let aKey = key("same-resource", scope: .account(a.id))
    let bKey = key("same-resource", scope: .account(b.id))
    try await cache.store(Data("A only".utf8), for: aKey, owner: a)
    try await cache.store(Data("B only".utf8), for: bKey, owner: b)
    await #expect(throws: MediaCacheError.self) { try await cache.load(aKey, owner: b) }
    await #expect(throws: MediaCacheError.self) { try await cache.load(aKey) }
    let next = AccountRef(id: a.id, sessionGeneration: 2)
    await cache.synchronizeAccount(next)
    await #expect(throws: MediaCacheError.self) {
      try await cache.store(Data("late A".utf8), for: aKey, owner: a)
    }
    let orphan = try MediaCacheFiles(root: root).location(
      namespace: aKey.namespaceDigest,
      blob: MediaCacheFiles.digest(Data("orphan private bytes".utf8)))
    try Data("orphan private bytes".utf8).write(to: orphan)
    try await cache.clear(scope: .account(a.id), owner: next)
    #expect(!FileManager.default.fileExists(atPath: orphan.path))
    #expect(try await cache.load(aKey, owner: next) == nil)
    #expect(try await cache.load(bKey, owner: b)?.data == Data("B only".utf8))
  }

  @Test func freshnessDoesNotDeleteStaleOfflineBytesAndCleanupIsSeparate() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: policy(), clock: { instant })
    let stored = try await cache.store(Data("payload".utf8), for: key("image"), maxAge: 5)
    #expect(stored.expiresAt == instant.addingTimeInterval(5))
    let aged = try MediaDiskCache(
      persistence: database, root: root, policy: policy(), clock: { instant.addingTimeInterval(11) }
    )
    #expect(try await aged.load(key("image"))?.data == stored.data)
    #expect(try await aged.cleanup().removedEntries == 0)
    let expired = try MediaDiskCache(
      persistence: database, root: root, policy: policy(),
      clock: { instant.addingTimeInterval(101) })
    #expect(try await expired.cleanup().removedEntries == 1)
    #expect(try await expired.load(key("image")) == nil)
    #expect(try await expired.cleanup().skipped)
  }

  @Test func corruptFilesMissAndOrphanSweepStaysInsideOwnedCacheDirectories() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(persistence: database, root: root, policy: policy())
    let data = Data("bytes".utf8)
    let key = key("resource")
    try await cache.store(data, for: key)
    let files = MediaCacheFiles(root: root)
    let path = try files.location(
      namespace: key.namespaceDigest, blob: MediaCacheFiles.digest(data))
    // A blob of another size misses and the next store replaces it.
    try Data("wrong size".utf8).write(to: path)
    #expect(try await cache.load(key) == nil)
    try await cache.store(data, for: key)
    #expect(try await cache.load(key)?.data == data)
    // Same-size damage is not hashed on every hit; image decoding finds it and removes the
    // entry, so a fresh store writes complete bytes again.
    try Data("wrong".utf8).write(to: path)
    #expect(try await cache.load(key)?.data == Data("wrong".utf8))
    try await cache.remove(key)
    #expect(!FileManager.default.fileExists(atPath: path.path))
    try await cache.store(data, for: key)
    #expect(try await cache.load(key)?.data == data)

    let orphan = try files.location(
      namespace: key.namespaceDigest, blob: MediaCacheFiles.digest(Data("orphan".utf8)))
    try Data("orphan".utf8).write(to: orphan)
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast], ofItemAtPath: orphan.path)
    let draft = root.appendingPathComponent("draft")
    try Data("user draft".utf8).write(to: draft)
    #expect(try await cache.cleanup(force: true).removedOrphans == 1)
    #expect(try Data(contentsOf: draft) == Data("user draft".utf8))
    #expect(FileManager.default.fileExists(atPath: path.path))
  }

  @Test func knownBlobsAreNotRewrittenAndInterruptedWritesAreSwept() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(persistence: database, root: root, policy: policy())
    let data = Data("shared bytes".utf8)
    try await cache.store(data, for: key("one"))
    let path = try MediaCacheFiles(root: root).location(
      namespace: key("one").namespaceDigest, blob: MediaCacheFiles.digest(data))
    let marked = Date(timeIntervalSince1970: 1_000_000)
    try FileManager.default.setAttributes([.modificationDate: marked], ofItemAtPath: path.path)
    try await cache.store(data, for: key("two"))
    let modified = try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate]
    #expect(modified as? Date == marked)

    let leftover = path.deletingLastPathComponent().appendingPathComponent(
      MediaCacheFiles.temporaryPrefix + UUID().uuidString + MediaCacheFiles.temporarySuffix)
    try Data("partial".utf8).write(to: leftover)
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast], ofItemAtPath: leftover.path)
    #expect(try await cache.cleanup(force: true).removedOrphans == 1)
    #expect(!FileManager.default.fileExists(atPath: leftover.path))
    #expect(try await cache.load(key("two"))?.data == data)
    let excluded = try root.appendingPathComponent("roost-media-v1")
      .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    #expect(excluded == true)
  }

  @Test func signedURLsAreNotPersistedAndMetadataCapacityIsBounded() async throws {

    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let cache = try MediaDiskCache(persistence: database, root: root, policy: policy(entries: 2))
    let sensitive = "synthetic-signature-must-not-appear-in-the-index"
    let first = MediaByteKey(
      scope: .publicResource, resource: "https://example.invalid/image?sig=" + sensitive,
      variant: "original")
    let data = Data("same-image".utf8)
    try await cache.store(data, for: first)
    try await cache.store(data, for: key("two"))
    try await cache.store(data, for: key("three"))
    #expect(try await cache.load(first) == nil)
    #expect(try await cache.cleanup(force: true).indexedBytes == data.count)
    for file in try FileManager.default.contentsOfDirectory(
      at: root, includingPropertiesForKeys: [.isRegularFileKey])
    {
      if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
        #expect(try Data(contentsOf: file).range(of: Data(sensitive.utf8)) == nil)
      }
    }
  }

  @Test func test_MEDIA_04_realDiskCacheAndImageIODecodeAvoidNetworkAfterRestart() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(persistence: database, root: root)
    let source = try ImageVariantResolver.resolve(
      #require(URL(string: "https://pbs.twimg.com/media/fixture?format=jpg&name=small")))
    let request = ImageRequest(
      resource: source,
      environment: MediaEnvironment(isExpensive: true, isConstrained: true, isLowPower: false),
      maximumDimension: 10)
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 20, height: 10, bitsPerComponent: 8, bytesPerRow: 80,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let bytes = NSMutableData()
    let image = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    let download = try ImageLoader(transport: MediaCacheTransport(bytes as Data), cache: cache)
    let original = ImageRequest(
      resource: source, preference: .explicit(.original), environment: request.environment,
      maximumDimension: request.maximumDimension)
    let first = try await download.load(original)
    await download.waitForCacheWrites()
    try #require(first.source == .network && first.cacheWrite?.state == .saved)
    #expect(try await download.load(original).source == .memory)
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root)
    let wire = MediaCacheTransport()
    let loader = try ImageLoader(transport: wire, cache: reopened)
    let loaded = try await loader.load(request)
    #expect(loaded.source == .disk)
    #expect(loaded.candidate.quality == .original)
    #expect(loaded.decoded.image.width == 10)
    #expect(await wire.calls == 0)
  }

  @Test func multiBatchByteEvictionPreservesNewEntryAcrossReopenAndRemovesOldestBlobs()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallCount = 130
    let smallSize = 16
    let evictedCount = 100
    let largeSize = evictedCount * smallSize
    let cachePolicy = policy(
      capacity: smallCount * smallSize, entries: smallCount, maximumEntryBytes: 4_096)
    let cache = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let files = MediaCacheFiles(root: root)
    var smallPayloads: [Data] = []
    smallPayloads.reserveCapacity(smallCount)
    for index in 0..<smallCount {
      let payload = fixedBytes(smallSize, tag: index)
      smallPayloads.append(payload)
      try await cache.store(payload, for: key("small-\(index)"))
    }
    let largeKey = key("large")
    let largePayload = fixedBytes(largeSize, tag: 10_000)
    try await cache.store(largePayload, for: largeKey)

    #expect(try await cache.load(largeKey)?.data == largePayload)
    for index in 0..<evictedCount {
      let itemKey = key("small-\(index)")
      #expect(try await cache.load(itemKey) == nil)
      let path = try files.location(
        namespace: itemKey.namespaceDigest, blob: MediaCacheFiles.digest(smallPayloads[index]))
      #expect(!FileManager.default.fileExists(atPath: path.path))
    }
    for index in evictedCount..<smallCount {
      #expect(try await cache.load(key("small-\(index)"))?.data == smallPayloads[index])
    }

    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    #expect(try await reopened.load(largeKey)?.data == largePayload)
    #expect(try await reopened.load(key("small-0")) == nil)
    #expect(try await reopened.load(key("small-\(evictedCount - 1)")) == nil)
    #expect(
      try await reopened.load(key("small-\(evictedCount)"))?.data == smallPayloads[evictedCount])
    #expect(
      try await reopened.load(key("small-\(smallCount - 1)"))?.data == smallPayloads[smallCount - 1]
    )
    let cleanup = try await reopened.cleanup(force: true)
    #expect(cleanup.removedEntries == 0)
    #expect(cleanup.removedOrphans == 0)
    #expect(cleanup.indexedBytes == smallCount * smallSize)
  }

  @Test func multiBatchEvictionHonorsUnflushedTouchesBeyondOneBatch() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallCount = 130
    let smallSize = 16
    let touchedCount = 70
    let largeSize = 100 * smallSize
    let cachePolicy = policy(
      capacity: smallCount * smallSize, entries: smallCount, maximumEntryBytes: 4_096)
    let cache = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    var payloads: [Data] = []
    payloads.reserveCapacity(smallCount)
    for index in 0..<smallCount {
      let payload = fixedBytes(smallSize, tag: index)
      payloads.append(payload)
      try await cache.store(payload, for: key("entry-\(index)"))
    }
    // Touch the oldest 70 entries (> 64 batch size) without flushing before a 100-entry eviction.
    for index in 0..<touchedCount {
      #expect(try await cache.load(key("entry-\(index)"))?.data == payloads[index])
    }
    let largeKey = key("large-after-touches")
    let largePayload = fixedBytes(largeSize, tag: 20_000)
    try await cache.store(largePayload, for: largeKey)

    // Untouched 70..<130 (60 entries) and oldest touched 0..<40 (40 entries) must be evicted.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    #expect(try await reopened.load(largeKey)?.data == largePayload)
    for index in 0..<40 {
      #expect(try await reopened.load(key("entry-\(index)")) == nil)
    }
    for index in 40..<touchedCount {
      #expect(try await reopened.load(key("entry-\(index)"))?.data == payloads[index])
    }
    for index in touchedCount..<smallCount {
      #expect(try await reopened.load(key("entry-\(index)")) == nil)
    }
  }

  @Test func sharedBlobEvictionAcrossBatchesKeepsFileUntilLastReferenceAndIsolatesAccounts()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let cachePolicy = policy(capacity: 160, entries: 200, maximumEntryBytes: 160)
    let cache = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let files = MediaCacheFiles(root: root)
    let sharedBytes = fixedBytes(64, tag: 1)
    let sharedHash = MediaCacheFiles.digest(sharedBytes)
    let sharedKeyCount = 70
    for index in 0..<sharedKeyCount {
      try await cache.store(sharedBytes, for: key("shared-\(index)"))
    }
    let account = AccountRef(id: AccountID(userID: "isolated-account"), sessionGeneration: 1)
    let privateKey = key("private-shared", scope: .account(account.id))
    try await cache.store(sharedBytes, for: privateKey, owner: account)

    // Overwriting one shared key with a distinct blob keeps bytes at 160 (64 public shared +
    // 64 private shared + 32 replacement) and must not delete the public shared blob file.
    let replacement = fixedBytes(32, tag: 2)
    try await cache.store(replacement, for: key("shared-0"))
    let publicSharedPath = try files.location(
      namespace: key("shared-1").namespaceDigest, blob: sharedHash)
    #expect(FileManager.default.fileExists(atPath: publicSharedPath.path))

    // Storing a 64-byte public blob pushes bytes to 224 > 160, requiring all remaining 69 public
    // shared references (> 64 batch size) to be evicted before public shared bytes are reclaimed.
    let freshKey = key("fresh")
    let freshBytes = fixedBytes(64, tag: 3)
    try await cache.store(freshBytes, for: freshKey)

    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    #expect(try await reopened.load(freshKey)?.data == freshBytes)
    #expect(try await reopened.load(privateKey, owner: account)?.data == sharedBytes)
    #expect(try await reopened.load(key("shared-0"))?.data == replacement)
    #expect(try await reopened.load(key("shared-1")) == nil)
    #expect(try await reopened.load(key("shared-\(sharedKeyCount - 1)")) == nil)
    #expect(!FileManager.default.fileExists(atPath: publicSharedPath.path))
    let privateSharedPath = try files.location(
      namespace: privateKey.namespaceDigest, blob: sharedHash)
    #expect(FileManager.default.fileExists(atPath: privateSharedPath.path))
  }

  @Test func overwritingOldestEntryWithLargePayloadEvictsAcrossBatchesAndRollsBackOnFailure()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let count = 80
    let smallSize = 16
    let largeSize = 70 * smallSize
    let cachePolicy = policy(
      capacity: count * smallSize, entries: count, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    let files = MediaCacheFiles(root: root)
    var payloads: [Data] = []
    payloads.reserveCapacity(count)
    for index in 0..<count {
      let payload = fixedBytes(smallSize, tag: index)
      payloads.append(payload)
      try await cache.store(payload, for: key("row-\(index)"))
    }

    let failing = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant },
      beforeIndexCommit: { throw MediaFixtureError.indexCommit })
    let replacement = fixedBytes(largeSize, tag: 30_000)
    await #expect(throws: MediaFixtureError.self) {
      try await failing.store(replacement, for: key("row-0"))
    }
    for index in 0..<count {
      #expect(try await cache.load(key("row-\(index)"))?.data == payloads[index])
    }

    // Flush touches from the verification reads above so row-0..row-79 keep their 0..79 order.
    try await cache.flushAccesses()
    try await cache.store(replacement, for: key("row-0"))

    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    #expect(try await reopened.load(key("row-0"))?.data == replacement)
    let replacedOldPath = try files.location(
      namespace: key("row-0").namespaceDigest, blob: MediaCacheFiles.digest(payloads[0]))
    #expect(!FileManager.default.fileExists(atPath: replacedOldPath.path))
    for index in 1..<70 {
      #expect(try await reopened.load(key("row-\(index)")) == nil)
    }
    for index in 70..<count {
      #expect(try await reopened.load(key("row-\(index)"))?.data == payloads[index])
    }
  }

  @Test func outOfOrderUnflushedTouchesAcrossBatchesPersistLatestOrderAcrossSQLiteReopen()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let count = 130
    let smallSize = 16
    let touchedCount = 70
    let cachePolicy = policy(
      capacity: count * smallSize, entries: count, maximumEntryBytes: 4_096)
    let cache = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    var payloads: [Data] = []
    payloads.reserveCapacity(count)
    for index in 0..<count {
      let payload = fixedBytes(smallSize, tag: index)
      payloads.append(payload)
      try await cache.store(payload, for: key("item-\(index)"))
    }

    // Touch the oldest 70 entries (> 64 batch size) in reverse order without flushing:
    // item-69 becomes the oldest touched (131) and item-0 becomes the newest touched (200).
    for index in stride(from: touchedCount - 1, through: 0, by: -1) {
      #expect(try await cache.load(key("item-\(index)"))?.data == payloads[index])
    }

    // Evict 100 entries across batches: untouched 70..<130 (60) plus oldest touched 30..<70 (40),
    // persisting survivors item-29..item-0 with their reversed touch orders 171..200.
    let largeKey = key("large-1")
    let largePayload = fixedBytes(100 * smallSize, tag: 40_000)
    try await cache.store(largePayload, for: largeKey)

    // Reopen SQLite and evict 20 more entries without touching survivors first:
    // item-10..<30 (orders 171..190) must be evicted while item-0..<10 (191..200) survive.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let extraKey = key("extra")
    let extraPayload = fixedBytes(20 * smallSize, tag: 40_001)
    try await reopened.store(extraPayload, for: extraKey)

    #expect(try await reopened.load(largeKey)?.data == largePayload)
    #expect(try await reopened.load(extraKey)?.data == extraPayload)
    for index in 0..<10 {
      #expect(try await reopened.load(key("item-\(index)"))?.data == payloads[index])
    }
    for index in 10..<count {
      #expect(try await reopened.load(key("item-\(index)")) == nil)
    }
  }

  @Test func coldStartUnflushedTouchesSurviveBudgetBootstrapAndNonEvictingStoreAcrossSQLiteReopen()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallSize = 16
    let cachePolicy = policy(
      capacity: 6 * smallSize, entries: 10, maximumEntryBytes: 4_096)
    let seeded = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    var payloads: [Data] = []
    for index in 0..<5 {
      let payload = fixedBytes(smallSize, tag: 50_000 + index)
      payloads.append(payload)
      try await seeded.store(payload, for: key("cold-\(index)"))
    }

    // Reopen cold (mediaBudget == nil), touch cold-2 then cold-0 out of order without flushing,
    // then store cold-5 within budget (triggers budget bootstrap without eviction).
    let cold = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    #expect(try await cold.load(key("cold-2"))?.data == payloads[2])
    #expect(try await cold.load(key("cold-0"))?.data == payloads[0])
    let sixthPayload = fixedBytes(smallSize, tag: 50_005)
    try await cold.store(sixthPayload, for: key("cold-5"))

    // Reopen SQLite and force 4 evictions: cold-1 (2), cold-3 (4), cold-4 (5), and cold-2 (6)
    // must be evicted in persisted order while cold-0 (7) and cold-5 (8) survive.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let evictorKey = key("evictor")
    let evictorPayload = fixedBytes(4 * smallSize, tag: 50_006)
    try await reopened.store(evictorPayload, for: evictorKey)

    #expect(try await reopened.load(evictorKey)?.data == evictorPayload)
    #expect(try await reopened.load(key("cold-0"))?.data == payloads[0])
    #expect(try await reopened.load(key("cold-5"))?.data == sixthPayload)
    for index in [1, 2, 3, 4] {
      #expect(try await reopened.load(key("cold-\(index)")) == nil)
    }
  }

  @Test func repeatedAndReversedHitsInterleavedWithOverwriteRemoveAndFlushPersistLRUOrder()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallSize = 16
    let cachePolicy = policy(
      capacity: 8 * smallSize, entries: 10, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    var payloads: [Data] = []
    for index in 0..<6 {
      let payload = fixedBytes(smallSize, tag: 60_000 + index)
      payloads.append(payload)
      try await cache.store(payload, for: key("k-\(index)"))
    }

    let worker = await database.mediaWorker()
    let fetchesBeforeHits = await worker.mediaSequenceFetches
    // Repeated and reversed hits in one unflushed batch should fetch the sequence only once.
    // Orders: k-4(7), k-2(8->11), k-0(9->13), k-1(10), k-3(12); k-5 remains at 6.
    for index in [4, 2, 0, 1, 2, 3, 0] {
      #expect(try await cache.load(key("k-\(index)"))?.data == payloads[index])
    }
    #expect(await worker.mediaSequenceFetches == fetchesBeforeHits + 1)
    #expect(await worker.pendingMediaTouches == 7)
    #expect(await worker.pendingMediaTouchCount == 5)
    #expect(await worker.hasPendingMediaSequence)

    // Removing a touched key commits surviving touch orders and clears pending batch state.
    try await cache.remove(key("k-3"))
    #expect(await worker.pendingMediaTouches == 0)
    #expect(await worker.pendingMediaTouchCount == 0)
    #expect(await !worker.hasPendingMediaSequence)

    // Interleave repeated/reversed hits with overwriting a touched key (k-1); store reuses
    // the batch sequence so the whole batch plus overwrite performs one sequence fetch.
    let fetchesBeforeOverwrite = await worker.mediaSequenceFetches
    for index in [5, 1, 4, 1] {
      #expect(try await cache.load(key("k-\(index)"))?.data == payloads[index])
    }
    #expect(await worker.mediaSequenceFetches == fetchesBeforeOverwrite + 1)
    let overwritten1 = fixedBytes(smallSize, tag: 60_101)
    try await cache.store(overwritten1, for: key("k-1"))
    #expect(await worker.mediaSequenceFetches == fetchesBeforeOverwrite + 1)
    #expect(await worker.pendingMediaTouches == 0)
    #expect(await worker.pendingMediaTouchCount == 0)
    #expect(await !worker.hasPendingMediaSequence)

    // Repeated hits followed by explicit flush persist k-2(22) ahead of k-5(21) without
    // refetching the sequence. Surviving order: k-0(13), k-4(16), k-1(18), k-5(21), k-2(22).
    let fetchesBeforeFlush = await worker.mediaSequenceFetches
    for index in [2, 2, 5, 2] {
      #expect(try await cache.load(key("k-\(index)"))?.data == payloads[index])
    }
    #expect(await worker.mediaSequenceFetches == fetchesBeforeFlush + 1)
    try await cache.flushAccesses()
    #expect(await worker.mediaSequenceFetches == fetchesBeforeFlush + 1)
    #expect(await worker.pendingMediaTouches == 0)
    #expect(await worker.pendingMediaTouchCount == 0)
    #expect(await !worker.hasPendingMediaSequence)

    // Reopen SQLite and verify exact persisted LRU order via two evictions.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let evictor1 = fixedBytes(5 * smallSize, tag: 60_201)
    try await reopened.store(evictor1, for: key("evictor-1"))
    #expect(try await reopened.load(key("k-3")) == nil)
    #expect(try await reopened.load(key("k-0")) == nil)
    #expect(try await reopened.load(key("k-4")) == nil)
    #expect(try await reopened.load(key("k-1"))?.data == overwritten1)

    let evictor2 = fixedBytes(smallSize, tag: 60_202)
    try await reopened.store(evictor2, for: key("evictor-2"))
    #expect(try await reopened.load(key("k-5")) == nil)
    #expect(try await reopened.load(key("k-2"))?.data == payloads[2])
    #expect(try await reopened.load(key("k-1"))?.data == overwritten1)
    #expect(try await reopened.load(key("evictor-1"))?.data == evictor1)
    #expect(try await reopened.load(key("evictor-2"))?.data == evictor2)
  }

  @Test func rollbackAndRetentionClearPendingTouchStateAndPreserveSurvivingOrder() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let smallSize = 16
    let cachePolicy = policy(
      capacity: 4 * smallSize, entries: 10, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    let orphan = AccountRef(id: AccountID(userID: "orphan-account"), sessionGeneration: 1)
    let pub0 = fixedBytes(smallSize, tag: 70_000)
    let pub1 = fixedBytes(smallSize, tag: 70_001)
    let pub2 = fixedBytes(smallSize, tag: 70_002)
    let acct0 = fixedBytes(smallSize, tag: 70_003)
    let acctKey = key("acct-0", scope: .account(orphan.id))
    try await cache.store(pub0, for: key("pub-0"))
    try await cache.store(pub1, for: key("pub-1"))
    try await cache.store(pub2, for: key("pub-2"))
    try await cache.store(acct0, for: acctKey, owner: orphan)

    let worker = await database.mediaWorker()
    let fetchesBeforeRollbackBatch = await worker.mediaSequenceFetches
    #expect(try await cache.load(key("pub-0"))?.data == pub0)
    #expect(try await cache.load(acctKey, owner: orphan)?.data == acct0)
    #expect(await worker.mediaSequenceFetches == fetchesBeforeRollbackBatch + 1)
    #expect(await worker.pendingMediaTouchCount == 2)
    #expect(await worker.hasPendingMediaSequence)

    // A failed store rolls back uncommitted sequence/touch state and releases cached references.
    let failing = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant },
      beforeIndexCommit: { throw MediaFixtureError.indexCommit })
    await #expect(throws: MediaFixtureError.self) {
      try await failing.store(fixedBytes(smallSize, tag: 70_100), for: key("pub-2"))
    }
    #expect(await worker.pendingMediaTouches == 0)
    #expect(await worker.pendingMediaTouchCount == 0)
    #expect(await !worker.hasPendingMediaSequence)

    // After rollback, the next batch refetches the sequence once; retention then drops the
    // orphaned account row while persisting surviving public touch orders.
    let fetchesAfterRollback = await worker.mediaSequenceFetches
    #expect(try await cache.load(key("pub-0"))?.data == pub0)
    #expect(try await cache.load(acctKey, owner: orphan)?.data == acct0)
    #expect(await worker.mediaSequenceFetches == fetchesAfterRollback + 1)

    try await cache.retainAccounts([])
    #expect(await worker.pendingMediaTouches == 0)
    #expect(await worker.pendingMediaTouchCount == 0)
    #expect(await !worker.hasPendingMediaSequence)
    #expect(try await cache.load(acctKey, owner: orphan) == nil)

    // Reopen SQLite and evict one entry: pub-1 (order 2) must be evicted while pub-0 (order 5)
    // and pub-2 (order 3) survive.
    let reopened = try MediaDiskCache(
      persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
      clock: { instant })
    let evictor = fixedBytes(2 * smallSize, tag: 70_200)
    try await reopened.store(evictor, for: key("evictor"))
    #expect(try await reopened.load(key("pub-1")) == nil)
    #expect(try await reopened.load(key("pub-0"))?.data == pub0)
    #expect(try await reopened.load(key("pub-2"))?.data == pub2)
    #expect(try await reopened.load(key("evictor"))?.data == evictor)
  }

  private func insertMediaEntries(
    in container: ModelContainer, _ body: (ModelContext) -> Void
  ) throws {
    let context = ModelContext(container)
    context.autosaveEnabled = false
    body(context)
    try context.save()
  }

  @Test func warmAndColdCleanupFastPathsPreserveSweepBoundariesCorruptDetectionAndReopen()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("db.store")
    let base = Date().addingTimeInterval(-3_600)
    let t1 = base.addingTimeInterval(3_700)
    let t2 = t1.addingTimeInterval(60)
    let t3 = t2.addingTimeInterval(60)
    let t4 = t3.addingTimeInterval(60)
    let t5 = t4.addingTimeInterval(60)
    let t6 = base.addingTimeInterval(10_001)
    let cachePolicy = MediaCachePolicy(
      readFreshness: 600, retention: 10_000, cleanupInterval: 50, orphanGrace: 10,
      byteCapacity: 64 * 1_024, maximumEntryBytes: 4_096, maximumEntries: 500)

    let database = try await PersistenceActor.open(url: url)
    let warm = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { base })
    let warmA = fixedBytes(16, tag: 80_001)
    let warmB = fixedBytes(16, tag: 80_002)
    let keyA = key("warm-a")
    let keyB = key("warm-b")
    try await warm.store(warmA, for: keyA)
    try await warm.store(warmB, for: keyB)

    let worker = await database.mediaWorker()
    let scansAfterWarmStore = await worker.fullMediaScans
    let commitsBeforeWarmCleanup = await worker.mediaCommits
    let regularAtT1 = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { t1 })
    let firstWarmCleanup = try await regularAtT1.cleanup()
    #expect(
      firstWarmCleanup
        == MediaCacheCleanup(removedEntries: 0, removedOrphans: 0, indexedBytes: 32, skipped: false)
    )
    #expect(await worker.fullMediaScans == scansAfterWarmStore)
    #expect(await worker.mediaCommits == commitsBeforeWarmCleanup + 1)

    // Repeat within cleanupInterval skips without scanning or committing.
    let withinInterval = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy,
      clock: { t1.addingTimeInterval(10) })
    #expect(try await withinInterval.cleanup().skipped)
    #expect(await worker.mediaCommits == commitsBeforeWarmCleanup + 1)

    // Sweep boundaries: referenced blobs, grace, file/directory type checks, and symlinks.
    let manager = FileManager.default
    let files = MediaCacheFiles(root: root)
    let namespace = keyA.namespaceDigest
    let namespaceDir = files.root.appendingPathComponent(namespace, isDirectory: true)
    let outsideFile = root.appendingPathComponent("outside-file")
    let outsideDir = root.appendingPathComponent("outside-dir", isDirectory: true)
    try Data("keep-file".utf8).write(to: outsideFile)
    try manager.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    let oldOrphanBlob = try files.location(
      namespace: namespace, blob: MediaCacheFiles.digest(Data("old-orphan".utf8)))
    let freshOrphanBlob = try files.location(
      namespace: namespace, blob: MediaCacheFiles.digest(Data("fresh-orphan".utf8)))
    let oldTempFile = namespaceDir.appendingPathComponent(
      MediaCacheFiles.temporaryPrefix + UUID().uuidString + MediaCacheFiles.temporarySuffix)
    let oldTempDir = namespaceDir.appendingPathComponent(
      MediaCacheFiles.temporaryPrefix + UUID().uuidString + MediaCacheFiles.temporarySuffix)
    let oldStagingDir = namespaceDir.appendingPathComponent(".staging-" + UUID().uuidString)
    let oldStagingFile = namespaceDir.appendingPathComponent(".staging-" + UUID().uuidString)
    let symlinkBlob = namespaceDir.appendingPathComponent(
      MediaCacheFiles.digest(Data("symlink-blob".utf8)) + ".blob")
    let symlinkStaging = namespaceDir.appendingPathComponent(".staging-" + UUID().uuidString)

    try Data("orphan".utf8).write(to: oldOrphanBlob)
    try Data("fresh".utf8).write(to: freshOrphanBlob)
    try Data("tmp".utf8).write(to: oldTempFile)
    try manager.createDirectory(at: oldTempDir, withIntermediateDirectories: true)
    try manager.createDirectory(at: oldStagingDir, withIntermediateDirectories: true)
    try Data("staging-file".utf8).write(to: oldStagingFile)
    try manager.createSymbolicLink(at: symlinkBlob, withDestinationURL: outsideFile)
    try manager.createSymbolicLink(at: symlinkStaging, withDestinationURL: outsideDir)
    for oldURL in [oldOrphanBlob, oldTempFile, oldTempDir, oldStagingDir, oldStagingFile] {
      try manager.setAttributes([.modificationDate: base], ofItemAtPath: oldURL.path)
    }
    try manager.setAttributes(
      [.modificationDate: t2.addingTimeInterval(-5)], ofItemAtPath: freshOrphanBlob.path)

    let regularAtT2 = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { t2 })
    let sweepCleanup = try await regularAtT2.cleanup()
    #expect(
      sweepCleanup
        == MediaCacheCleanup(removedEntries: 0, removedOrphans: 3, indexedBytes: 32, skipped: false)
    )
    #expect(await worker.fullMediaScans == scansAfterWarmStore)
    #expect(!manager.fileExists(atPath: oldOrphanBlob.path))
    #expect(!manager.fileExists(atPath: oldTempFile.path))
    #expect(!manager.fileExists(atPath: oldStagingDir.path))
    #expect(manager.fileExists(atPath: freshOrphanBlob.path))
    #expect(manager.fileExists(atPath: oldTempDir.path))
    #expect(manager.fileExists(atPath: oldStagingFile.path))
    #expect((try? manager.attributesOfItem(atPath: symlinkBlob.path)) != nil)
    #expect((try? manager.attributesOfItem(atPath: symlinkStaging.path)) != nil)
    #expect(manager.fileExists(atPath: outsideFile.path))
    #expect(manager.fileExists(atPath: outsideDir.path))
    #expect(try await regularAtT2.load(keyA)?.data == warmA)
    #expect(try await regularAtT2.load(keyB)?.data == warmB)

    // Externally injected corrupt row breaks warm reuse and is removed on regular cleanup.
    try insertMediaEntries(in: database.modelContainer) { context in
      context.insert(
        MediaCacheEntry(
          key: "corrupt-key", namespace: namespace, blob: "corrupt-blob", byteCount: -1,
          storedAt: base, expiresAt: base, accessOrder: 0))
    }
    let regularAtT3 = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { t3 })
    let corruptCleanup = try await regularAtT3.cleanup()
    #expect(corruptCleanup.removedEntries == 1)
    #expect(corruptCleanup.indexedBytes == 32)
    #expect(!corruptCleanup.skipped)
    let scansAfterCorrupt = await worker.fullMediaScans
    #expect(scansAfterCorrupt == scansAfterWarmStore + 1)

    // Forced cleanup runs inside cleanupInterval and performs a full audit scan.
    let forced = try await regularAtT3.cleanup(force: true)
    #expect(forced.removedEntries == 0 && forced.indexedBytes == 32 && !forced.skipped)
    #expect(await worker.fullMediaScans == scansAfterCorrupt + 1)

    // Seed > 256 rows so a cold reopen exercises chunked scanning alongside a concurrent hit.
    let sharedPayload = fixedBytes(16, tag: 80_003)
    let sharedHash = MediaCacheFiles.digest(sharedPayload)
    try files.write(sharedPayload, namespace: namespace, blob: sharedHash)
    let seededCount = 270
    try insertMediaEntries(in: database.modelContainer) { context in
      for index in 0..<seededCount {
        let entryKey = key("seeded-\(index)")
        context.insert(
          MediaCacheEntry(
            key: entryKey.digest, namespace: namespace, blob: sharedHash,
            byteCount: Int64(sharedPayload.count), storedAt: base,
            expiresAt: base.addingTimeInterval(600), accessOrder: Int64(index + 100)))
      }
    }

    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let coldAtT4 = try MediaDiskCache(
      persistence: reopenedDatabase, root: root, policy: cachePolicy, clock: { t4 })
    let targetKey = key("seeded-\(seededCount - 1)")
    async let coldCleanupTask = coldAtT4.cleanup()
    async let concurrentLoadTask = coldAtT4.load(targetKey)
    let (coldResult, concurrentHit) = try await (coldCleanupTask, concurrentLoadTask)
    #expect(coldResult.removedEntries == 0 && coldResult.indexedBytes == 48 && !coldResult.skipped)
    #expect(concurrentHit?.data == sharedPayload)
    let reopenedWorker = await reopenedDatabase.mediaWorker()
    #expect(await reopenedWorker.fullMediaScans == 1)

    // Next regular cleanup reuses the warm budget built by the cold pass; past retention expires all.
    let warmAfterCold = try MediaDiskCache(
      persistence: reopenedDatabase, root: root, policy: cachePolicy, clock: { t5 })
    let reused = try await warmAfterCold.cleanup()
    #expect(reused.removedEntries == 0 && reused.indexedBytes == 48 && !reused.skipped)
    #expect(await reopenedWorker.fullMediaScans == 1)

    let expiredAtT6 = try MediaDiskCache(
      persistence: reopenedDatabase, root: root, policy: cachePolicy, clock: { t6 })
    let expired = try await expiredAtT6.cleanup()
    #expect(expired.removedEntries == seededCount + 2)
    #expect(expired.indexedBytes == 0 && !expired.skipped)
  }

  private func seedChunkedEntries(
    in container: ModelContainer, files: MediaCacheFiles, count: Int,
    scope: MediaCacheScope = .publicResource, prefix: String = "chunked",
    startingOrder: Int64 = 10, payload: Data
  ) throws {
    let hash = MediaCacheFiles.digest(payload)
    let namespace = MediaByteKey(scope: scope, resource: "", variant: "").namespaceDigest
    try files.write(payload, namespace: namespace, blob: hash)
    try insertMediaEntries(in: container) { context in
      for index in 0..<count {
        let entryKey = key("\(prefix)-\(index)", scope: scope)
        context.insert(
          MediaCacheEntry(
            key: entryKey.digest, namespace: namespace, blob: hash,
            byteCount: Int64(payload.count), storedAt: instant,
            expiresAt: instant.addingTimeInterval(600),
            accessOrder: startingOrder + Int64(index)))
      }
    }
  }

  #if DEBUG
    @Test func coldConcurrentStoresShareOneChunkedScanAndInterleaveLoadsAndTouches() async throws {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
      let seededPayload = fixedBytes(16, tag: 91_000)
      let seededCount = 270
      let seedDB = try await PersistenceActor.open(url: url)
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: MediaCacheFiles(root: root), count: seededCount,
        payload: seededPayload)

      let database = try await PersistenceActor.open(url: url)
      let cache = try MediaDiskCache(
        persistence: database, root: root, policy: cachePolicy, clock: { instant })
      let worker = await database.mediaWorker()
      let gate = MediaCacheWorkGate()
      defer { Task { await gate.release() } }
      await worker.setMediaBudgetTestHooks(
        beforeScanYield: { await gate.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate.recordWaiterCount(count) } })

      let payloads = (0..<8).map { fixedBytes(16, tag: 91_100 + $0) }
      let writers = (0..<8).map { index in
        Task { try await cache.store(payloads[index], for: key("concurrent-\(index)")) }
      }
      await gate.waitUntilEntered()
      await gate.waitUntilWaiters(8)

      #expect(await worker.mediaBudget == nil)
      #expect(await worker.fullMediaScans == 0)
      #expect(try await cache.load(key("chunked-0"))?.data == seededPayload)
      #expect(try await cache.load(key("chunked-\(seededCount - 1)"))?.data == seededPayload)
      #expect(await worker.pendingMediaTouchCount == 2)

      await worker.setMediaBudgetTestHooks()
      await gate.release()
      for writer in writers { _ = try await writer.value }

      #expect(await worker.fullMediaScans == 1)
      #expect(await worker.mediaCommits == 8)
      #expect(await worker.pendingMediaTouchCount == 0)
      #expect(await worker.activeMediaWriteCount == 0)
      #expect(await worker.mediaBudget?.count == seededCount + 8)
      for index in 0..<8 {
        #expect(try await cache.load(key("concurrent-\(index)"))?.data == payloads[index])
      }
      let cleanup = try await cache.cleanup(force: true)
      #expect(cleanup.removedEntries == 0)
      #expect(cleanup.indexedBytes == 16 + 8 * 16)
    }

    @Test func coldBudgetCancellationIsolatesSingleWriterAndAbortsWhenLastWriterLeaves()
      async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
      let seededPayload = fixedBytes(16, tag: 92_000)
      let seededCount = 270
      let seedDB = try await PersistenceActor.open(url: url)
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: MediaCacheFiles(root: root), count: seededCount,
        payload: seededPayload)

      let db1 = try await PersistenceActor.open(url: url)
      let cache1 = try MediaDiskCache(
        persistence: db1, root: root, policy: cachePolicy, clock: { instant })
      let worker1 = await db1.mediaWorker()
      let gate1 = MediaCacheWorkGate()
      defer { Task { await gate1.release() } }
      await worker1.setMediaBudgetTestHooks(
        beforeScanYield: { await gate1.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate1.recordWaiterCount(count) } })

      let cancelledPayload = fixedBytes(16, tag: 92_001)
      let survivingPayload = fixedBytes(16, tag: 92_002)
      let writer1 = Task { try await cache1.store(cancelledPayload, for: key("cancelled-writer")) }
      let writer2 = Task { try await cache1.store(survivingPayload, for: key("surviving-writer")) }
      let remover = Task { try await cache1.remove(key("chunked-0")) }
      await gate1.waitUntilEntered()
      await gate1.waitUntilWaiters(3)

      writer1.cancel()
      await #expect(throws: CancellationError.self) { try await writer1.value }
      #expect(await worker1.hasInFlightMediaBudgetBuild)
      #expect(await worker1.mediaBudgetWaiterCount == 2)

      await worker1.setMediaBudgetTestHooks()
      await gate1.release()
      _ = try await writer2.value
      try await remover.value

      #expect(await worker1.fullMediaScans == 1)
      #expect(await worker1.activeMediaWriteCount == 0)
      #expect(await worker1.mediaBudget?.count == seededCount)
      #expect(try await cache1.load(key("cancelled-writer")) == nil)
      #expect(try await cache1.load(key("surviving-writer"))?.data == survivingPayload)
      #expect(try await cache1.load(key("chunked-0")) == nil)

      // Cancelling the sole waiting writer aborts the in-flight scan without installing a budget.
      let db2 = try await PersistenceActor.open(url: url)
      let cache2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { instant })
      let worker2 = await db2.mediaWorker()
      let gate2 = MediaCacheWorkGate()
      defer { Task { await gate2.release() } }
      await worker2.setMediaBudgetTestHooks(
        beforeScanYield: { await gate2.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate2.recordWaiterCount(count) } })

      let solo = Task {
        try await cache2.store(fixedBytes(16, tag: 92_003), for: key("solo-cancelled"))
      }
      await gate2.waitUntilEntered()
      await gate2.waitUntilWaiters(1)

      solo.cancel()
      await #expect(throws: CancellationError.self) { try await solo.value }
      #expect(await !worker2.hasInFlightMediaBudgetBuild)
      #expect(await worker2.mediaBudget == nil)
      #expect(await worker2.fullMediaScans == 0)
      #expect(await worker2.activeMediaWriteCount == 0)

      await worker2.setMediaBudgetTestHooks()
      await gate2.release()
      let afterAbort = fixedBytes(16, tag: 92_004)
      try await cache2.store(afterAbort, for: key("after-abort"))
      #expect(await worker2.fullMediaScans == 1)
      #expect(try await cache2.load(key("solo-cancelled")) == nil)
      #expect(try await cache2.load(key("after-abort"))?.data == afterAbort)
    }

    @Test func coldBudgetInvalidationsPreventStaleScanInstallAndStalePersistence() async throws {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
      let accountA = AccountRef(id: AccountID(userID: "cold-a"), sessionGeneration: 1)
      let accountB = AccountRef(id: AccountID(userID: "cold-b"), sessionGeneration: 1)
      let accountC = AccountRef(id: AccountID(userID: "cold-c"), sessionGeneration: 1)
      let files = MediaCacheFiles(root: root)

      let seedDB = try await PersistenceActor.open(url: url)
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: files, count: 260, scope: .publicResource,
        prefix: "pub", startingOrder: 10, payload: fixedBytes(16, tag: 93_000))
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: files, count: 10, scope: .account(accountA.id),
        prefix: "acct-a", startingOrder: 300, payload: fixedBytes(16, tag: 93_001))
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: files, count: 5, scope: .account(accountB.id),
        prefix: "acct-b", startingOrder: 400, payload: fixedBytes(16, tag: 93_002))

      // 1. clear(scope:) mid-scan rejects the pre-clear write and discards the pre-clear scan.
      let db1 = try await PersistenceActor.open(url: url)
      let cache1 = try MediaDiskCache(
        persistence: db1, root: root, policy: cachePolicy, clock: { instant })
      let worker1 = await db1.mediaWorker()
      let gate1 = MediaCacheWorkGate()
      defer { Task { await gate1.release() } }
      await worker1.setMediaBudgetTestHooks(
        beforeScanYield: { await gate1.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate1.recordWaiterCount(count) } })

      let staleAKey = key("stale-a", scope: .account(accountA.id))
      let keepBKey = key("keep-b", scope: .account(accountB.id))
      let keepBPayload = fixedBytes(16, tag: 93_102)
      let staleA = Task {
        try await cache1.store(fixedBytes(16, tag: 93_101), for: staleAKey, owner: accountA)
      }
      let keepB = Task { try await cache1.store(keepBPayload, for: keepBKey, owner: accountB) }
      await gate1.waitUntilEntered()
      await gate1.waitUntilWaiters(2)
      await worker1.setMediaBudgetTestHooks()
      try await cache1.clear(scope: .account(accountA.id), owner: accountA)
      await gate1.release()

      await #expect(throws: MediaCacheError.superseded) { try await staleA.value }
      _ = try await keepB.value
      #expect(try await cache1.load(staleAKey, owner: accountA) == nil)
      #expect(try await cache1.load(keepBKey, owner: accountB)?.data == keepBPayload)
      #expect(await worker1.mediaBudget?.count == 266)

      // 2. retainAccounts mid-scan rejects an unretained account even with zero prior rows.
      let db2 = try await PersistenceActor.open(url: url)
      let cache2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { instant })
      let worker2 = await db2.mediaWorker()
      let gate2 = MediaCacheWorkGate()
      defer { Task { await gate2.release() } }
      await worker2.setMediaBudgetTestHooks(
        beforeScanYield: { await gate2.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate2.recordWaiterCount(count) } })

      let staleCKey = key("stale-c", scope: .account(accountC.id))
      let keepPubKey = key("keep-pub")
      let keepPubPayload = fixedBytes(16, tag: 93_104)
      let staleC = Task {
        try await cache2.store(fixedBytes(16, tag: 93_103), for: staleCKey, owner: accountC)
      }
      let keepPub = Task { try await cache2.store(keepPubPayload, for: keepPubKey) }
      await gate2.waitUntilEntered()
      await gate2.waitUntilWaiters(2)
      await worker2.setMediaBudgetTestHooks()
      try await cache2.retainAccounts([accountB.id])
      await #expect(throws: MediaCacheError.superseded) { try await staleC.value }
      await gate2.release()
      _ = try await keepPub.value
      #expect(try await cache2.load(staleCKey, owner: accountC) == nil)
      #expect(try await cache2.load(keepPubKey)?.data == keepPubPayload)
      #expect(await worker2.mediaBudget?.count == 267)

      // 3. synchronizeAccount mid-scan rejects the superseded session generation.
      let db3 = try await PersistenceActor.open(url: url)
      let cache3 = try MediaDiskCache(
        persistence: db3, root: root, policy: cachePolicy, clock: { instant })
      let worker3 = await db3.mediaWorker()
      let gate3 = MediaCacheWorkGate()
      defer { Task { await gate3.release() } }
      await worker3.setMediaBudgetTestHooks(
        beforeScanYield: { await gate3.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate3.recordWaiterCount(count) } })

      let staleGenKey = key("stale-gen", scope: .account(accountB.id))
      let keepPub2Key = key("keep-pub-2")
      let keepPub2Payload = fixedBytes(16, tag: 93_106)
      let staleGen = Task {
        try await cache3.store(fixedBytes(16, tag: 93_105), for: staleGenKey, owner: accountB)
      }
      let keepPub2 = Task { try await cache3.store(keepPub2Payload, for: keepPub2Key) }
      await gate3.waitUntilEntered()
      await gate3.waitUntilWaiters(2)
      await worker3.setMediaBudgetTestHooks()
      let accountBGen2 = AccountRef(id: accountB.id, sessionGeneration: 2)
      await cache3.synchronizeAccount(accountBGen2)
      await #expect(throws: MediaCacheError.superseded) { try await staleGen.value }
      await gate3.release()
      _ = try await keepPub2.value
      #expect(try await cache3.load(staleGenKey, owner: accountBGen2) == nil)
      #expect(try await cache3.load(keepPub2Key)?.data == keepPub2Payload)

      // 4. prepareRemoval mid-scan retires the account, discards old scan, and keeps public writes.
      let db4 = try await PersistenceActor.open(url: url)
      let cache4 = try MediaDiskCache(
        persistence: db4, root: root, policy: cachePolicy, clock: { instant })
      let worker4 = await db4.mediaWorker()
      let gate4 = MediaCacheWorkGate()
      defer { Task { await gate4.release() } }
      await worker4.setMediaBudgetTestHooks(
        beforeScanYield: { await gate4.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate4.recordWaiterCount(count) } })

      let staleRemovedKey = key("stale-removed", scope: .account(accountB.id))
      let keepPub3Key = key("keep-pub-3")
      let keepPub3Payload = fixedBytes(16, tag: 93_108)
      let staleRemoved = Task {
        try await cache4.store(
          fixedBytes(16, tag: 93_107), for: staleRemovedKey, owner: accountBGen2)
      }
      let keepPub3 = Task { try await cache4.store(keepPub3Payload, for: keepPub3Key) }
      await gate4.waitUntilEntered()
      await gate4.waitUntilWaiters(2)
      await worker4.setMediaBudgetTestHooks()
      await worker4.prepareRemoval(accountB.id, generation: 2)
      await gate4.release()

      await #expect(throws: MediaCacheError.superseded) { try await staleRemoved.value }
      _ = try await keepPub3.value
      #expect(try await cache4.load(keepPub3Key)?.data == keepPub3Payload)
      #expect(await worker4.activeMediaWriteCount == 0)
      let reopened = try MediaDiskCache(
        persistence: await PersistenceActor.open(url: url), root: root, policy: cachePolicy,
        clock: { instant })
      #expect(try await reopened.load(staleRemovedKey, owner: accountBGen2) == nil)
    }

    @Test func coldBudgetHandlesExternalInsertMidScanConcurrentRemovesAndCorruptRows() async throws
    {
      let root = root()
      defer { try? FileManager.default.removeItem(at: root) }
      let url = root.appendingPathComponent("db.store")
      let cachePolicy = policy(capacity: 64 * 1_024, entries: 500, maximumEntryBytes: 4_096)
      let seededPayload = fixedBytes(16, tag: 94_000)
      let seededCount = 270
      let files = MediaCacheFiles(root: root)
      let seedDB = try await PersistenceActor.open(url: url)
      try seedChunkedEntries(
        in: seedDB.modelContainer, files: files, count: seededCount, payload: seededPayload)

      // 1. External insert behind the chunked cursor triggers a bounded snapshot fallback.
      let db1 = try await PersistenceActor.open(url: url)
      let cache1 = try MediaDiskCache(
        persistence: db1, root: root, policy: cachePolicy, clock: { instant })
      let worker1 = await db1.mediaWorker()
      let gate1 = MediaCacheWorkGate()
      defer { Task { await gate1.release() } }
      await worker1.setMediaBudgetTestHooks(
        beforeScanYield: { await gate1.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate1.recordWaiterCount(count) } })

      let storedPayload = fixedBytes(16, tag: 94_001)
      let writer = Task { try await cache1.store(storedPayload, for: key("after-external")) }
      await gate1.waitUntilEntered()
      await gate1.waitUntilWaiters(1)

      let externalPayload = fixedBytes(24, tag: 94_002)
      let externalHash = MediaCacheFiles.digest(externalPayload)
      let externalKey = key("external-behind-cursor")
      try files.write(externalPayload, namespace: externalKey.namespaceDigest, blob: externalHash)
      try insertMediaEntries(in: db1.modelContainer) { context in
        context.insert(
          MediaCacheEntry(
            key: externalKey.digest, namespace: externalKey.namespaceDigest, blob: externalHash,
            byteCount: Int64(externalPayload.count), storedAt: instant,
            expiresAt: instant.addingTimeInterval(600), accessOrder: 1))
      }

      await worker1.setMediaBudgetTestHooks()
      await gate1.release()
      _ = try await writer.value

      #expect(await worker1.fullMediaScans == 1)
      #expect(await worker1.mediaBudget?.count == seededCount + 2)
      #expect(await worker1.mediaBudget?.bytes == 16 + 24 + 16)
      #expect(try await cache1.cleanup(force: true).indexedBytes == 56)

      // 2. Concurrent cold removes of the same key share one scan and re-fetch cleanly.
      let db2 = try await PersistenceActor.open(url: url)
      let cache2 = try MediaDiskCache(
        persistence: db2, root: root, policy: cachePolicy, clock: { instant })
      let worker2 = await db2.mediaWorker()
      let gate2 = MediaCacheWorkGate()
      defer { Task { await gate2.release() } }
      await worker2.setMediaBudgetTestHooks(
        beforeScanYield: { await gate2.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate2.recordWaiterCount(count) } })

      let remove1 = Task { try await cache2.remove(key("chunked-0")) }
      let remove2 = Task { try await cache2.remove(key("chunked-0")) }
      await gate2.waitUntilEntered()
      await gate2.waitUntilWaiters(2)
      await worker2.setMediaBudgetTestHooks()
      await gate2.release()
      try await remove1.value
      try await remove2.value

      #expect(await worker2.fullMediaScans == 1)
      #expect(await worker2.mediaBudget?.count == seededCount + 1)
      #expect(try await cache2.load(key("chunked-0")) == nil)

      // 3. Corrupt row in a later chunk fails all waiters without dropping unflushed touches.
      try insertMediaEntries(in: db2.modelContainer) { context in
        context.insert(
          MediaCacheEntry(
            key: "corrupt-key", namespace: externalKey.namespaceDigest, blob: "corrupt-blob",
            byteCount: -1, storedAt: instant, expiresAt: instant, accessOrder: 10_000))
      }
      let db3 = try await PersistenceActor.open(url: url)
      let cache3 = try MediaDiskCache(
        persistence: db3, root: root, policy: cachePolicy, clock: { instant })
      let worker3 = await db3.mediaWorker()
      #expect(try await cache3.load(key("chunked-1"))?.data == seededPayload)

      let gate3 = MediaCacheWorkGate()
      defer { Task { await gate3.release() } }
      await worker3.setMediaBudgetTestHooks(
        beforeScanYield: { await gate3.pauseOnFirstYield() },
        onWaiterJoined: { count in Task { await gate3.recordWaiterCount(count) } })

      let bad1 = Task { try await cache3.store(fixedBytes(16, tag: 94_003), for: key("bad-1")) }
      let bad2 = Task { try await cache3.store(fixedBytes(16, tag: 94_004), for: key("bad-2")) }
      await gate3.waitUntilEntered()
      await gate3.waitUntilWaiters(2)
      await worker3.setMediaBudgetTestHooks()
      await gate3.release()

      await #expect(throws: MediaCacheError.corruptIndex) { try await bad1.value }
      await #expect(throws: MediaCacheError.corruptIndex) { try await bad2.value }
      #expect(await worker3.mediaBudget == nil)
      #expect(await worker3.pendingMediaTouchCount == 1)
      #expect(await worker3.activeMediaWriteCount == 0)
    }
  #endif
}

#if DEBUG
  extension MediaPersistenceActor {
    func setMediaBudgetTestHooks(
      beforeScanYield: (@Sendable () async -> Void)? = nil,
      onWaiterJoined: (@Sendable (Int) -> Void)? = nil
    ) {
      mediaWork.beforeMediaBudgetScanYield = beforeScanYield
      mediaWork.onMediaBudgetWaiterJoined = onWaiterJoined
    }
    func setMediaCleanupTestHooks(
      beforeYield: (@Sendable () async -> Void)? = nil,
      beforeCommit: (@Sendable () throws -> Void)? = nil,
      duringSweepScan: (@Sendable () async -> Void)? = nil
    ) {
      mediaWork.beforeMediaCleanupYield = beforeYield
      mediaWork.beforeMediaCleanupCommit = beforeCommit
      mediaWork.duringMediaSweepScan = duringSweepScan
    }
  }
#endif

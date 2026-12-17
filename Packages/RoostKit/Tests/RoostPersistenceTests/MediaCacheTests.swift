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

  @Test func repeatedHitsAndOverwritePersistLRUOrderAcrossReopen() async throws {
    let root = root()
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let url = root.appendingPathComponent("db.store")
    let smallSize = 16
    let cachePolicy = policy(capacity: 5 * smallSize, entries: 10, maximumEntryBytes: 4_096)
    let database = try await PersistenceActor.open(url: url)
    let cache = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    var payloads: [Data] = []
    for index in 0..<5 {
      let payload = fixedBytes(smallSize, tag: 60_000 + index)
      payloads.append(payload)
      try await cache.store(payload, for: key("k-\(index)"))
    }
    // Touch k-0, k-1, k-2 so k-3 is oldest remaining.
    for index in [0, 1, 2, 0] {
      #expect(try await cache.load(key("k-\(index)"))?.data == payloads[index])
    }
    #expect(await cache.worker.pendingTouchCount == 3)
    try await cache.flushAccesses()
    #expect(await cache.worker.pendingTouchCount == 0)

    RoostCacheDatabase.close(root: root)
    MediaIndexActor.resetForTesting(root: root)
    let reopened = try MediaDiskCache(
      persistence: database, root: root, policy: cachePolicy, clock: { instant })
    let evictor = fixedBytes(smallSize, tag: 69_999)
    try await reopened.store(evictor, for: key("k-new"))
    #expect(try await reopened.load(key("k-3")) == nil)
    #expect(try await reopened.load(key("k-0"))?.data == payloads[0])
    #expect(try await reopened.load(key("k-new"))?.data == evictor)
  }

  @Test func concurrentStoresAndCorruptDatabaseRebuildSafely() async throws {
    let root = root()
    defer {
      RoostCacheDatabase.close(root: root)
      MediaIndexActor.resetForTesting(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let database = try await PersistenceActor.open(inMemory: true)
    let cache = try MediaDiskCache(
      persistence: database, root: root,
      policy: policy(capacity: 1024 * 1024, entries: 100, maximumEntryBytes: 4_096),
      clock: { instant })
    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 0..<16 {
        let data = fixedBytes(32, tag: 70_000 + index)
        let k = key("conc-\(index)")
        group.addTask { try await cache.store(data, for: k) }
      }
      try await group.waitForAll()
    }
    let budget = try await cache.worker.indexedBudget(cacheRoot: root)
    #expect(budget.count == 16 && budget.bytes == 16 * 32)

    // Corrupting the SQLite header rebuilds the disposable cache cleanly instead of throwing.
    RoostCacheDatabase.close(root: root)
    MediaIndexActor.resetForTesting(root: root)
    let dbURL = root.appendingPathComponent("roost-cache.sqlite")
    try Data("not a valid sqlite database header!!".utf8).write(to: dbURL, options: .atomic)
    let recovered = try MediaDiskCache(
      persistence: database, root: root,
      policy: policy(capacity: 1024 * 1024, entries: 100, maximumEntryBytes: 4_096),
      clock: { instant })
    #expect(try await recovered.load(key("conc-0")) == nil)
    let fresh = fixedBytes(24, tag: 71_000)
    try await recovered.store(fresh, for: key("after-corrupt"))
    #expect(try await recovered.load(key("after-corrupt"))?.data == fresh)
  }
}

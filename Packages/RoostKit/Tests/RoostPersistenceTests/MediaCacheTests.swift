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
  private func policy(capacity: Int = 1_000, entries: Int = 10) -> MediaCachePolicy {
    MediaCachePolicy(
      readFreshness: 10, retention: 100, cleanupInterval: 50, orphanGrace: 10,
      byteCapacity: capacity, maximumEntryBytes: 1_000, maximumEntries: entries)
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

}

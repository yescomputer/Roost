import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

struct TranslationPersistenceTests {
  private struct DiskStoredEntry: Encodable {
    let key: TranslationCacheKey
    let translation: Translation
    let storedAt: Date
    let lastAccessedAt: Date
    let byteCount: Int
  }

  private struct DiskShardEnvelope: Encodable {
    let formatVersion: Int
    let providerKey: String
    let entries: [DiskStoredEntry]
  }

  @Test func persistentTranslationCacheSurvivesRelaunchEnforcesBoundsAndClearsByService()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-cache")
    defer { try? FileManager.default.removeItem(at: root) }

    let ownerA = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "user-b"), sessionGeneration: 1)
    let policy = PersistentTranslationCache.Policy(maxEntries: 3, maxBytes: 1024 * 1024)

    let cache = PersistentTranslationCache(root: root, policy: policy)
    let key1 = TranslationCacheKey(
      owner: ownerA, post: PostIdentity(postID: "1"), sourceRevision: "rev-1", target: "zh-Hans",
      providerKey: "cloud:svc-a", configurationFingerprint: "fp-1")
    let key2 = TranslationCacheKey(
      owner: ownerA, post: PostIdentity(postID: "2"), sourceRevision: "rev-2", target: "zh-Hans",
      providerKey: "cloud:svc-b", configurationFingerprint: "fp-2")
    let key3 = TranslationCacheKey(
      owner: ownerB, post: PostIdentity(postID: "1"), sourceRevision: "rev-1", target: "zh-Hans",
      providerKey: "cloud:svc-a", configurationFingerprint: "fp-1")

    await cache.write(
      Translation(
        sourceRevision: "rev-1", text: "译文一", detectedSource: "en", provider: "cloud:svc-a",
        providerDisplayName: "Service A"),
      for: key1)
    await cache.write(
      Translation(
        sourceRevision: "rev-2", text: "译文二", detectedSource: "ja", provider: "cloud:svc-b",
        providerDisplayName: "Service B"),
      for: key2)
    await cache.write(
      Translation(
        sourceRevision: "rev-1", text: "B 账号译文", detectedSource: "en", provider: "cloud:svc-a",
        providerDisplayName: "Service A"),
      for: key3)

    // Reopen a fresh instance (simulating relaunch) and confirm persistence & key isolation.
    let reopened = PersistentTranslationCache(root: root, policy: policy)
    #expect(await reopened.read(key1)?.text == "译文一")
    #expect(await reopened.read(key2)?.text == "译文二")
    #expect(await reopened.read(key3)?.text == "B 账号译文")
    #expect(await reopened.entryCount(providerKey: "cloud:svc-a") == 2)
    #expect(await reopened.entryCount(providerKey: "cloud:svc-b") == 1)
    #expect((await reopened.storedBytes() ?? 0) > 0)

    // Different configurationFingerprint or sourceRevision must miss.
    let changedFP = TranslationCacheKey(
      owner: ownerA, post: PostIdentity(postID: "1"), sourceRevision: "rev-1", target: "zh-Hans",
      providerKey: "cloud:svc-a", configurationFingerprint: "fp-updated")
    #expect(await reopened.read(changedFP) == nil)

    // Exceeding maxEntries evicts oldest-accessed entry.
    let key4 = TranslationCacheKey(
      owner: ownerA, post: PostIdentity(postID: "4"), sourceRevision: "rev-4", target: "zh-Hans",
      providerKey: "cloud:svc-b", configurationFingerprint: "fp-2")
    await reopened.write(
      Translation(
        sourceRevision: "rev-4", text: "译文四", detectedSource: nil, provider: "cloud:svc-b",
        providerDisplayName: "Service B"),
      for: key4)
    #expect(await reopened.entryCount(providerKey: nil) == 3)

    // Clearing one service leaves the other service's cache intact.
    await reopened.clear(providerKey: "cloud:svc-a")
    #expect(await reopened.entryCount(providerKey: "cloud:svc-a") == 0)
    #expect(await reopened.entryCount(providerKey: "cloud:svc-b") > 0)

    // Removing an account removes only that account's cached entries.
    await reopened.removeAccount(ownerA.id)
    #expect(await reopened.read(key4) == nil)
  }

  @Test func persistentTranslationCachePreservesExistingShardAcrossDoubleOpenAndClearsCleanly()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-existing")
    defer { try? FileManager.default.removeItem(at: root) }

    let ownerA = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "user-b"), sessionGeneration: 1)
    let providerA = "cloud:svc-existing-a"
    let providerB = "cloud:svc-existing-b"

    let distinctA = keysInDistinctBuckets(count: 3, owner: ownerA, providerKey: providerA)
    let keyA1 = distinctA[0].key
    let keyA2 = distinctA[1].key
    let keyA3 = distinctA[2].key
    let keyB1 = makeKey(owner: ownerB, postID: "post-b", providerKey: providerA)
    let keyOther = makeKey(owner: ownerA, postID: "post-other", providerKey: providerB)

    let dir = cacheDirectory(under: root)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let now = Date()
    let wholeA = dir.appendingPathComponent(
      PersistentTranslationCache.shardFileName(for: providerA))
    let wholeB = dir.appendingPathComponent(
      PersistentTranslationCache.shardFileName(for: providerB))
    try writeEnvelope(
      providerKey: providerA,
      entries: [(keyA1, "已有 A1"), (keyA2, "已有 A2"), (keyB1, "已有 B1")],
      timestamp: now, to: wholeA)
    try writeEnvelope(
      providerKey: providerB, entries: [(keyOther, "已有其他服务")], timestamp: now, to: wholeB)

    let wholeAInode = try #require(try inode(of: wholeA))
    let wholeBInode = try #require(try inode(of: wholeB))

    // Double read-only open preserves existing entries without fanning out bucket files.
    for _ in 0..<2 {
      let reopened = PersistentTranslationCache(root: root)
      #expect(await reopened.read(keyA1)?.text == "已有 A1")
      #expect(await reopened.read(keyA2)?.text == "已有 A2")
      #expect(await reopened.read(keyB1)?.text == "已有 B1")
      #expect(await reopened.read(keyOther)?.text == "已有其他服务")
      #expect(await reopened.entryCount(providerKey: providerA) == 3)
      #expect(try inode(of: wholeA) == wholeAInode)
      #expect(try inode(of: wholeB) == wholeBInode)
      #expect(try jsonFileNames(in: dir).count == 2)
    }

    // First write on unsplit providerA splits only its non-empty buckets; providerB stays untouched.
    let writer = PersistentTranslationCache(root: root)
    await writer.write(translation(for: keyA3, text: "新增 A3"), for: keyA3)
    #expect(!FileManager.default.fileExists(atPath: wholeA.path))
    #expect(try inode(of: wholeB) == wholeBInode)
    #expect(try jsonFileNames(in: dir).count <= 5)

    let afterSplit = PersistentTranslationCache(root: root)
    #expect(await afterSplit.read(keyA1)?.text == "已有 A1")
    #expect(await afterSplit.read(keyA2)?.text == "已有 A2")
    #expect(await afterSplit.read(keyB1)?.text == "已有 B1")
    #expect(await afterSplit.read(keyA3)?.text == "新增 A3")
    #expect(await afterSplit.read(keyOther)?.text == "已有其他服务")

    // Account removal cleans split providerA buckets and unsplit wholeB without resurrecting ownerA.
    await afterSplit.removeAccount(ownerA.id)
    #expect(!FileManager.default.fileExists(atPath: wholeB.path))
    #expect(try jsonFileNames(in: dir).count == 1)

    let afterAccount = PersistentTranslationCache(root: root)
    #expect(await afterAccount.read(keyA1) == nil)
    #expect(await afterAccount.read(keyA3) == nil)
    #expect(await afterAccount.read(keyOther) == nil)
    #expect(await afterAccount.read(keyB1)?.text == "已有 B1")

    // Mixed unsplit + bucket state heals on open; clear & clearAll never resurrect on reopen.
    try writeEnvelope(
      providerKey: providerA, entries: [(keyA1, "合并 A1")],
      timestamp: now.addingTimeInterval(-10), to: wholeA)
    let merged = PersistentTranslationCache(root: root)
    #expect(await merged.read(keyA1)?.text == "合并 A1")
    #expect(await merged.read(keyB1)?.text == "已有 B1")
    #expect(!FileManager.default.fileExists(atPath: wholeA.path))

    await merged.clear(providerKey: providerA)
    let afterClear = PersistentTranslationCache(root: root)
    #expect(await afterClear.entryCount(providerKey: nil) == 0)
    #expect(await afterClear.read(keyA1) == nil)
    #expect(await afterClear.read(keyB1) == nil)
    await afterClear.clearAll()
    #expect(!FileManager.default.fileExists(atPath: dir.path))
  }

  @Test func persistentTranslationCacheWritesOnlyDirtyBucketsAndEnforcesLimitsAcrossReopen()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-buckets")
    defer { try? FileManager.default.removeItem(at: root) }

    let owner = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
    let ownerSession2 = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 2)
    let ownerB = AccountRef(id: AccountID(userID: "user-b"), sessionGeneration: 1)
    let provider = "cloud:svc-a"
    let distinct = keysInDistinctBuckets(count: 4, owner: owner, providerKey: provider)
    let keyA1 = distinct[0].key
    let bucketA = distinct[0].bucket
    let keyB = distinct[1].key
    let bucketB = distinct[1].bucket
    let keyA2 = keyInBucket(bucketA, owner: owner, providerKey: provider, excluding: [keyA1])

    let cache = PersistentTranslationCache(root: root)
    await cache.write(translation(for: keyA1, text: "译文 A1"), for: keyA1)
    await cache.write(translation(for: keyB, text: "译文 B"), for: keyB)

    let dir = cacheDirectory(under: root)
    let fileA = bucketURL(in: dir, provider: provider, bucket: bucketA)
    let fileB = bucketURL(in: dir, provider: provider, bucket: bucketB)

    #expect(
      try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    #expect(
      (try FileManager.default.attributesOfItem(atPath: fileA.path)[.posixPermissions] as? Int)
        == 0o600)

    let inodeAInitial = try #require(try inode(of: fileA))
    let inodeBInitial = try #require(try inode(of: fileB))

    // Append and update in bucketA rewrite only bucketA, leaving bucketB untouched.
    await cache.write(translation(for: keyA2, text: "译文 A2"), for: keyA2)
    let inodeAAfterAppend = try #require(try inode(of: fileA))
    #expect(inodeAAfterAppend != inodeAInitial)
    #expect(try inode(of: fileB) == inodeBInitial)

    await cache.write(translation(for: keyA1, text: "译文 A1 更新"), for: keyA1)
    let inodeAAfterUpdate = try #require(try inode(of: fileA))
    #expect(inodeAAfterUpdate != inodeAAfterAppend)
    #expect(try inode(of: fileB) == inodeBInitial)

    let reopened = PersistentTranslationCache(root: root)
    #expect(await reopened.read(keyA1)?.text == "译文 A1 更新")
    #expect(await reopened.read(keyA2)?.text == "译文 A2")
    #expect(await reopened.read(keyB)?.text == "译文 B")
    #expect(try inode(of: fileA) == inodeAAfterUpdate)
    #expect(try inode(of: fileB) == inodeBInitial)

    // Cross-session isolation and account removal leave unrelated account bucket untouched.
    let sessionKey1 = makeKey(owner: owner, postID: "shared", providerKey: provider)
    let sessionKey2 = makeKey(owner: ownerSession2, postID: "shared", providerKey: provider)
    let excludedBuckets: Set<Int> = [
      bucketA, bucketB,
      PersistentTranslationCache.bucketIndex(for: sessionKey1),
      PersistentTranslationCache.bucketIndex(for: sessionKey2),
    ]
    let ownerBKey = keyOutsideBuckets(excludedBuckets, owner: ownerB, providerKey: provider)
    await reopened.write(translation(for: sessionKey1, text: "会话一"), for: sessionKey1)
    await reopened.write(translation(for: sessionKey2, text: "会话二"), for: sessionKey2)
    await reopened.write(translation(for: ownerBKey, text: "B 账号"), for: ownerBKey)

    let ownerBFile = bucketURL(
      in: dir, provider: provider, bucket: PersistentTranslationCache.bucketIndex(for: ownerBKey))
    let ownerBInode = try #require(try inode(of: ownerBFile))

    let sessionReopened = PersistentTranslationCache(root: root)
    #expect(await sessionReopened.read(sessionKey1)?.text == "会话一")
    #expect(await sessionReopened.read(sessionKey2)?.text == "会话二")
    await sessionReopened.removeAccount(owner.id)
    #expect(try inode(of: ownerBFile) == ownerBInode)
    let afterRemove = PersistentTranslationCache(root: root)
    #expect(await afterRemove.read(sessionKey1) == nil)
    #expect(await afterRemove.read(sessionKey2) == nil)
    #expect(await afterRemove.read(ownerBKey)?.text == "B 账号")

    // Count LRU eviction across reopen (lazy recency seeding) leaves surviving buckets untouched.
    let lruRoot = makeTempRoot(prefix: "roost-trans-lru")
    defer { try? FileManager.default.removeItem(at: lruRoot) }
    let countPolicy = PersistentTranslationCache.Policy(maxEntries: 3, maxBytes: 1024 * 1024)
    let countCache = PersistentTranslationCache(root: lruRoot, policy: countPolicy)
    for i in 0..<3 {
      await countCache.write(
        translation(for: distinct[i].key, text: "译文 \(i)"), for: distinct[i].key)
    }
    let countReopened = PersistentTranslationCache(root: lruRoot, policy: countPolicy)
    #expect(await countReopened.read(distinct[0].key)?.text == "译文 0")

    let lruDir = cacheDirectory(under: lruRoot)
    let lruFile0 = bucketURL(in: lruDir, provider: provider, bucket: distinct[0].bucket)
    let lruFile1 = bucketURL(in: lruDir, provider: provider, bucket: distinct[1].bucket)
    let lruFile2 = bucketURL(in: lruDir, provider: provider, bucket: distinct[2].bucket)
    let lruInode0 = try #require(try inode(of: lruFile0))
    let lruInode2 = try #require(try inode(of: lruFile2))

    await countReopened.write(translation(for: distinct[3].key, text: "译文 3"), for: distinct[3].key)
    #expect(!FileManager.default.fileExists(atPath: lruFile1.path))
    #expect(try inode(of: lruFile0) == lruInode0)
    #expect(try inode(of: lruFile2) == lruInode2)

    let countVerified = PersistentTranslationCache(root: lruRoot, policy: countPolicy)
    #expect(await countVerified.entryCount(providerKey: provider) == 3)
    #expect(await countVerified.read(distinct[1].key) == nil)
    #expect(await countVerified.read(distinct[3].key)?.text == "译文 3")

    // Byte cap & per-entry maxEntryBytes enforcement.
    let byteRoot = makeTempRoot(prefix: "roost-trans-bytes")
    defer { try? FileManager.default.removeItem(at: byteRoot) }
    let body = String(repeating: "a", count: 400)
    let sample = translation(for: distinct[0].key, text: body)
    let sampleSize = try JSONEncoder().encode(sample).count
    let bytePolicy = PersistentTranslationCache.Policy(
      maxEntries: 10, maxBytes: sampleSize * 2 + 16, maxEntryBytes: sampleSize + 16)
    let byteCache = PersistentTranslationCache(root: byteRoot, policy: bytePolicy)

    let oversized = translation(
      for: distinct[3].key, text: String(repeating: "x", count: sampleSize + 128))
    await byteCache.write(oversized, for: distinct[3].key)
    #expect(await byteCache.entryCount(providerKey: provider) == 0)

    await byteCache.write(sample, for: distinct[0].key)
    await byteCache.write(translation(for: distinct[1].key, text: body), for: distinct[1].key)
    #expect(await byteCache.read(distinct[0].key)?.text == body)
    await byteCache.write(translation(for: distinct[2].key, text: body), for: distinct[2].key)

    let byteReopened = PersistentTranslationCache(root: byteRoot, policy: bytePolicy)
    #expect(await byteReopened.entryCount(providerKey: provider) == 2)
    #expect(await byteReopened.read(distinct[0].key)?.text == body)
    #expect(await byteReopened.read(distinct[1].key) == nil)
    #expect(await byteReopened.read(distinct[2].key)?.text == body)
  }

  @Test func persistentTranslationCacheHandlesExpirationCorruptMisplacedAndSymlinksSafely()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-safety")
    defer { try? FileManager.default.removeItem(at: root) }

    let owner = AccountRef(id: AccountID(userID: "user-safe"), sessionGeneration: 1)
    let provider = "cloud:svc-safe"
    let distinct = keysInDistinctBuckets(count: 6, owner: owner, providerKey: provider)
    let policy = PersistentTranslationCache.Policy(retention: 60)

    let cache = PersistentTranslationCache(root: root, policy: policy)
    await cache.write(translation(for: distinct[0].key, text: "有效译文"), for: distinct[0].key)
    await cache.write(translation(for: distinct[1].key, text: "过期译文"), for: distinct[1].key)

    let dir = cacheDirectory(under: root)
    let validFile = bucketURL(in: dir, provider: provider, bucket: distinct[0].bucket)
    let expiredFile = bucketURL(in: dir, provider: provider, bucket: distinct[1].bucket)
    try writeEnvelope(
      providerKey: provider, entries: [(distinct[1].key, "过期译文")],
      timestamp: Date().addingTimeInterval(-120), to: expiredFile)

    let corruptFile = bucketURL(in: dir, provider: provider, bucket: distinct[2].bucket)
    try Data("{corrupt".utf8).write(to: corruptFile)
    let misplacedFile = dir.appendingPathComponent("misplaced.json")
    try Data(contentsOf: validFile).write(to: misplacedFile)
    let wrongBucketFile = bucketURL(in: dir, provider: provider, bucket: distinct[3].bucket)
    try Data(contentsOf: validFile).write(to: wrongBucketFile)
    let undersized = bucketURL(in: dir, provider: provider, bucket: distinct[5].bucket)
    let invalid = DiskStoredEntry(
      key: distinct[5].key, translation: translation(for: distinct[5].key, text: "译文"),
      storedAt: Date(), lastAccessedAt: Date(), byteCount: 2)
    try JSONEncoder().encode(
      DiskShardEnvelope(formatVersion: 1, providerKey: provider, entries: [invalid])
    ).write(to: undersized)

    let externalFile = root.appendingPathComponent("external-keep.txt")
    try Data("untouched".utf8).write(to: externalFile)
    let symlinkFile = bucketURL(in: dir, provider: provider, bucket: distinct[4].bucket)
    try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: externalFile)

    let validInodeBefore = try #require(try inode(of: validFile))
    let reopened = PersistentTranslationCache(root: root, policy: policy)
    #expect(await reopened.read(distinct[0].key)?.text == "有效译文")
    #expect(await reopened.read(distinct[1].key) == nil)
    #expect(await reopened.entryCount(providerKey: provider) == 1)
    #expect(try inode(of: validFile) == validInodeBefore)
    #expect(!FileManager.default.fileExists(atPath: expiredFile.path))
    #expect(!FileManager.default.fileExists(atPath: corruptFile.path))
    #expect(!FileManager.default.fileExists(atPath: misplacedFile.path))
    #expect(!FileManager.default.fileExists(atPath: wrongBucketFile.path))
    #expect(!FileManager.default.fileExists(atPath: undersized.path))
    #expect(
      (try? symlinkFile.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true)
    #expect(try String(contentsOf: externalFile, encoding: .utf8) == "untouched")

    await reopened.cleanup(now: Date().addingTimeInterval(120))
    #expect(!FileManager.default.fileExists(atPath: validFile.path))
    let afterCleanup = PersistentTranslationCache(root: root, policy: policy)
    #expect(await afterCleanup.entryCount(providerKey: nil) == 0)

    // Symlinked cache root directory never reads from or mutates the symlink target.
    let symlinkRoot = makeTempRoot(prefix: "roost-trans-dir-symlink")
    defer { try? FileManager.default.removeItem(at: symlinkRoot) }
    let realTargetDir = symlinkRoot.appendingPathComponent("real-target", isDirectory: true)
    try FileManager.default.createDirectory(at: realTargetDir, withIntermediateDirectories: true)
    let targetKeep = realTargetDir.appendingPathComponent("keep.json")
    try Data("real-target-data".utf8).write(to: targetKeep)
    try FileManager.default.createSymbolicLink(
      at: cacheDirectory(under: symlinkRoot), withDestinationURL: realTargetDir)

    let symlinkCache = PersistentTranslationCache(root: symlinkRoot)
    #expect(await symlinkCache.storedBytes() == nil)
    #expect(await symlinkCache.read(distinct[0].key) == nil)
    await symlinkCache.write(translation(for: distinct[0].key, text: "不应穿透"), for: distinct[0].key)
    await symlinkCache.clear(providerKey: provider)
    #expect(try String(contentsOf: targetKeep, encoding: .utf8) == "real-target-data")
  }

  @Test func translationConfigurationStoreDefaultsToXAndReconcilesAuthorization() async throws {
    let root = makeTempRoot(prefix: "roost-trans-config")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let store = TranslationConfigurationStore(
      fileURL: root.appendingPathComponent("translation-services-v1.json"))

    // Unconfigured / upgraded installation defaults to built-in X.
    let initial = try await store.load()
    #expect(initial == .default)
    #expect(initial.selection == .x)

    var service = CloudTranslationService(
      name: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com",
      model: "claude-sonnet-4-5", anthropicInferenceGeo: "us")
    service.authorizedDestination = service.normalizedDestination
    let saved = TranslationServiceConfiguration(
      selection: .cloud(service.id), services: [service])
    try await store.save(saved)

    let reloaded = try await store.load()
    #expect(reloaded.selection == .cloud(service.id))
    #expect(reloaded.selectedCloudService?.isAuthorizedForCurrentDestination == true)
    #expect(reloaded.selectedCloudService?.anthropicInferenceGeo == "us")

    // Changing destination clears prior authorization on save.
    var edited = service
    edited.baseURL = "https://custom-anthropic.example.test"
    try await store.save(
      TranslationServiceConfiguration(selection: .cloud(edited.id), services: [edited]))
    let afterEdit = try await store.load()
    #expect(afterEdit.selectedCloudService?.isAuthorizedForCurrentDestination == false)
    #expect(afterEdit.selectedCloudService?.authorizedDestination == nil)
  }

  private func makeTempRoot(prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "\(prefix)-\(UUID().uuidString)", isDirectory: true)
  }

  private func cacheDirectory(under root: URL) -> URL {
    root.appendingPathComponent("translations-v1", isDirectory: true)
  }

  private func bucketURL(in directory: URL, provider: String, bucket: Int) -> URL {
    directory.appendingPathComponent(
      PersistentTranslationCache.bucketFileName(for: provider, bucket: bucket))
  }

  private func makeKey(
    owner: AccountRef, postID: String, revision: String = "rev-1", providerKey: String
  ) -> TranslationCacheKey {
    TranslationCacheKey(
      owner: owner, post: PostIdentity(postID: postID), sourceRevision: revision, target: "zh-Hans",
      providerKey: providerKey, configurationFingerprint: "fp-1")
  }

  private func translation(for key: TranslationCacheKey, text: String) -> Translation {
    Translation(
      sourceRevision: key.sourceRevision, text: text, detectedSource: "en",
      provider: key.providerKey, providerDisplayName: "Test Service")
  }

  private func writeEnvelope(
    providerKey: String, entries: [(TranslationCacheKey, String)], timestamp: Date, to url: URL
  ) throws {
    let encoder = JSONEncoder()
    let stored = try entries.map { key, text in
      let value = translation(for: key, text: text)
      return DiskStoredEntry(
        key: key, translation: value, storedAt: timestamp, lastAccessedAt: timestamp,
        byteCount: try encoder.encode(value).count)
    }
    let data = try encoder.encode(
      DiskShardEnvelope(formatVersion: 1, providerKey: providerKey, entries: stored))
    try data.write(to: url, options: .atomic)
  }

  private func keysInDistinctBuckets(
    count: Int, owner: AccountRef, providerKey: String
  ) -> [(key: TranslationCacheKey, bucket: Int)] {
    var result: [(key: TranslationCacheKey, bucket: Int)] = []
    var seen: Set<Int> = []
    var index = 0
    while result.count < count {
      let key = makeKey(
        owner: owner, postID: "post-\(index)", revision: "rev-\(index)", providerKey: providerKey)
      let bucket = PersistentTranslationCache.bucketIndex(for: key)
      if seen.insert(bucket).inserted { result.append((key, bucket)) }
      index += 1
    }
    return result
  }

  private func keyInBucket(
    _ bucket: Int, owner: AccountRef, providerKey: String, excluding: Set<TranslationCacheKey>
  ) -> TranslationCacheKey {
    var index = 0
    while true {
      let key = makeKey(
        owner: owner, postID: "same-\(index)", revision: "rev-s-\(index)", providerKey: providerKey)
      if !excluding.contains(key), PersistentTranslationCache.bucketIndex(for: key) == bucket {
        return key
      }
      index += 1
    }
  }

  private func keyOutsideBuckets(
    _ excluded: Set<Int>, owner: AccountRef, providerKey: String
  ) -> TranslationCacheKey {
    var index = 0
    while true {
      let key = makeKey(
        owner: owner, postID: "other-\(index)", revision: "rev-o-\(index)", providerKey: providerKey
      )
      if !excluded.contains(PersistentTranslationCache.bucketIndex(for: key)) { return key }
      index += 1
    }
  }

  private func jsonFileNames(in directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "json" }
      .map(\.lastPathComponent)
  }

  private func inode(of url: URL) throws -> UInt64? {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?
      .uint64Value
  }
}

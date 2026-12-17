import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

struct TranslationPersistenceTests {
  @Test func persistentTranslationCacheSurvivesRelaunchEnforcesBoundsAndClearsByService()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-cache")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }

    let ownerA = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "user-b"), sessionGeneration: 1)
    let policy = PersistentTranslationCache.Policy(maxEntries: 3, maxBytes: 1024 * 1024)

    let cache = PersistentTranslationCache(root: root, policy: policy)
    let key1 = makeKey(owner: ownerA, postID: "1", revision: "rev-1", providerKey: "cloud:svc-a")
    let key2 = makeKey(owner: ownerA, postID: "2", revision: "rev-2", providerKey: "cloud:svc-b")
    let key3 = makeKey(owner: ownerB, postID: "1", revision: "rev-1", providerKey: "cloud:svc-a")

    await cache.write(translation(for: key1, text: "译文一"), for: key1)
    await cache.write(translation(for: key2, text: "译文二"), for: key2)
    await cache.write(translation(for: key3, text: "B 账号译文"), for: key3)

    // Reopen a fresh instance (simulating relaunch) and confirm persistence & key isolation.
    RoostCacheDatabase.close(root: root)
    let reopened = PersistentTranslationCache(root: root, policy: policy)
    #expect(await reopened.read(key1)?.text == "译文一")
    #expect(await reopened.read(key2)?.text == "译文二")
    #expect(await reopened.read(key3)?.text == "B 账号译文")
    #expect(await reopened.entryCount(providerKey: "cloud:svc-a") == 2)
    #expect(await reopened.entryCount(providerKey: "cloud:svc-b") == 1)
    #expect((await reopened.storedBytes() ?? 0) > 0)
    #expect(
      try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

    // Different configurationFingerprint or sourceRevision must miss.
    let changedFP = TranslationCacheKey(
      owner: ownerA, post: PostIdentity(postID: "1"), sourceRevision: "rev-1", target: "zh-Hans",
      providerKey: "cloud:svc-a", configurationFingerprint: "fp-updated")
    #expect(await reopened.read(changedFP) == nil)

    // Exceeding maxEntries evicts oldest-accessed entry (key1 was read earliest).
    let key4 = makeKey(owner: ownerA, postID: "4", revision: "rev-4", providerKey: "cloud:svc-b")
    await reopened.write(translation(for: key4, text: "译文四"), for: key4)
    #expect(await reopened.entryCount(providerKey: nil) == 3)
    #expect(await reopened.read(key1) == nil)

    // Clearing one service leaves the other service's cache intact.
    await reopened.clear(providerKey: "cloud:svc-a")
    #expect(await reopened.entryCount(providerKey: "cloud:svc-a") == 0)
    #expect(await reopened.entryCount(providerKey: "cloud:svc-b") > 0)

    // Removing an account removes only that account's cached entries.
    await reopened.removeAccount(ownerA.id)
    #expect(await reopened.read(key4) == nil)
  }

  @Test func dropsLegacyShardDirectoryEnforcesByteCapsAndPurgesPlaintextAfterWalTruncate()
    async throws
  {
    let root = makeTempRoot(prefix: "roost-trans-legacy")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }

    // Legacy `translations-v1` directory is deleted on cutover (D23).
    let legacyDir = root.appendingPathComponent("translations-v1", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    try Data("old-shard".utf8).write(to: legacyDir.appendingPathComponent("stale.json"))

    let owner = AccountRef(id: AccountID(userID: "user-a"), sessionGeneration: 1)
    let provider = "cloud:svc-a"
    let sentinelText = "SECRET_TRANSLATION_MARKER_99887766"
    let key = makeKey(owner: owner, postID: "p-secret", providerKey: provider)
    let cache = PersistentTranslationCache(root: root)
    await cache.write(translation(for: key, text: sentinelText), for: key)
    #expect(!FileManager.default.fileExists(atPath: legacyDir.path))
    #expect(await cache.read(key)?.text == sentinelText)

    // Removing account + WAL checkpoint truncate purges plaintext from both main DB and WAL.
    await cache.removeAccount(owner.id)
    RoostCacheDatabase.close(root: root)
    let dbURL = root.appendingPathComponent("roost-cache.sqlite")
    let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
    let dbBytes = (try? Data(contentsOf: dbURL)) ?? Data()
    let walBytes = (try? Data(contentsOf: walURL)) ?? Data()
    let needle = Data(sentinelText.utf8)
    #expect(dbBytes.range(of: needle) == nil)
    #expect(walBytes.range(of: needle) == nil)

    // Byte cap & per-entry maxEntryBytes enforcement.
    let body = String(repeating: "a", count: 400)
    let k0 = makeKey(owner: owner, postID: "b0", providerKey: provider)
    let k1 = makeKey(owner: owner, postID: "b1", providerKey: provider)
    let k2 = makeKey(owner: owner, postID: "b2", providerKey: provider)
    let sample = translation(for: k0, text: body)
    let sampleSize = try JSONEncoder().encode(sample).count
    let bytePolicy = PersistentTranslationCache.Policy(
      maxEntries: 10, maxBytes: sampleSize * 2 + 16, maxEntryBytes: sampleSize + 16)
    let byteCache = PersistentTranslationCache(root: root, policy: bytePolicy)

    await byteCache.write(
      translation(for: k2, text: String(repeating: "x", count: sampleSize + 128)), for: k2)
    #expect(await byteCache.entryCount(providerKey: provider) == 0)

    await byteCache.write(sample, for: k0)
    await byteCache.write(translation(for: k1, text: body), for: k1)
    #expect(await byteCache.read(k0)?.text == body)
    await byteCache.write(translation(for: k2, text: body), for: k2)
    #expect(await byteCache.entryCount(providerKey: provider) == 2)
    #expect(await byteCache.read(k0)?.text == body)
    #expect(await byteCache.read(k1) == nil)
    #expect(await byteCache.read(k2)?.text == body)

    // Cleanup removes expired entries.
    await byteCache.cleanup(now: Date().addingTimeInterval(31 * 86_400))
    #expect(await byteCache.entryCount(providerKey: nil) == 0)
  }

  @Test func rejectsSymlinkedLegacyDirectoryAndCacheRoot() async throws {
    let root = makeTempRoot(prefix: "roost-trans-symlink")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let realTargetDir = root.appendingPathComponent("real-target", isDirectory: true)
    try FileManager.default.createDirectory(at: realTargetDir, withIntermediateDirectories: true)
    let targetKeep = realTargetDir.appendingPathComponent("keep.json")
    try Data("real-target-data".utf8).write(to: targetKeep)
    let legacyLink = root.appendingPathComponent("translations-v1", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: legacyLink, withDestinationURL: realTargetDir)

    let cache = PersistentTranslationCache(root: root)
    #expect(await cache.storedBytes() == nil)
    #expect(try String(contentsOf: targetKeep, encoding: .utf8) == "real-target-data")
  }

  @Test func translationConfigurationStoreDefaultsToXAndReconcilesAuthorization() async throws {
    let root = makeTempRoot(prefix: "roost-trans-config")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

    let store = TranslationConfigurationStore(
      fileURL: root.appendingPathComponent("translation-services-v1.json"))

    let initial = try await store.load()
    #expect(initial == .default)
    #expect(initial.selection == .x)

    var service = CloudTranslationService(
      name: "Anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com",
      model: "claude-sonnet-4-5", anthropicInferenceGeo: "us")
    service.authorizedDestination = service.normalizedDestination
    try await store.save(
      TranslationServiceConfiguration(selection: .cloud(service.id), services: [service]))

    let reloaded = try await store.load()
    #expect(reloaded.selection == .cloud(service.id))
    #expect(reloaded.selectedCloudService?.isAuthorizedForCurrentDestination == true)
    #expect(reloaded.selectedCloudService?.anthropicInferenceGeo == "us")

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
}

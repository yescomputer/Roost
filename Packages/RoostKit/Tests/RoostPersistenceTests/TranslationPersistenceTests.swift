import Foundation
import RoostDomain
import RoostIdentity
import Testing

@testable import RoostPersistence

struct TranslationPersistenceTests {
  @Test func persistentTranslationCacheSurvivesRelaunchEnforcesBoundsAndClearsByService()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-trans-cache-\(UUID().uuidString)", isDirectory: true)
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

  @Test func translationConfigurationStoreDefaultsToXAndReconcilesAuthorization() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-trans-config-\(UUID().uuidString)", isDirectory: true)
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
}

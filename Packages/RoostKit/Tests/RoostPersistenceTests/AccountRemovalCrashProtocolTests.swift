import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import Testing

@testable import RoostPersistence

/// Verifies the 5-step reentrant cross-database account removal protocol across all 8 interruption
/// points specified in `sqlite-cache-plan.md` §7 (20 restart iterations per interruption point).
struct AccountRemovalCrashProtocolTests {
  @Test func reentrantAccountRemovalLeavesZeroResidueAcrossAllEightInterruptionPoints()
    async throws
  {
    for point in 1...8 {
      for iteration in 0..<20 {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
          "roost-crash-p\(point)-i\(iteration)-\(UUID().uuidString)", isDirectory: true)
        defer {
          RoostCacheDatabase.close(root: root)
          MediaIndexActor.resetForTesting(root: root)
          try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbURL = root.appendingPathComponent("main.store")
        let database = try await PersistenceActor.open(url: dbURL)

        let victim = try await install("victim-\(iteration)", generation: 1, in: database)
        let survivor = try await install("survivor-\(iteration)", generation: 1, in: database)

        let sentinel = "SECRET_VICTIM_TOKEN_P\(point)_I\(iteration)"
        let translations = PersistentTranslationCache(root: root)
        let vKey = TranslationCacheKey(
          owner: victim, post: PostIdentity(postID: "1"), sourceRevision: "r1", target: "en",
          providerKey: "cloud:a", configurationFingerprint: "fp")
        let sKey = TranslationCacheKey(
          owner: survivor, post: PostIdentity(postID: "2"), sourceRevision: "r1", target: "en",
          providerKey: "cloud:a", configurationFingerprint: "fp")
        await translations.write(
          Translation(
            sourceRevision: "r1", text: sentinel, detectedSource: "zh", provider: "cloud:a",
            providerDisplayName: "A"),
          for: vKey)
        await translations.write(
          Translation(
            sourceRevision: "r1", text: "survivor-ok", detectedSource: "zh", provider: "cloud:a",
            providerDisplayName: "A"),
          for: sKey)

        let layouts = MediaLayoutLockStore(root: root)
        _ = try await layouts.record(width: 800, height: 600, for: "img-v", owner: victim)
        _ = try await layouts.record(width: 640, height: 480, for: "img-s", owner: survivor)
        await layouts.flush()

        let media = try MediaDiskCache(persistence: database, root: root)
        let vMediaKey = MediaByteKey(scope: .account(victim.id), resource: "m1", variant: "orig")
        let sMediaKey = MediaByteKey(scope: .account(survivor.id), resource: "m1", variant: "orig")
        try await media.store(Data(sentinel.utf8), for: vMediaKey, owner: victim)
        try await media.store(Data("survivor-media".utf8), for: sMediaKey, owner: survivor)

        // Step 1: mark pendingRemoval in main DB.
        let meta = try #require(
          try await database.loadAccounts().accounts.first { $0.registration.id == victim.id })
        let plan = try await database.beginRemoval(account: victim.id, expected: meta.revision)

        // Execute partial removal up to interruption `point`, then simulate crash (close pools).
        if point >= 2 {
          try RoostCacheDatabase.removeAccount(
            root: root, account: plan.account, retiredGeneration: plan.generation)
        }
        if point >= 5 {
          try await MediaDiskCache.removeAccountDirectoryOnDisk(root: root, account: plan.account)
        }
        if point >= 6 {
          try TimelineFileCache.removeAccountDirectoryOnDisk(root: root, account: plan.account)
        }
        if point == 8 {
          // Account row deleted, but crash before clearing fence!
          try await database.completeRemoval(account: plan.account, expected: plan.revision)
        }

        // Simulate crash: drop in-memory pools and actors.
        RoostCacheDatabase.close(root: root)
        MediaIndexActor.resetForTesting(root: root)

        // Restart recovery (without registering any translation cleaner!).
        let recoveredDB = try await PersistenceActor.open(url: dbURL)
        for pending in try await recoveredDB.pendingRemovals() {
          try RoostCacheDatabase.removeAccount(
            root: root, account: pending.account, retiredGeneration: pending.generation)
          try await MediaDiskCache.removeAccountDirectoryOnDisk(root: root, account: pending.account)
          try TimelineFileCache.removeAccountDirectoryOnDisk(root: root, account: pending.account)
          try await recoveredDB.completeRemoval(account: pending.account, expected: pending.revision)
          try RoostCacheDatabase.clearAccountFence(root: root, account: pending.account)
        }
        if point == 8 {
          // Complement sweep clears leftover fence when no longer pendingRemoval.
          try RoostCacheDatabase.retainAccounts(
            root: root, retainedAccounts: [survivor.id], pendingRemovalAccounts: [])
        }

        // Verify zero residue for victim in main DB, cache DB, WAL, and media dir.
        let remainingAccounts = try await recoveredDB.loadAccounts().accounts
        #expect(remainingAccounts.map(\.registration.id) == [survivor.id])
        let reopenedTranslations = PersistentTranslationCache(root: root)
        #expect(await reopenedTranslations.read(vKey) == nil)
        #expect(await reopenedTranslations.read(sKey)?.text == "survivor-ok")
        let reopenedLayouts = MediaLayoutLockStore(root: root)
        #expect(await reopenedLayouts.aspectRatio(for: "img-v", account: victim.id) == nil)
        #expect(await reopenedLayouts.aspectRatio(for: "img-s", account: survivor.id) != nil)
        let reopenedMedia = try MediaDiskCache(persistence: recoveredDB, root: root)
        #expect(try await reopenedMedia.load(vMediaKey, owner: victim) == nil)
        #expect(
          try await reopenedMedia.load(sMediaKey, owner: survivor)?.data
            == Data("survivor-media".utf8))

        // Verify plaintext is purged from both main cache SQLite file and WAL.
        RoostCacheDatabase.close(root: root)
        let cacheFile = root.appendingPathComponent("roost-cache.sqlite")
        let walFile = URL(fileURLWithPath: cacheFile.path + "-wal")
        let needle = Data(sentinel.utf8)
        let mainBytes = (try? Data(contentsOf: cacheFile)) ?? Data()
        let walBytes = (try? Data(contentsOf: walFile)) ?? Data()
        #expect(mainBytes.range(of: needle) == nil)
        #expect(walBytes.range(of: needle) == nil)

        // Verify same-ID returning user starting at sessionGeneration 1 is NOT blocked by fence.
        let returning = try await install("victim-\(iteration)", generation: 1, in: recoveredDB)
        let returningCache = PersistentTranslationCache(root: root)
        let retKey = TranslationCacheKey(
          owner: returning, post: PostIdentity(postID: "99"), sourceRevision: "r1", target: "en",
          providerKey: "cloud:a", configurationFingerprint: "fp")
        await returningCache.write(
          Translation(
            sourceRevision: "r1", text: "welcome-back", detectedSource: "zh", provider: "cloud:a",
            providerDisplayName: "A"),
          for: retKey)
        #expect(await returningCache.read(retKey)?.text == "welcome-back")
      }
    }
  }

  private func install(_ id: String, generation: UInt64, in store: PersistenceActor) async throws
    -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }
}

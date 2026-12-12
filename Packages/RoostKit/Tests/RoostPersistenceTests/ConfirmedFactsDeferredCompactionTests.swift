import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

@Suite("ConfirmedFactsStore fast append and deferred journal compaction")
struct ConfirmedFactsDeferredCompactionTests {
  private let now = Date(timeIntervalSince1970: 20_000)

  private var policy: TimelineCachePolicy {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 16 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 0)
  }

  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-deferred-compaction-\(UUID().uuidString)", isDirectory: true)
  }

  private func partitionDirectory(root: URL, account: AccountID) throws -> URL {
    let cacheDir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    return cacheDir.appendingPathComponent(
      try Data.sortedJSON(account).sha256Hex, isDirectory: true)
  }

  private func makeInteraction(
    account: AccountID, postID: String, likes: Int, liked: Bool = true,
    storeID: UUID, revision: UInt64
  ) -> ConfirmedPostInteraction {
    var post = PostRecord(id: PostIdentity(postID: postID))
    post.counts[.likes] = likes
    var viewer = ViewerState(account: account)
    viewer.revision = revision
    viewer.fields[.liked] = liked
    let projection = PostProjection(
      post: post, viewer: viewer,
      version: PostProjectionVersion(store: storeID, revision: revision))
    return ConfirmedPostInteraction(action: .like, projection: projection)
  }

  private func seedOverlayBase(
    root: URL, account: AccountID, interactionCount: Int, storeID: UUID = UUID()
  ) throws -> (overlayFile: URL, journalFile: URL, bytes: Data, revision: UInt64) {
    let folder = try partitionDirectory(root: root, account: account)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var overlay = TimelineCacheOverlay(account: account)
    for index in 0..<interactionCount {
      let revision = UInt64(index + 1)
      let confirmed = makeInteraction(
        account: account, postID: "seeded-post-\(index)", likes: 10 + (index % 5),
        storeID: storeID, revision: revision)
      overlay.confirm(confirmed)
    }
    overlay.revision = UInt64(interactionCount)
    try overlay.validate()
    let data = try JSONEncoder().encode(overlay)
    let overlayFile = folder.appendingPathComponent("confirmations.overlay")
    let journalFile = folder.appendingPathComponent("confirmations.journal")
    try data.write(to: overlayFile)
    return (overlayFile, journalFile, data, overlay.revision)
  }

  private func makeArchive(
    owner: AccountRef, query: QueryIdentity,
    posts: [(id: String, likes: Int, body: String, ownRepostOf: String?)]
  ) async throws -> TimelineArchive {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    var entries: [TimelineEntry] = []
    for (index, item) in posts.enumerated() {
      let postID = PostIdentity(postID: item.id)
      var patch = PostPatch(id: postID)
      patch.counts[.likes] = .value(item.likes)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: item.body, textRevision: "rev-\(index)", indexUnit: .unicodeScalar)))
      if let originalID = item.ownRepostOf {
        patch.author = .value(UserIdentity(userID: owner.id.userID))
        patch.repost = .value(.present(PostIdentity(postID: originalID)))
      }
      delta.posts.append(patch)
      delta.postViewers.append(
        PostViewerPatch(account: owner.id, post: postID, fields: [.liked: .value(false)]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(index)"), sortIndex: "sort-\(index)",
          content: .item(.post(.present(postID), repost: nil))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)],
          cursors: [.bottom: .value(TimelineCursor(token: "opaque-bottom"))]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: now)
    return try await store.archive(binding)
  }

  private func hit(_ read: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let archive, _) = read else { throw CocoaError(.fileReadCorruptFile) }
    return archive
  }

  @Test func largeBaseDefersShortJournalOnCleanWritesAndFoldsOnForcedCleanupAcrossColdReopens()
    async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "large-base-owner"), sessionGeneration: 1)
    let storeID = UUID()
    let seeded = try seedOverlayBase(
      root: root, account: owner.id, interactionCount: 600, storeID: storeID)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let pageAQuery = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let pageBQuery = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let pageCQuery = QueryIdentity(account: owner.id, timeline: .search, owner: "clean")
    let pageA = try await makeArchive(
      owner: owner, query: pageAQuery,
      posts: [
        (id: "live-post", likes: 10, body: "Visible live post", ownRepostOf: nil),
        (id: "deleted-post", likes: 1, body: "Private body that must not return", ownRepostOf: nil),
      ])
    let pageB = try await makeArchive(
      owner: owner, query: pageBQuery,
      posts: [(id: "unrelated-b", likes: 3, body: "Page B body", ownRepostOf: nil)])
    let pageC = try await makeArchive(
      owner: owner, query: pageCQuery,
      posts: [(id: "unrelated-c", likes: 4, body: "Page C body", ownRepostOf: nil)])

    let syncs1 = Mutex(0)
    let cache1 = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs1.withLock { $0 += 1 }
        try file.synchronize()
      }))
    try await cache1.write(
      pageA, ticket: cache1.prepareWrite(query: pageAQuery, owner: owner), now: now)
    #expect(syncs1.withLock { $0 } == 0)

    let liveConfirmation = makeInteraction(
      account: owner.id, postID: "live-post", likes: 11, liked: true,
      storeID: storeID, revision: 601)
    try await cache1.savePostInteraction(liveConfirmation, owner: owner)
    try await cache1.savePostDeletion(PostIdentity(postID: "deleted-post"), owner: owner)

    let journalAfterConfirm = try Data(contentsOf: seeded.journalFile)
    #expect(!journalAfterConfirm.isEmpty)
    #expect(journalAfterConfirm.count <= ConfirmedFactsStore.deferredCompactionMaximumJournalBytes)
    #expect(try Data(contentsOf: seeded.overlayFile) == seeded.bytes)
    #expect(syncs1.withLock { $0 } == 0)

    // Clean ordinary page write must defer compaction of the short synced journal over the large base.
    try await cache1.write(
      pageB, ticket: cache1.prepareWrite(query: pageBQuery, owner: owner), now: now)
    #expect(try Data(contentsOf: seeded.overlayFile) == seeded.bytes)
    #expect(try Data(contentsOf: seeded.journalFile) == journalAfterConfirm)
    #expect(syncs1.withLock { $0 } == 0)
    await cache1.close()

    // First cold reopen: facts from base + journal must be intact and clean writes still defer.
    let syncs2 = Mutex(0)
    let cache2 = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs2.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let reopenedA = try hit(await cache2.read(query: pageAQuery, owner: owner, now: now))
    let liveAfterReopen = try #require(
      reopenedA.posts.first { $0.post.id == PostIdentity(postID: "live-post") })
    #expect(liveAfterReopen.viewer.fields[.liked] == true)
    #expect(liveAfterReopen.post.counts[.likes] == 11)
    let deletedAfterReopen = try #require(
      reopenedA.posts.first { $0.post.id == PostIdentity(postID: "deleted-post") })
    #expect(reopenedA.deletedPosts == [PostIdentity(postID: "deleted-post")])
    #expect(deletedAfterReopen.post.content == nil)

    try await cache2.write(
      pageC, ticket: cache2.prepareWrite(query: pageCQuery, owner: owner), now: now)
    #expect(try Data(contentsOf: seeded.overlayFile) == seeded.bytes)
    #expect(try Data(contentsOf: seeded.journalFile) == journalAfterConfirm)
    #expect(syncs2.withLock { $0 } == 0)
    await cache2.close()

    // Second cold reopen + forced cleanup: durable cleanup must fold the journal into the base
    // and erase deleted bodies from snapshots.
    let syncs3 = Mutex(0)
    let cache3 = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs3.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let pageAPath = try await cache3.location(pageAQuery)
    #expect(
      String(decoding: try Data(contentsOf: pageAPath), as: UTF8.self).contains(
        "Private body that must not return"))
    let cleanup = try await cache3.cleanup(now: now, force: true)
    #expect(cleanup.removedFiles == 0)
    #expect(syncs3.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    #expect(
      !String(decoding: try Data(contentsOf: pageAPath), as: UTF8.self).contains(
        "Private body that must not return"))
    let compacted = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(compacted.revision == seeded.revision + 2)
    #expect(compacted.interactions.count == 601)
    #expect(
      compacted.interactions[PostIdentity(postID: "live-post")]?.projection.post.counts[.likes]
        == 11)
    #expect(compacted.deletedPosts == [PostIdentity(postID: "deleted-post")])
    await cache3.close()

    // Final cold reopen after cleanup verifies compacted base + all saved pages.
    let cache4 = try TimelineFileCache(root: root, policy: policy)
    let finalA = try hit(await cache4.read(query: pageAQuery, owner: owner, now: now))
    #expect(finalA.deletedPosts == [PostIdentity(postID: "deleted-post")])
    #expect(
      finalA.posts.first { $0.post.id == PostIdentity(postID: "live-post") }?.viewer.fields[.liked]
        == true)
    _ = try hit(await cache4.read(query: pageBQuery, owner: owner, now: now))
    _ = try hit(await cache4.read(query: pageCQuery, owner: owner, now: now))
    await cache4.close()
  }

  @Test func largeBaseCompactsImmediatelyWhenPageWriteMutatesStoredOverlayFields() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "dirty-large-owner"), sessionGeneration: 1)
    let storeID = UUID()
    let seeded = try seedOverlayBase(
      root: root, account: owner.id, interactionCount: 600, storeID: storeID)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let syncs = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let confirmed = makeInteraction(
      account: owner.id, postID: "confirmed-before-dirty", likes: 77, liked: true,
      storeID: storeID, revision: 601)
    try await cache.savePostInteraction(confirmed, owner: owner)
    #expect(FileManager.default.fileExists(atPath: seeded.journalFile.path))
    #expect(syncs.withLock { $0 } == 0)

    // Observing an own repost and a newer projection for a seeded interaction dirties the overlay,
    // so the ordinary page write must fold and flush instead of dropping dirty base fields.
    let query = QueryIdentity(account: owner.id, timeline: .home, sort: "latest")
    let dirtyPage = try await makeArchive(
      owner: owner, query: query,
      posts: [
        (id: "seeded-post-0", likes: 999, body: "Updated server count", ownRepostOf: nil),
        (id: "outer-repost", likes: 2, body: "Own repost", ownRepostOf: "original-post"),
      ])
    try await cache.write(
      dirtyPage, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    #expect(syncs.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    await cache.close()

    let restored = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(restored.revision == seeded.revision + 1)
    #expect(
      restored.interactions[PostIdentity(postID: "confirmed-before-dirty")]?.projection.post
        .counts[.likes] == 77)
    #expect(
      restored.interactions[PostIdentity(postID: "seeded-post-0")]?.projection.post.counts[.likes]
        == 999)
    #expect(
      restored.ownReposts[PostIdentity(postID: "original-post")]
        == [PostIdentity(postID: "outer-repost")])
  }

  @Test func largeBaseCompactsOnOrdinaryWriteOnceJournalExceedsDeferredBudget() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "budget-large-owner"), sessionGeneration: 1)
    let seeded = try seedOverlayBase(root: root, account: owner.id, interactionCount: 600)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let syncs = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let cleanPage = try await makeArchive(
      owner: owner, query: query,
      posts: [(id: "clean-budget-post", likes: 1, body: "Clean page", ownRepostOf: nil)])

    var profile = UserRecord(id: UserIdentity(userID: owner.id.userID))
    profile.name = "Initial"
    profile.bio = String(repeating: "a", count: 16_384)
    try await cache.saveOwnProfile(profile, owner: owner)

    // Still within deferred budget: clean write defers compaction.
    let budgetLimit = min(
      ConfirmedFactsStore.deferredCompactionMaximumJournalBytes,
      seeded.bytes.count / ConfirmedFactsStore.deferredCompactionBaseToJournalRatio)
    #expect(try Data(contentsOf: seeded.journalFile).count <= budgetLimit)
    try await cache.write(
      cleanPage, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    #expect(FileManager.default.fileExists(atPath: seeded.journalFile.path))
    #expect(syncs.withLock { $0 } == 0)

    // Append until the journal crosses the deferred budget.
    var step = 1
    while (try? Data(contentsOf: seeded.journalFile).count) ?? 0 <= budgetLimit {
      step += 1
      profile.name = "Step-\(step)"
      try await cache.saveOwnProfile(profile, owner: owner)
    }
    #expect(try Data(contentsOf: seeded.journalFile).count > budgetLimit)

    // Next clean page write must now compact the journal into the base durably.
    try await cache.write(
      cleanPage, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    #expect(syncs.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    await cache.close()

    let restored = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(restored.ownProfile?.name == "Step-\(step)")
    #expect(restored.revision == seeded.revision + UInt64(step))
  }

  @Test func smallBaseStillCompactsImmediatelyWhileLargeBaseDefersAcrossAccounts() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let largeOwner = AccountRef(id: AccountID(userID: "acct-large"), sessionGeneration: 1)
    let smallOwner = AccountRef(id: AccountID(userID: "acct-small"), sessionGeneration: 1)
    let storeID = UUID()
    let largeSeed = try seedOverlayBase(
      root: root, account: largeOwner.id, interactionCount: 600, storeID: storeID)
    let smallSeed = try seedOverlayBase(
      root: root, account: smallOwner.id, interactionCount: 2, storeID: storeID)
    #expect(largeSeed.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)
    #expect(smallSeed.bytes.count < ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let cache = try TimelineFileCache(root: root, policy: policy)
    let largeQuery = QueryIdentity(account: largeOwner.id, timeline: .home, sort: "latest")
    let smallQuery = QueryIdentity(account: smallOwner.id, timeline: .home, sort: "latest")
    let largeCleanQuery = QueryIdentity(account: largeOwner.id, timeline: .bookmarks)
    let smallCleanQuery = QueryIdentity(account: smallOwner.id, timeline: .bookmarks)
    let largeInitialPage = try await makeArchive(
      owner: largeOwner, query: largeQuery,
      posts: [(id: "large-new", likes: 4, body: "Large body", ownRepostOf: nil)])
    let smallInitialPage = try await makeArchive(
      owner: smallOwner, query: smallQuery,
      posts: [(id: "small-new", likes: 5, body: "Small body", ownRepostOf: nil)])
    try await cache.write(
      largeInitialPage, ticket: cache.prepareWrite(query: largeQuery, owner: largeOwner), now: now)
    try await cache.write(
      smallInitialPage, ticket: cache.prepareWrite(query: smallQuery, owner: smallOwner), now: now)

    try await cache.savePostInteraction(
      makeInteraction(
        account: largeOwner.id, postID: "large-new", likes: 5, storeID: storeID, revision: 601),
      owner: largeOwner)
    try await cache.savePostInteraction(
      makeInteraction(
        account: smallOwner.id, postID: "small-new", likes: 6, storeID: storeID, revision: 3),
      owner: smallOwner)

    let largeCleanPage = try await makeArchive(
      owner: largeOwner, query: largeCleanQuery,
      posts: [(id: "large-unrelated", likes: 1, body: "Large clean", ownRepostOf: nil)])
    let smallCleanPage = try await makeArchive(
      owner: smallOwner, query: smallCleanQuery,
      posts: [(id: "small-unrelated", likes: 1, body: "Small clean", ownRepostOf: nil)])

    try await cache.write(
      largeCleanPage, ticket: cache.prepareWrite(query: largeCleanQuery, owner: largeOwner),
      now: now)
    try await cache.write(
      smallCleanPage, ticket: cache.prepareWrite(query: smallCleanQuery, owner: smallOwner),
      now: now)

    // Large account deferred compaction; small account folded compactly as before.
    #expect(FileManager.default.fileExists(atPath: largeSeed.journalFile.path))
    #expect(try Data(contentsOf: largeSeed.overlayFile) == largeSeed.bytes)
    #expect(!FileManager.default.fileExists(atPath: smallSeed.journalFile.path))
    let smallCompacted = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: smallSeed.overlayFile))
    #expect(smallCompacted.revision == 3)
    #expect(smallCompacted.interactions[PostIdentity(postID: "small-new")] != nil)
    await cache.close()

    let reopened = try TimelineFileCache(root: root, policy: policy)
    let reopenedLarge = try hit(
      await reopened.read(query: largeQuery, owner: largeOwner, now: now))
    let reopenedSmall = try hit(
      await reopened.read(query: smallQuery, owner: smallOwner, now: now))
    #expect(reopenedLarge.posts.first?.viewer.fields[.liked] == true)
    #expect(reopenedSmall.posts.first?.viewer.fields[.liked] == true)
    await reopened.close()
  }

  @Test func supersededAuthorityAndLogoutNeverBypassAuthorizationOrPoisonState() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let authority = CredentialRevisionAuthority()
    let accountID = AccountID(userID: "auth-owner")
    let gen1 = AccountRef(id: accountID, sessionGeneration: 1)
    let gen2 = AccountRef(id: accountID, sessionGeneration: 2)
    let gen3 = AccountRef(id: accountID, sessionGeneration: 3)
    authority.record(account: gen1, revision: 1)

    let storeID = UUID()
    let seeded = try seedOverlayBase(
      root: root, account: accountID, interactionCount: 600, storeID: storeID)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let cacheDir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    var facts = ConfirmedFactsStore(
      directory: cacheDir, writer: AtomicCacheFile(),
      diagnostics: Diagnostics(category: .persistence), credentialAuthority: authority)
    try facts.ensureOverlay(owner: gen1)
    try facts.changeOverlay(
      owner: gen1, onMutated: {},
      { _ in
        .interaction(
          TimelineCacheOverlay.Interaction(
            action: .like,
            projection: TimelineCacheOverlay.compact(
              makeInteraction(
                account: accountID, postID: "gen1-post", likes: 9, storeID: storeID, revision: 601
              ).projection)))
      })
    #expect(facts.revision(for: accountID) == 601)
    #expect(FileManager.default.fileExists(atPath: seeded.journalFile.path))

    // Supersede gen1: both persistOverlay(durable: false) and changeOverlay must reject with
    // `.superseded` and leave in-memory state untouched.
    authority.advanceGeneration(gen2)
    #expect(throws: TimelineCacheError.superseded) {
      try facts.persistOverlay(owner: gen1, durable: false)
    }
    #expect(throws: TimelineCacheError.superseded) {
      try facts.changeOverlay(
        owner: gen1, onMutated: {},
        { _ in
          .deletion(PostIdentity(postID: "must-not-apply"))
        })
    }
    #expect(facts.revision(for: accountID) == 601)
    #expect(facts.overlay(for: accountID)?.deletedPosts.isEmpty == true)

    // Logout wipes partition; fresh re-login creates a clean new base durably.
    let cache = try TimelineFileCache(
      root: root, policy: policy, credentialAuthority: authority)
    authority.removeAccount(accountID)
    try await cache.clear(account: accountID)
    #expect(!FileManager.default.fileExists(atPath: seeded.overlayFile.path))

    authority.record(account: gen3, revision: 1)
    await cache.synchronizeAccount(gen3)
    let query = QueryIdentity(account: accountID, timeline: .bookmarks)
    let freshPage = try await makeArchive(
      owner: gen3, query: query,
      posts: [(id: "fresh-after-logout", likes: 1, body: "Fresh session", ownRepostOf: nil)])
    try await cache.write(
      freshPage, ticket: cache.prepareWrite(query: query, owner: gen3), now: now)
    #expect(FileManager.default.fileExists(atPath: seeded.overlayFile.path))
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    await cache.close()

    let reopened = try TimelineFileCache(
      root: root, policy: policy, credentialAuthority: authority)
    let loaded = try hit(await reopened.read(query: query, owner: gen3, now: now))
    #expect(loaded.posts.first?.post.id == PostIdentity(postID: "fresh-after-logout"))
    await reopened.close()
  }

  @Test func fastInPlaceAppendPreservesFailureRetentionAndConcurrentMonotonicRevisions()
    async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = AccountRef(id: AccountID(userID: "inplace-owner"), sessionGeneration: 1)
    let storeID = UUID()
    let seeded = try seedOverlayBase(
      root: root, account: owner.id, interactionCount: 600, storeID: storeID)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    // Repeated fast appends on a large base stay consistent in memory and across cold reopen.
    let cache = try TimelineFileCache(root: root, policy: policy)
    let query = QueryIdentity(account: owner.id, timeline: .bookmarks)
    let page = try await makeArchive(
      owner: owner, query: query,
      posts: [(id: "failed-append-post", likes: 1, body: "Body", ownRepostOf: nil)])
    try await cache.write(
      page, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    for step in 1...20 {
      try await cache.savePostInteraction(
        makeInteraction(
          account: owner.id, postID: "fast-post-\(step)", likes: step, storeID: storeID,
          revision: 600 + UInt64(step)),
        owner: owner)
    }
    #expect(try Data(contentsOf: seeded.overlayFile) == seeded.bytes)
    _ = try await cache.cleanup(now: now, force: true)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))

    // Simulate append failure on a large base with no existing journal: the fast append path must
    // retain the fact in memory and commit both revisions cleanly once storage recovers.
    try FileManager.default.createDirectory(
      at: seeded.journalFile, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) {
      try await cache.savePostInteraction(
        makeInteraction(
          account: owner.id, postID: "failed-append-post", likes: 2, liked: true,
          storeID: storeID, revision: 621),
        owner: owner)
    }
    let memoryRead = try hit(await cache.read(query: query, owner: owner, now: now))
    #expect(memoryRead.posts.first?.viewer.fields[.liked] == true)
    #expect(memoryRead.posts.first?.post.counts[.likes] == 2)

    // Remove the obstruction and confirm another fact; both retained and new revisions must persist.
    try FileManager.default.removeItem(at: seeded.journalFile)
    try await cache.savePostDeletion(PostIdentity(postID: "after-recovery"), owner: owner)
    await cache.close()

    // Two independent ConfirmedFactsStore instances sharing one directory must assign monotonic
    // revisions and never lose each other's confirmations.
    let cacheDir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    let diagnostics = Diagnostics(category: .persistence)
    var storeA = ConfirmedFactsStore(
      directory: cacheDir, writer: AtomicCacheFile(), diagnostics: diagnostics)
    var storeB = ConfirmedFactsStore(
      directory: cacheDir, writer: AtomicCacheFile(), diagnostics: diagnostics)
    try storeA.ensureOverlay(owner: owner)
    try storeB.ensureOverlay(owner: owner)
    let baseRev = storeA.revision(for: owner.id)
    #expect(baseRev == 622)
    #expect(storeB.revision(for: owner.id) == baseRev)

    try storeA.changeOverlay(
      owner: owner, onMutated: {},
      { _ in
        .deletion(PostIdentity(postID: "from-store-a"))
      })
    try storeB.changeOverlay(
      owner: owner, onMutated: {},
      { _ in
        .deletion(PostIdentity(postID: "from-store-b"))
      })
    #expect(storeA.revision(for: owner.id) == baseRev + 1)
    #expect(storeB.revision(for: owner.id) == baseRev + 2)

    // Store A persisting with stale stamps must refresh from disk instead of clobbering Store B.
    try storeA.persistOverlay(owner: owner, durable: false)
    #expect(storeA.revision(for: owner.id) == baseRev + 2)

    var verifier = ConfirmedFactsStore(
      directory: cacheDir, writer: AtomicCacheFile(), diagnostics: diagnostics)
    try verifier.ensureOverlay(owner: owner)
    let finalOverlay = try #require(verifier.overlay(for: owner.id))
    #expect(finalOverlay.revision == baseRev + 2)
    #expect(
      finalOverlay.interactions[PostIdentity(postID: "fast-post-20")]?.projection.post.counts[
        .likes] == 20)
    #expect(
      finalOverlay.interactions[PostIdentity(postID: "failed-append-post")]?.projection.post.counts[
        .likes] == 2)
    #expect(finalOverlay.deletedPosts.contains(PostIdentity(postID: "after-recovery")))
    #expect(finalOverlay.deletedPosts.contains(PostIdentity(postID: "from-store-a")))
    #expect(finalOverlay.deletedPosts.contains(PostIdentity(postID: "from-store-b")))
  }
}

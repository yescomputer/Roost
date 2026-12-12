import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

@Suite("TimelineFileCache async cleanup concurrency and safety")
struct TimelineCacheCleanupConcurrencyTests {
  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-cleanup-async-\(UUID().uuidString)", isDirectory: true)
  }

  private func makeArchive(
    query: QueryIdentity, owner: AccountRef, postID: String, entryID: String = "row",
    body: String = "Body text", now: Date, store: TimelineStore = TimelineStore()
  ) async throws -> (archive: TimelineArchive, store: TimelineStore, post: PostIdentity) {
    let post = PostIdentity(postID: postID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var patch = PostPatch(id: post)
    patch.content = .value(
      .plain(TextDocument(rawText: body, textRevision: "1", indexUnit: .unicodeScalar)))
    patch.counts = [.likes: .value(10)]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: entryID), sortIndex: "1",
      content: .item(.post(.present(post), repost: nil)))
    var entities = EntityDelta()
    entities.posts = [patch]
    entities.postViewers = [
      PostViewerPatch(account: owner.id, post: post, fields: [.liked: .value(false)])
    ]
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add([entry])], cursors: [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: now)
    let archive = try await store.archive(binding)
    return (archive, store, post)
  }

  private func writePage(
    _ archive: TimelineArchive, owner: AccountRef, to cache: TimelineFileCache, now: Date
  ) async throws {
    let ticket = try await cache.prepareWrite(query: archive.query, owner: owner)
    try await cache.write(archive, ticket: ticket, now: now)
  }

  private func requireHit(_ result: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let archive, _) = result else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return archive
  }

  @Test func recentReadCompletesWhileCleanupIsInFlight() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "async-reader"), sessionGeneration: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "page-a")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "page-b")
    let pageA = try await makeArchive(query: queryA, owner: owner, postID: "post-a", now: now)
    let pageB = try await makeArchive(query: queryB, owner: owner, postID: "post-b", now: now)
    try await writePage(pageA.archive, owner: owner, to: cache, now: now)
    try await writePage(pageB.archive, owner: owner, to: cache, now: now)

    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let cleanupFinished = Mutex(false)
    let cleanupTask = Task {
      let result = try await cache.cleanupForTesting(now: now, force: true) { step in
        if case .afterInspect = step {
          await gate.pauseOnce()
        }
      }
      cleanupFinished.withLock { $0 = true }
      return result
    }
    await gate.waitUntilPaused()

    // While cleanup is paused mid-flight off-actor, a cold disk read must complete immediately.
    let readArchive = try requireHit(await cache.read(query: queryB, owner: owner, now: now))
    #expect(readArchive.posts.first?.post.id == pageB.post)
    #expect(!cleanupFinished.withLock { $0 })

    gate.resume()
    let cleaned = try await cleanupTask.value
    #expect(cleanupFinished.withLock { $0 })
    #expect(cleaned.removedFiles == 0 && !cleaned.skipped)
    await cache.close()
  }

  @Test func singleUnrelatedInteractionDoesNotRewriteUntouchedPages() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "unrelated-like"), sessionGeneration: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "affected")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "untouched")
    let pageA = try await makeArchive(query: queryA, owner: owner, postID: "post-liked", now: now)
    let pageB = try await makeArchive(query: queryB, owner: owner, postID: "post-other", now: now)
    try await writePage(pageA.archive, owner: owner, to: cache, now: now)
    try await writePage(pageB.archive, owner: owner, to: cache, now: now)

    let pathA = try await cache.location(queryA)
    let pathB = try await cache.location(queryB)
    let beforeA = try TimelineViewportFile.ContentIdentity(
      pathA, maximumBytes: policy.maximumEntryBytes)
    let beforeB = try TimelineViewportFile.ContentIdentity(
      pathB, maximumBytes: policy.maximumEntryBytes)

    let confirmation = try #require(
      await pageA.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: pageA.post, account: owner
      ).0)
    try await cache.savePostInteraction(confirmation, owner: owner)

    let cleaned = try await cache.cleanup(now: now, force: true)
    #expect(cleaned.removedFiles == 0 && !cleaned.skipped)
    let afterA = try TimelineViewportFile.ContentIdentity(
      pathA, maximumBytes: policy.maximumEntryBytes)
    let afterB = try TimelineViewportFile.ContentIdentity(
      pathB, maximumBytes: policy.maximumEntryBytes)
    #expect(afterA != beforeA)
    #expect(afterB == beforeB)
    let journal = pathA.deletingLastPathComponent().appendingPathComponent("confirmations.journal")
    #expect(!FileManager.default.fileExists(atPath: journal.path))

    await cache.close()
    let reopened = try TimelineFileCache(root: root, policy: policy)
    let loadedA = try requireHit(await reopened.read(query: queryA, owner: owner, now: now))
    let loadedB = try requireHit(await reopened.read(query: queryB, owner: owner, now: now))
    #expect(loadedA.posts.first?.viewer.fields[.liked] == true)
    #expect(loadedB.posts.first?.post.id == pageB.post)
    await reopened.close()
  }

  @Test func concurrentRewriteAndViewportUpdateSurviveCleanupFoldAndEviction() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "rewrite-race"), sessionGeneration: 1)
    let seedPolicy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)
    let seed = try TimelineFileCache(root: root, policy: seedPolicy)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "older")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "newer")
    let pageA = try await makeArchive(
      query: queryA, owner: owner, postID: "post-a-v1", entryID: "row-v1",
      body: String(repeating: "A", count: 2_000), now: now)
    let pageB = try await makeArchive(
      query: queryB, owner: owner, postID: "post-b", entryID: "row-b",
      body: "Small newer page", now: now.addingTimeInterval(10))
    try await writePage(pageA.archive, owner: owner, to: seed, now: now)
    try await writePage(pageB.archive, owner: owner, to: seed, now: now.addingTimeInterval(10))
    let pathA = try await seed.location(queryA)
    let pathB = try await seed.location(queryB)
    let bytesB = try Data(contentsOf: pathB).count
    let overlayBytes = try Data(
      contentsOf: pathB.deletingLastPathComponent().appendingPathComponent("confirmations.overlay")
    ).count
    await seed.close()

    // Tight budget would evict the older `pageA` unless its concurrent rewrite protects it.
    let tightPolicy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: bytesB + overlayBytes + 256, maximumEntryBytes: 262_144, memoryEntries: 8)
    let cache = try TimelineFileCache(root: root, policy: tightPolicy)
    let confirmation = try #require(
      await pageA.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: pageA.post, account: owner
      ).0)
    try await cache.savePostInteraction(confirmation, owner: owner)

    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let cleanupTask = Task {
      try await cache.cleanupForTesting(now: now.addingTimeInterval(20), force: true) { step in
        if case .afterFold(let url) = step, url.lastPathComponent == pathA.lastPathComponent {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()

    // Replace `pageA` and update its viewport while cleanup holds the stale fold.
    let replacement = try await makeArchive(
      query: queryA, owner: owner, postID: "post-a-v2", entryID: "row-v2",
      body: "Fresh replacement", now: now.addingTimeInterval(20))
    try await writePage(
      replacement.archive, owner: owner, to: cache, now: now.addingTimeInterval(20))
    let anchor = ViewportAnchor(entryID: "row-v2", offset: 42)
    try await cache.updateViewport(anchor, query: queryA, owner: owner)

    gate.resume()
    _ = try await cleanupTask.value
    await cache.close()

    let cold = try TimelineFileCache(root: root, policy: seedPolicy)
    let loaded = try requireHit(
      await cold.read(query: queryA, owner: owner, now: now.addingTimeInterval(20)))
    #expect(loaded.posts.first?.post.id == PostIdentity(postID: "post-a-v2"))
    #expect(loaded.viewport == anchor)
    await cold.close()
  }

  @Test func concurrentAccountClearDoesNotRecreateOverlayOrClobberFreshWrite() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "clear-race"), sessionGeneration: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)
    let query = QueryIdentity(account: owner.id, timeline: .home)

    // 1. Clear during fold must not recreate the removed account's partition or overlay.
    let root1 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root1) }
    let cache1 = try TimelineFileCache(root: root1, policy: policy)
    let page1 = try await makeArchive(query: query, owner: owner, postID: "old-post", now: now)
    try await writePage(page1.archive, owner: owner, to: cache1, now: now)
    let like1 = try #require(
      await page1.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: page1.post, account: owner
      ).0)
    try await cache1.savePostInteraction(like1, owner: owner)
    let folder1 = try await cache1.location(query).deletingLastPathComponent()

    let gate1 = TimelineCachePauseGate()
    defer { gate1.resume() }
    let task1 = Task {
      try await cache1.cleanupForTesting(now: now, force: true) { step in
        if case .afterFold = step { await gate1.pauseOnce() }
      }
    }
    await gate1.waitUntilPaused()
    try await cache1.clear(account: owner.id)
    gate1.resume()
    _ = try await task1.value
    #expect(!FileManager.default.fileExists(atPath: folder1.path))
    await cache1.close()

    // 2. Clear + immediate fresh write during inspect must preserve the new page intact.
    let root2 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root2) }
    let cache2 = try TimelineFileCache(root: root2, policy: policy)
    let page2 = try await makeArchive(query: query, owner: owner, postID: "stale-post", now: now)
    try await writePage(page2.archive, owner: owner, to: cache2, now: now)

    let gate2 = TimelineCachePauseGate()
    defer { gate2.resume() }
    let task2 = Task {
      try await cache2.cleanupForTesting(now: now.addingTimeInterval(4000), force: true) { step in
        if case .afterInspect = step { await gate2.pauseOnce() }
      }
    }
    await gate2.waitUntilPaused()
    try await cache2.clear(account: owner.id)
    let fresh = try await makeArchive(
      query: query, owner: owner, postID: "fresh-post", now: now.addingTimeInterval(4000))
    try await writePage(fresh.archive, owner: owner, to: cache2, now: now.addingTimeInterval(4000))
    gate2.resume()
    _ = try await task2.value
    await cache2.close()

    let cold2 = try TimelineFileCache(root: root2, policy: policy)
    let loaded = try requireHit(
      await cold2.read(query: query, owner: owner, now: now.addingTimeInterval(4000)))
    #expect(loaded.posts.first?.post.id == PostIdentity(postID: "fresh-post"))
    await cold2.close()
  }

  @Test func concurrentCredentialInvalidationDoesNotRewriteRemovedOverlayOrOverwriteNewSession()
    async throws
  {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let account = AccountID(userID: "cred-race")
    let gen1 = AccountRef(id: account, sessionGeneration: 1)
    let gen2 = AccountRef(id: account, sessionGeneration: 2)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)
    let query = QueryIdentity(account: account, timeline: .home)

    // 1. Account removal + disk wipe during cleanup must never rewrite overlay for removed account.
    let root1 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root1) }
    let auth1 = CredentialRevisionAuthority()
    auth1.record(account: gen1, revision: 1)
    let cache1 = try TimelineFileCache(root: root1, policy: policy, credentialAuthority: auth1)
    await cache1.synchronizeAccount(gen1)
    let page1 = try await makeArchive(query: query, owner: gen1, postID: "gen1-post", now: now)
    try await writePage(page1.archive, owner: gen1, to: cache1, now: now)
    let like1 = try #require(
      await page1.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: page1.post, account: gen1
      ).0)
    try await cache1.savePostInteraction(like1, owner: gen1)
    let folder1 = try await cache1.location(query).deletingLastPathComponent()

    let gate1 = TimelineCachePauseGate()
    defer { gate1.resume() }
    let task1 = Task {
      try await cache1.cleanupForTesting(now: now, force: true) { step in
        if case .afterFold = step { await gate1.pauseOnce() }
      }
    }
    await gate1.waitUntilPaused()
    auth1.removeAccount(account)
    try TimelineFileCache.removeAccountDirectoryOnDisk(root: root1, account: account)
    gate1.resume()
    _ = try await task1.value
    #expect(!FileManager.default.fileExists(atPath: folder1.path))
    await cache1.close()

    // 2. Removal + re-login with gen2 + new write during cleanup must keep gen2's page intact.
    let root2 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root2) }
    let auth2 = CredentialRevisionAuthority()
    auth2.record(account: gen1, revision: 1)
    let cache2 = try TimelineFileCache(root: root2, policy: policy, credentialAuthority: auth2)
    await cache2.synchronizeAccount(gen1)
    let page2 = try await makeArchive(query: query, owner: gen1, postID: "gen1-old", now: now)
    try await writePage(page2.archive, owner: gen1, to: cache2, now: now)
    let like2 = try #require(
      await page2.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: page2.post, account: gen1
      ).0)
    try await cache2.savePostInteraction(like2, owner: gen1)

    let gate2 = TimelineCachePauseGate()
    defer { gate2.resume() }
    let task2 = Task {
      try await cache2.cleanupForTesting(now: now, force: true) { step in
        if case .afterFold = step { await gate2.pauseOnce() }
      }
    }
    await gate2.waitUntilPaused()
    auth2.removeAccount(account)
    try TimelineFileCache.removeAccountDirectoryOnDisk(root: root2, account: account)
    auth2.record(account: gen2, revision: 1)
    await cache2.synchronizeAccount(gen2)
    let pageGen2 = try await makeArchive(query: query, owner: gen2, postID: "gen2-new", now: now)
    try await writePage(pageGen2.archive, owner: gen2, to: cache2, now: now)
    gate2.resume()
    _ = try await task2.value
    await cache2.close()

    let cold2 = try TimelineFileCache(root: root2, policy: policy)
    await cold2.synchronizeAccount(gen2)
    let loaded = try requireHit(await cold2.read(query: query, owner: gen2, now: now))
    #expect(loaded.posts.first?.post.id == PostIdentity(postID: "gen2-new"))
    await cold2.close()
  }

  @Test func concurrentOverlayMutationDuringFoldAppliesLatestDeletion() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "overlay-race"), sessionGeneration: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let page = try await makeArchive(
      query: query, owner: owner, postID: "post-delete", body: "SENSITIVE_BODY", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)
    let like = try #require(
      await page.store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: page.post, account: owner
      ).0)
    try await cache.savePostInteraction(like, owner: owner)

    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let cleanupTask = Task {
      try await cache.cleanupForTesting(now: now, force: true) { step in
        if case .afterFold = step { await gate.pauseOnce() }
      }
    }
    await gate.waitUntilPaused()
    // Confirm deletion while the pre-deletion fold is paused off-actor.
    try await cache.savePostDeletion(page.post, owner: owner)
    gate.resume()
    _ = try await cleanupTask.value

    let path = try await cache.location(query)
    #expect(!String(decoding: try Data(contentsOf: path), as: UTF8.self).contains("SENSITIVE_BODY"))
    await cache.close()
    let cold = try TimelineFileCache(root: root, policy: policy)
    let loaded = try requireHit(await cold.read(query: query, owner: owner, now: now))
    #expect(loaded.deletedPosts == [page.post])
    await cold.close()
  }

  @Test func reentrantCleanupCloseAndMidwayCancellationMaintainConsistency() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "reentrant-cancel"), sessionGeneration: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 100, cleanupInterval: 60,
      byteCapacity: 1_048_576, maximumEntryBytes: 262_144, memoryEntries: 8)

    // 1. Reentrant cleanup serializes; a non-forced second pass skips after the first finishes.
    let root1 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root1) }
    let cache1 = try TimelineFileCache(root: root1, policy: policy)
    let query1 = QueryIdentity(account: owner.id, timeline: .home)
    let page1 = try await makeArchive(query: query1, owner: owner, postID: "p1", now: now)
    try await writePage(page1.archive, owner: owner, to: cache1, now: now)

    let gate1 = TimelineCachePauseGate()
    defer { gate1.resume() }
    let firstCleanup = Task {
      try await cache1.cleanupForTesting(now: now, force: false) { step in
        if case .afterInspect = step { await gate1.pauseOnce() }
      }
    }
    await gate1.waitUntilPaused()
    let secondCleanup = Task {
      try await cache1.cleanup(now: now.addingTimeInterval(1), force: false)
    }
    while await !cache1.hasCleanupWaiters {
      await Task.yield()
    }
    gate1.resume()
    let firstResult = try await firstCleanup.value
    let secondResult = try await secondCleanup.value
    #expect(!firstResult.skipped)
    #expect(secondResult.skipped)

    // 2. Closing mid-cleanup causes the in-flight pass to throw `.superseded`.
    let gate2 = TimelineCachePauseGate()
    defer { gate2.resume() }
    let closingCleanup = Task {
      try await cache1.cleanupForTesting(now: now, force: true) { step in
        if case .afterInspect = step { await gate2.pauseOnce() }
      }
    }
    await gate2.waitUntilPaused()
    await cache1.close()
    gate2.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await closingCleanup.value
    }

    // 3. Mid-way cancellation invalidates already-removed pages in memory and stays retryable.
    let root3 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root3) }
    let cache3 = try TimelineFileCache(root: root3, policy: policy)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "exp-a")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "exp-b")
    let expA = try await makeArchive(query: queryA, owner: owner, postID: "exp-a", now: now)
    let expB = try await makeArchive(query: queryB, owner: owner, postID: "exp-b", now: now)
    try await writePage(expA.archive, owner: owner, to: cache3, now: now)
    try await writePage(expB.archive, owner: owner, to: cache3, now: now)
    let pathA = try await cache3.location(queryA)

    let gate3 = TimelineCachePauseGate()
    defer { gate3.resume() }
    let firstInspected = Mutex<URL?>(nil)
    let expiredNow = now.addingTimeInterval(200)
    let cancellingCleanup = Task {
      try await cache3.cleanupForTesting(now: expiredNow, force: false) { step in
        guard case .afterInspect(let url) = step else { return }
        let isSecond = firstInspected.withLock { value -> Bool in
          if value == nil {
            value = url
            return false
          }
          return true
        }
        if isSecond {
          await gate3.pauseOnce()
        }
      }
    }
    await gate3.waitUntilPaused()
    cancellingCleanup.cancel()
    gate3.resume()
    await #expect(throws: CancellationError.self) {
      _ = try await cancellingCleanup.value
    }

    let firstQuery =
      firstInspected.withLock { $0?.lastPathComponent == pathA.lastPathComponent }
      ? queryA : queryB
    let remainingQuery = firstQuery == queryA ? queryB : queryA
    guard case .miss(.absent) = try await cache3.read(query: firstQuery, owner: owner, now: now)
    else {
      Issue.record("Already-removed page must be invalidated from memory even after cancellation")
      return
    }
    // `lastCleanup` was not advanced on cancellation, so a non-forced retry cleans the rest.
    let retried = try await cache3.cleanup(now: expiredNow, force: false)
    #expect(!retried.skipped && retried.removedFiles == 1)
    guard
      case .miss(.absent) = try await cache3.read(query: remainingQuery, owner: owner, now: now)
    else {
      Issue.record("Retried cleanup must remove and invalidate the remaining expired page")
      return
    }
    await cache3.close()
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

  private func seedLargeOverlayBase(
    root: URL, account: AccountID, interactionCount: Int = 600, storeID: UUID = UUID()
  ) throws -> (folder: URL, overlayFile: URL, journalFile: URL, bytes: Data, revision: UInt64) {
    let cacheDir = root.appendingPathComponent("roost-timelines-v1", isDirectory: true)
    let folder = cacheDir.appendingPathComponent(
      try Data.sortedJSON(account).sha256Hex, isDirectory: true)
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
    return (folder, overlayFile, journalFile, data, overlay.revision)
  }

  private func makeDirtyArchive(
    query: QueryIdentity, owner: AccountRef, now: Date
  ) async throws -> TimelineArchive {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let seededPost = PostIdentity(postID: "seeded-post-0")
    let repostPost = PostIdentity(postID: "outer-repost")
    var seededPatch = PostPatch(id: seededPost)
    seededPatch.counts[.likes] = .value(999)
    seededPatch.content = .value(
      .plain(
        TextDocument(
          rawText: "Updated server count", textRevision: "2", indexUnit: .unicodeScalar)))
    var repostPatch = PostPatch(id: repostPost)
    repostPatch.author = .value(UserIdentity(userID: owner.id.userID))
    repostPatch.repost = .value(.present(PostIdentity(postID: "original-post")))
    repostPatch.counts[.likes] = .value(2)
    repostPatch.content = .value(
      .plain(TextDocument(rawText: "Own repost", textRevision: "1", indexUnit: .unicodeScalar)))
    var delta = EntityDelta()
    delta.posts = [seededPatch, repostPatch]
    delta.postViewers = [
      PostViewerPatch(account: owner.id, post: seededPost, fields: [.liked: .value(true)]),
      PostViewerPatch(account: owner.id, post: repostPost, fields: [.liked: .value(false)]),
    ]
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-seeded"), sortIndex: "2",
        content: .item(.post(.present(seededPost), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-repost"), sortIndex: "1",
        content: .item(.post(.present(repostPost), repost: nil))),
    ]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: now)
    return try await store.archive(binding)
  }

  @Test func foregroundReadCompletesWhileLargeOverlayEncodesOffActorDuringCleanup() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "large-encode-read"), sessionGeneration: 1)
    let storeID = UUID()
    let seeded = try seedLargeOverlayBase(root: root, account: owner.id, storeID: storeID)
    #expect(seeded.bytes.count >= ConfirmedFactsStore.deferredCompactionMinimumBaseBytes)

    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 16 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 8)
    let syncs = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let page = try await makeArchive(query: query, owner: owner, postID: "live-post", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)
    try await cache.savePostInteraction(
      makeInteraction(
        account: owner.id, postID: "live-post", likes: 11, liked: true,
        storeID: storeID, revision: seeded.revision + 1),
      owner: owner)
    #expect(FileManager.default.fileExists(atPath: seeded.journalFile.path))
    #expect(syncs.withLock { $0 } == 0)

    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let cleanupFinished = Mutex(false)
    let cleanupTask = Task {
      let result = try await cache.cleanupForTesting(now: now, force: false) { step in
        if case .afterOverlayEncode(let account) = step, account == owner.id {
          await gate.pauseOnce()
        }
      }
      cleanupFinished.withLock { $0 = true }
      return result
    }
    await gate.waitUntilPaused()

    // Foreground read must complete without waiting behind off-actor large overlay encoding.
    let duringEncode = try requireHit(await cache.read(query: query, owner: owner, now: now))
    #expect(duringEncode.posts.first?.viewer.fields[.liked] == true)
    #expect(duringEncode.posts.first?.post.counts[.likes] == 11)
    #expect(!cleanupFinished.withLock { $0 })

    gate.resume()
    let cleaned = try await cleanupTask.value
    #expect(cleanupFinished.withLock { $0 })
    #expect(cleaned.removedFiles == 0 && !cleaned.skipped)
    #expect(syncs.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))

    // Second forced cleanup with no changes must not re-encode or re-sync the overlay.
    let secondEncodes = Mutex(0)
    let second = try await cache.cleanupForTesting(now: now, force: true) { step in
      if case .afterOverlayEncode = step {
        secondEncodes.withLock { $0 += 1 }
      }
    }
    #expect(second.removedFiles == 0 && !second.skipped)
    #expect(secondEncodes.withLock { $0 } == 0)
    #expect(syncs.withLock { $0 } == 1)
    await cache.close()

    let cold = try TimelineFileCache(root: root, policy: policy)
    let reopened = try requireHit(await cold.read(query: query, owner: owner, now: now))
    #expect(reopened.posts.first?.viewer.fields[.liked] == true)
    #expect(reopened.posts.first?.post.counts[.likes] == 11)
    let compacted = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(compacted.revision == seeded.revision + 1)
    #expect(compacted.interactions.count == 601)
    await cold.close()
  }

  @Test func concurrentWritesAndExternalJournalDuringOffActorOverlayEncodeArePreserved()
    async throws
  {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 16 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 8)

    // 1. Concurrent confirmed deletion appended to journal while encoding must trigger retry.
    let root1 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root1) }
    let owner1 = AccountRef(id: AccountID(userID: "encode-race-delete"), sessionGeneration: 1)
    let storeID1 = UUID()
    let seeded1 = try seedLargeOverlayBase(root: root1, account: owner1.id, storeID: storeID1)
    let syncs1 = Mutex(0)
    let cache1 = try TimelineFileCache(
      root: root1, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs1.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query1 = QueryIdentity(account: owner1.id, timeline: .home)
    let page1 = try await makeArchive(
      query: query1, owner: owner1, postID: "live-post", body: "DELETE_ME_BODY", now: now)
    try await writePage(page1.archive, owner: owner1, to: cache1, now: now)
    try await cache1.savePostInteraction(
      makeInteraction(
        account: owner1.id, postID: "live-post", likes: 11, liked: true,
        storeID: storeID1, revision: seeded1.revision + 1),
      owner: owner1)

    let gate1 = TimelineCachePauseGate()
    defer { gate1.resume() }
    let encodes1 = Mutex(0)
    let task1 = Task {
      try await cache1.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner1.id {
          encodes1.withLock { $0 += 1 }
          await gate1.pauseOnce()
        }
      }
    }
    await gate1.waitUntilPaused()
    try await cache1.savePostDeletion(page1.post, owner: owner1)
    gate1.resume()
    _ = try await task1.value
    #expect(encodes1.withLock { $0 } == 2)
    #expect(syncs1.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded1.journalFile.path))
    await cache1.close()

    let compacted1 = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded1.overlayFile))
    #expect(compacted1.revision == seeded1.revision + 2)
    #expect(compacted1.deletedPosts == [page1.post])
    #expect(compacted1.interactions.count == 601)
    let cold1 = try TimelineFileCache(root: root1, policy: policy)
    let loaded1 = try requireHit(await cold1.read(query: query1, owner: owner1, now: now))
    #expect(loaded1.deletedPosts == [page1.post])
    #expect(loaded1.posts.first?.post.content == nil)
    await cold1.close()

    // 2. Concurrent page write that dirties stored overlay fields via `observe` must not be lost.
    let root2 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root2) }
    let owner2 = AccountRef(id: AccountID(userID: "encode-race-observe"), sessionGeneration: 1)
    let storeID2 = UUID()
    let seeded2 = try seedLargeOverlayBase(root: root2, account: owner2.id, storeID: storeID2)
    let cache2 = try TimelineFileCache(root: root2, policy: policy)
    let query2 = QueryIdentity(account: owner2.id, timeline: .home)
    let dirtyQuery2 = QueryIdentity(account: owner2.id, timeline: .bookmarks)
    let page2 = try await makeArchive(query: query2, owner: owner2, postID: "live-post", now: now)
    try await writePage(page2.archive, owner: owner2, to: cache2, now: now)
    try await cache2.savePostInteraction(
      makeInteraction(
        account: owner2.id, postID: "live-post", likes: 12, liked: true,
        storeID: storeID2, revision: seeded2.revision + 1),
      owner: owner2)

    let gate2 = TimelineCachePauseGate()
    defer { gate2.resume() }
    let task2 = Task {
      try await cache2.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner2.id {
          await gate2.pauseOnce()
        }
      }
    }
    await gate2.waitUntilPaused()
    let dirtyArchive = try await makeDirtyArchive(query: dirtyQuery2, owner: owner2, now: now)
    try await writePage(dirtyArchive, owner: owner2, to: cache2, now: now)
    gate2.resume()
    _ = try await task2.value
    #expect(!FileManager.default.fileExists(atPath: seeded2.journalFile.path))
    await cache2.close()

    let compacted2 = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded2.overlayFile))
    #expect(compacted2.revision == seeded2.revision + 1)
    #expect(
      compacted2.interactions[PostIdentity(postID: "live-post")]?.projection.post.counts[.likes]
        == 12)
    #expect(
      compacted2.interactions[PostIdentity(postID: "seeded-post-0")]?.projection.post.counts[.likes]
        == 999)
    #expect(
      compacted2.ownReposts[PostIdentity(postID: "original-post")]
        == [PostIdentity(postID: "outer-repost")])

    // 3. Cross-instance CAS: external store appending to journal during encode must not be swallowed.
    let root3 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root3) }
    let owner3 = AccountRef(id: AccountID(userID: "encode-race-external"), sessionGeneration: 1)
    let storeID3 = UUID()
    let seeded3 = try seedLargeOverlayBase(root: root3, account: owner3.id, storeID: storeID3)
    let cache3 = try TimelineFileCache(root: root3, policy: policy)
    let query3 = QueryIdentity(account: owner3.id, timeline: .home)
    let page3 = try await makeArchive(query: query3, owner: owner3, postID: "live-post", now: now)
    try await writePage(page3.archive, owner: owner3, to: cache3, now: now)
    try await cache3.savePostInteraction(
      makeInteraction(
        account: owner3.id, postID: "live-post", likes: 13, liked: true,
        storeID: storeID3, revision: seeded3.revision + 1),
      owner: owner3)

    let gate3 = TimelineCachePauseGate()
    defer { gate3.resume() }
    let encodes3 = Mutex(0)
    let task3 = Task {
      try await cache3.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner3.id {
          encodes3.withLock { $0 += 1 }
          await gate3.pauseOnce()
        }
      }
    }
    await gate3.waitUntilPaused()
    var externalStore = ConfirmedFactsStore(
      directory: root3.appendingPathComponent("roost-timelines-v1", isDirectory: true),
      writer: AtomicCacheFile(), diagnostics: Diagnostics(category: .persistence))
    try externalStore.ensureOverlay(owner: owner3)
    let externalDeleted = PostIdentity(postID: "external-during-encode")
    try externalStore.changeOverlay(
      owner: owner3, onMutated: {},
      { _ in
        .deletion(externalDeleted)
      })
    gate3.resume()
    _ = try await task3.value
    #expect(encodes3.withLock { $0 } == 2)
    #expect(!FileManager.default.fileExists(atPath: seeded3.journalFile.path))
    await cache3.close()

    let compacted3 = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded3.overlayFile))
    #expect(compacted3.revision == seeded3.revision + 2)
    #expect(compacted3.deletedPosts.contains(externalDeleted))
    #expect(
      compacted3.interactions[PostIdentity(postID: "live-post")]?.projection.post.counts[.likes]
        == 13)
  }

  @Test func clearRetainCloseCancelAndCredentialSwitchDuringOffActorOverlayEncode() async throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 16 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 8)

    // 1. Account clear during encode must not recreate the removed partition.
    let root1 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root1) }
    let owner1 = AccountRef(id: AccountID(userID: "encode-clear"), sessionGeneration: 1)
    let storeID1 = UUID()
    let seeded1 = try seedLargeOverlayBase(root: root1, account: owner1.id, storeID: storeID1)
    let cache1 = try TimelineFileCache(root: root1, policy: policy)
    let query1 = QueryIdentity(account: owner1.id, timeline: .home)
    let page1 = try await makeArchive(query: query1, owner: owner1, postID: "p1", now: now)
    try await writePage(page1.archive, owner: owner1, to: cache1, now: now)
    try await cache1.savePostInteraction(
      makeInteraction(
        account: owner1.id, postID: "p1", likes: 11, storeID: storeID1,
        revision: seeded1.revision + 1),
      owner: owner1)

    let gate1 = TimelineCachePauseGate()
    defer { gate1.resume() }
    let task1 = Task {
      try await cache1.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner1.id {
          await gate1.pauseOnce()
        }
      }
    }
    await gate1.waitUntilPaused()
    try await cache1.clear(account: owner1.id)
    gate1.resume()
    _ = try await task1.value
    #expect(!FileManager.default.fileExists(atPath: seeded1.folder.path))
    await cache1.close()

    // 2. retainAccounts dropping the account during encode must not recreate the partition.
    let root2 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root2) }
    let owner2 = AccountRef(id: AccountID(userID: "encode-retain"), sessionGeneration: 1)
    let storeID2 = UUID()
    let seeded2 = try seedLargeOverlayBase(root: root2, account: owner2.id, storeID: storeID2)
    let cache2 = try TimelineFileCache(root: root2, policy: policy)
    let query2 = QueryIdentity(account: owner2.id, timeline: .home)
    let page2 = try await makeArchive(query: query2, owner: owner2, postID: "p2", now: now)
    try await writePage(page2.archive, owner: owner2, to: cache2, now: now)
    try await cache2.savePostInteraction(
      makeInteraction(
        account: owner2.id, postID: "p2", likes: 11, storeID: storeID2,
        revision: seeded2.revision + 1),
      owner: owner2)

    let gate2 = TimelineCachePauseGate()
    defer { gate2.resume() }
    let task2 = Task {
      try await cache2.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner2.id {
          await gate2.pauseOnce()
        }
      }
    }
    await gate2.waitUntilPaused()
    try await cache2.retainAccounts([])
    gate2.resume()
    _ = try await task2.value
    #expect(!FileManager.default.fileExists(atPath: seeded2.folder.path))
    await cache2.close()

    // 3. Removal + generation switch during encode must never overwrite the new session's overlay.
    let root3 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root3) }
    let account3 = AccountID(userID: "encode-cred-switch")
    let gen1 = AccountRef(id: account3, sessionGeneration: 1)
    let gen2 = AccountRef(id: account3, sessionGeneration: 2)
    let auth3 = CredentialRevisionAuthority()
    auth3.record(account: gen1, revision: 1)
    let storeID3 = UUID()
    let seeded3 = try seedLargeOverlayBase(root: root3, account: account3, storeID: storeID3)
    let cache3 = try TimelineFileCache(root: root3, policy: policy, credentialAuthority: auth3)
    await cache3.synchronizeAccount(gen1)
    let query3 = QueryIdentity(account: account3, timeline: .home)
    let page3 = try await makeArchive(query: query3, owner: gen1, postID: "gen1-p", now: now)
    try await writePage(page3.archive, owner: gen1, to: cache3, now: now)
    try await cache3.savePostInteraction(
      makeInteraction(
        account: account3, postID: "gen1-p", likes: 11, storeID: storeID3,
        revision: seeded3.revision + 1),
      owner: gen1)

    let gate3 = TimelineCachePauseGate()
    defer { gate3.resume() }
    let task3 = Task {
      try await cache3.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == account3 {
          await gate3.pauseOnce()
        }
      }
    }
    await gate3.waitUntilPaused()
    auth3.removeAccount(account3)
    try TimelineFileCache.removeAccountDirectoryOnDisk(root: root3, account: account3)
    auth3.record(account: gen2, revision: 1)
    await cache3.synchronizeAccount(gen2)
    let pageGen2 = try await makeArchive(query: query3, owner: gen2, postID: "gen2-p", now: now)
    try await writePage(pageGen2.archive, owner: gen2, to: cache3, now: now)
    gate3.resume()
    _ = try await task3.value
    await cache3.close()

    let overlayGen2 = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded3.overlayFile))
    #expect(overlayGen2.revision == 0)
    #expect(overlayGen2.interactions.isEmpty)

    // 4. Closing during encode must throw `.superseded` and leave the journal intact.
    let root4 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root4) }
    let owner4 = AccountRef(id: AccountID(userID: "encode-close"), sessionGeneration: 1)
    let storeID4 = UUID()
    let seeded4 = try seedLargeOverlayBase(root: root4, account: owner4.id, storeID: storeID4)
    let syncs4 = Mutex(0)
    let cache4 = try TimelineFileCache(
      root: root4, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs4.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query4 = QueryIdentity(account: owner4.id, timeline: .home)
    let page4 = try await makeArchive(query: query4, owner: owner4, postID: "p4", now: now)
    try await writePage(page4.archive, owner: owner4, to: cache4, now: now)
    try await cache4.savePostInteraction(
      makeInteraction(
        account: owner4.id, postID: "p4", likes: 11, storeID: storeID4,
        revision: seeded4.revision + 1),
      owner: owner4)

    let gate4 = TimelineCachePauseGate()
    defer { gate4.resume() }
    let task4 = Task {
      try await cache4.cleanupForTesting(now: now, force: true) { step in
        if case .afterOverlayEncode(let account) = step, account == owner4.id {
          await gate4.pauseOnce()
        }
      }
    }
    await gate4.waitUntilPaused()
    await cache4.close()
    gate4.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await task4.value
    }
    #expect(syncs4.withLock { $0 } == 0)
    #expect(FileManager.default.fileExists(atPath: seeded4.journalFile.path))

    // 5. Cancellation during encode must throw `CancellationError` and remain retryable.
    let root5 = makeRoot()
    defer { try? FileManager.default.removeItem(at: root5) }
    let owner5 = AccountRef(id: AccountID(userID: "encode-cancel"), sessionGeneration: 1)
    let storeID5 = UUID()
    let seeded5 = try seedLargeOverlayBase(root: root5, account: owner5.id, storeID: storeID5)
    let syncs5 = Mutex(0)
    let cache5 = try TimelineFileCache(
      root: root5, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs5.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query5 = QueryIdentity(account: owner5.id, timeline: .home)
    let page5 = try await makeArchive(query: query5, owner: owner5, postID: "p5", now: now)
    try await writePage(page5.archive, owner: owner5, to: cache5, now: now)
    try await cache5.savePostInteraction(
      makeInteraction(
        account: owner5.id, postID: "p5", likes: 11, storeID: storeID5,
        revision: seeded5.revision + 1),
      owner: owner5)

    let gate5 = TimelineCachePauseGate()
    defer { gate5.resume() }
    let task5 = Task {
      try await cache5.cleanupForTesting(now: now, force: false) { step in
        if case .afterOverlayEncode(let account) = step, account == owner5.id {
          await gate5.pauseOnce()
        }
      }
    }
    await gate5.waitUntilPaused()
    task5.cancel()
    gate5.resume()
    await #expect(throws: CancellationError.self) {
      _ = try await task5.value
    }
    #expect(syncs5.withLock { $0 } == 0)
    #expect(FileManager.default.fileExists(atPath: seeded5.journalFile.path))

    let retried = try await cache5.cleanup(now: now, force: false)
    #expect(!retried.skipped)
    #expect(syncs5.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded5.journalFile.path))
    await cache5.close()
  }

  @Test func pendingOverlayWriteRetriesDurablyThroughOffActorCleanupEncode() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "encode-pending-retry"), sessionGeneration: 1)
    let seeded = try seedLargeOverlayBase(root: root, account: owner.id)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 16 * 1_024 * 1_024, maximumEntryBytes: 8 * 1_024 * 1_024, memoryEntries: 8)
    let syncs = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        syncs.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let page = try await makeArchive(
      query: query, owner: owner, postID: "pending-delete", body: "MUST_ERASE", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)

    // Obstruct journal creation so `savePostDeletion` retains the confirmation in memory.
    try FileManager.default.createDirectory(
      at: seeded.journalFile, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) {
      try await cache.savePostDeletion(page.post, owner: owner)
    }
    try FileManager.default.removeItem(at: seeded.journalFile)

    let encodes = Mutex(0)
    let cleaned = try await cache.cleanupForTesting(now: now, force: false) { step in
      if case .afterOverlayEncode(let account) = step, account == owner.id {
        encodes.withLock { $0 += 1 }
      }
    }
    #expect(!cleaned.skipped)
    #expect(encodes.withLock { $0 } == 1)
    #expect(syncs.withLock { $0 } == 1)
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    await cache.close()

    let compacted = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(compacted.revision == seeded.revision + 1)
    #expect(compacted.deletedPosts == [page.post])
    let cold = try TimelineFileCache(root: root, policy: policy)
    let loaded = try requireHit(await cold.read(query: query, owner: owner, now: now))
    #expect(loaded.deletedPosts == [page.post])
    #expect(loaded.posts.first?.post.content == nil)
    await cold.close()
  }

  @Test func repeatedConfirmationRacesLeaveCompactionImmediatelyRetryable() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "busy-compaction"), sessionGeneration: 1)
    let seeded = try seedLargeOverlayBase(root: root, account: owner.id)
    let cache = try TimelineFileCache(root: root)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let page = try await makeArchive(query: query, owner: owner, postID: "kept", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)
    try await cache.savePostDeletion(PostIdentity(postID: "before"), owner: owner)
    let races = Mutex(0)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.cleanupForTesting(now: now, force: false) { step in
        guard case .afterOverlayEncode = step else { return }
        let index = races.withLock { count in
          count += 1
          return count
        }
        do {
          try await cache.savePostDeletion(PostIdentity(postID: "during-\(index)"), owner: owner)
        } catch {
          Issue.record(error)
        }
      }
    }
    let count = races.withLock { $0 }
    #expect(count > 1)
    #expect(FileManager.default.fileExists(atPath: seeded.journalFile.path))
    let retry = try await cache.cleanup(now: now)
    #expect(!retry.skipped)
    let overlay = try JSONDecoder().decode(
      TimelineCacheOverlay.self, from: Data(contentsOf: seeded.overlayFile))
    #expect(overlay.deletedPosts.contains(PostIdentity(postID: "before")))
    #expect(overlay.deletedPosts.contains(PostIdentity(postID: "during-\(count)")))
    #expect(!FileManager.default.fileExists(atPath: seeded.journalFile.path))
    await cache.close()
  }
}

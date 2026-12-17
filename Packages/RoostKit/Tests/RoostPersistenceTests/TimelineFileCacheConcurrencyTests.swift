import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

final class TimelineCachePauseGate: Sendable {
  private let entered = AsyncStream<Void>.makeStream()
  private let release = AsyncStream<Void>.makeStream()
  private let tripped = Mutex(false)

  func pauseOnce() async {
    let shouldPause = tripped.withLock { value -> Bool in
      if value { return false }
      value = true
      return true
    }
    guard shouldPause else { return }
    entered.continuation.yield(())
    var iterator = release.stream.makeAsyncIterator()
    _ = await iterator.next()
  }

  func waitUntilPaused() async {
    var iterator = entered.stream.makeAsyncIterator()
    _ = await iterator.next()
  }

  func resume() {
    release.continuation.yield(())
    release.continuation.finish()
  }
}

private final class UncancellablePauseGate: Sendable {
  private struct State: Sendable {
    var tripped = false
    var resumed = false
    var continuation: CheckedContinuation<Void, Never>?
  }

  private let entered = AsyncStream<Void>.makeStream()
  private let state = Mutex(State())

  func pauseOnce() async {
    let shouldPause = state.withLock { value -> Bool in
      if value.tripped { return false }
      value.tripped = true
      return true
    }
    guard shouldPause else { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let resumeNow = state.withLock { value -> Bool in
        if value.resumed { return true }
        value.continuation = continuation
        return false
      }
      entered.continuation.yield(())
      if resumeNow {
        continuation.resume()
      }
    }
  }

  func waitUntilPaused() async {
    var iterator = entered.stream.makeAsyncIterator()
    _ = await iterator.next()
  }

  func resume() {
    let continuation = state.withLock { value -> CheckedContinuation<Void, Never>? in
      value.resumed = true
      let pending = value.continuation
      value.continuation = nil
      return pending
    }
    continuation?.resume()
  }
}

@Suite("TimelineFileCache off-actor read and write concurrency", .timeLimit(.minutes(1)))
struct TimelineFileCacheConcurrencyTests {
  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-page-concurrency-\(UUID().uuidString)", isDirectory: true)
  }

  private func makePolicy(memoryEntries: Int = 8, maximumEntryBytes: Int = 262_144)
    -> TimelineCachePolicy
  {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 4 * 1_048_576, maximumEntryBytes: maximumEntryBytes,
      memoryEntries: memoryEntries)
  }

  private func makeArchive(
    query: QueryIdentity, owner: AccountRef, postID: String, entryID: String = "row-0",
    body: String = "Body text", likes: Int = 10, ownRepostOf: PostIdentity? = nil,
    viewport: ViewportAnchor? = nil, now: Date, store: TimelineStore = TimelineStore()
  ) async throws -> (archive: TimelineArchive, store: TimelineStore, post: PostIdentity) {
    let post = PostIdentity(postID: postID)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var patch = PostPatch(id: post)
    patch.content = .value(
      .plain(TextDocument(rawText: body, textRevision: "1", indexUnit: .unicodeScalar)))
    patch.counts = [.likes: .value(likes)]
    if let original = ownRepostOf {
      patch.author = .value(UserIdentity(userID: owner.id.userID))
      patch.repost = .value(.present(original))
    }
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: entryID), sortIndex: "1",
        content: .item(.post(.present(post), repost: nil))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-1"), sortIndex: "0",
        content: .item(.label("Tail"))),
    ]
    var entities = EntityDelta()
    entities.posts = [patch]
    entities.postViewers = [
      PostViewerPatch(account: owner.id, post: post, fields: [.liked: .value(false)])
    ]
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)], cursors: [:]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: now)
    if let viewport {
      try await store.setViewport(viewport, binding: binding)
    }
    let archive = try await store.archive(binding)
    return (archive, store, post)
  }

  private func writePage(
    _ archive: TimelineArchive, owner: AccountRef, to cache: TimelineFileCache, now: Date
  ) async throws {
    let ticket = try await cache.prepareWrite(query: archive.query, owner: owner)
    try await cache.write(archive, ticket: ticket, now: now)
  }

  private func requireHit(_ result: TimelineCacheRead) throws -> (TimelineArchive, CacheFreshness) {
    guard case .hit(let archive, let freshness) = result else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return (archive, freshness)
  }

  @Test func cancellingOneColdReaderKeepsTheSharedDecodeAlive() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "shared-reader"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    let page = try await makeArchive(query: query, owner: owner, postID: "post", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)
    let decoding = TimelineCachePauseGate()
    let decodeCount = Mutex(0)
    let joined = TimelineCachePauseGate()
    defer {
      decoding.resume()
      joined.resume()
    }
    let first = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { _ in
        decodeCount.withLock { $0 += 1 }
        await decoding.pauseOnce()
      }
    }
    await decoding.waitUntilPaused()
    let next = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { step in
        guard case .joinedDecode = step else {
          Issue.record("The same page was decoded twice")
          await joined.pauseOnce()
          return
        }
        await joined.pauseOnce()
      }
    }
    await joined.waitUntilPaused()
    first.cancel()
    // A cancelled reader can finish while both the decode and the second reader are paused.
    await #expect(throws: CancellationError.self) { _ = try await first.value }
    joined.resume()
    decoding.resume()
    let hit = try requireHit(await next.value)
    #expect(hit.0.posts.first?.post.id == page.post)
    #expect(decodeCount.withLock { $0 } == 1)
    #expect(await cache.activePageReadCountForTesting == 0)
    await cache.close()
  }

  @Test func memoryHitCompletesWhileColdReadAndWriteRunOffActor() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "nonblocking-owner"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "cold-a")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "warm-b")
    let pageA = try await makeArchive(query: queryA, owner: owner, postID: "post-a", now: now)
    let pageB = try await makeArchive(query: queryB, owner: owner, postID: "post-b", now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy())
    try await writePage(pageA.archive, owner: owner, to: seed, now: now)
    try await writePage(pageB.archive, owner: owner, to: seed, now: now)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy())
    // Warm `queryB` in memory while keeping `queryA` cold on disk.
    _ = try requireHit(await cache.read(query: queryB, owner: owner, now: now))

    let readGate = TimelineCachePauseGate()
    defer { readGate.resume() }
    let coldReadFinished = Mutex(false)
    let coldReadTask = Task {
      let result = try await cache.readForTesting(query: queryA, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == queryA {
          await readGate.pauseOnce()
        }
      }
      coldReadFinished.withLock { $0 = true }
      return result
    }
    await readGate.waitUntilPaused()

    let warmHitDuringRead = try requireHit(await cache.read(query: queryB, owner: owner, now: now))
    #expect(warmHitDuringRead.0.posts.first?.post.id == pageB.post)
    #expect(!coldReadFinished.withLock { $0 })

    readGate.resume()
    let coldHit = try requireHit(await coldReadTask.value)
    #expect(coldHit.0.posts.first?.post.id == pageA.post)
    #expect(coldReadFinished.withLock { $0 })

    let writeGate = TimelineCachePauseGate()
    defer { writeGate.resume() }
    let writeFinished = Mutex(false)
    let updatedA = try await makeArchive(
      query: queryA, owner: owner, postID: "post-a-v2", now: now)
    let ticket = try await cache.prepareWrite(query: queryA, owner: owner)
    let writeTask = Task {
      try await cache.writeForTesting(updatedA.archive, ticket: ticket, now: now) { step in
        if case .afterPrepare(let q) = step, q == queryA {
          await writeGate.pauseOnce()
        }
      }
      writeFinished.withLock { $0 = true }
    }
    await writeGate.waitUntilPaused()

    let warmHitDuringWrite = try requireHit(
      await cache.read(query: queryB, owner: owner, now: now))
    #expect(warmHitDuringWrite.0.posts.first?.post.id == pageB.post)
    #expect(!writeFinished.withLock { $0 })

    writeGate.resume()
    try await writeTask.value
    #expect(writeFinished.withLock { $0 })
    #expect(
      try requireHit(await cache.read(query: queryA, owner: owner, now: now)).0.posts.first?.post.id
        == updatedA.post)
    await cache.close()
  }

  @Test func supersededWriteDoesNotOverwriteNewerCommitOrPolluteOverlay() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "superseded-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .persistence) { observation in
      observations.withLock { $0.append(observation) }
    }
    let cache = try TimelineFileCache(
      root: root, policy: makePolicy(), writer: AtomicCacheFile(), diagnostics: diagnostics)

    let staleOriginal = PostIdentity(postID: "stale-repost-original")
    let stale = try await makeArchive(
      query: query, owner: owner, postID: "stale-post", ownRepostOf: staleOriginal, now: now)
    let fresh = try await makeArchive(query: query, owner: owner, postID: "fresh-post", now: now)

    let staleTicket = try await cache.prepareWrite(query: query, owner: owner)
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let staleTask = Task {
      try await cache.writeForTesting(stale.archive, ticket: staleTicket, now: now) { step in
        if case .afterPrepare(let q) = step, q == query {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()

    // A newer ticket for the same query commits while the older write is paused off-actor.
    try await writePage(fresh.archive, owner: owner, to: cache, now: now)

    gate.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      try await staleTask.value
    }

    let loaded = try requireHit(await cache.read(query: query, owner: owner, now: now)).0
    #expect(loaded.posts.first?.post.id == fresh.post)
    // Verify the superseded write did not pollute the overlay with its own-repost observation.
    let overlay = await cache.confirmedFacts.overlay(for: owner.id)
    #expect(overlay?.ownReposts[staleOriginal] == nil)

    // Diagnostics recorded a superseded failure and closed both write intervals cleanly.
    let recorded = observations.withLock { $0 }
    #expect(recorded.filter { $0 == .intervalBegan(.cachePageWrite) }.count == 2)
    #expect(recorded.filter { $0 == .intervalEnded(.cachePageWrite) }.count == 2)
    #expect(
      recorded.contains(
        .event(
          DiagnosticRecord(
            event: .cacheWriteFailed, cause: .superseded, stage: .cacheWrite))))
    await cache.close()
  }

  @Test(arguments: [0, 8])
  func lateReadDoesNotResurrectReplacedDeletedOrStaleViewportState(memoryEntries: Int) async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "late-read-owner"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "replace-me")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "delete-me")
    let queryC = QueryIdentity(account: owner.id, timeline: .search, owner: "viewport-me")
    let v1 = try await makeArchive(query: queryA, owner: owner, postID: "post-v1", now: now)
    let v2 = try await makeArchive(query: queryA, owner: owner, postID: "post-v2", now: now)
    let deletable = try await makeArchive(query: queryB, owner: owner, postID: "post-del", now: now)
    let initialAnchor = ViewportAnchor(entryID: "row-0", offset: 5)
    let updatedAnchor = ViewportAnchor(entryID: "row-1", offset: 42)
    let viewportPage = try await makeArchive(
      query: queryC, owner: owner, postID: "post-vp", viewport: initialAnchor, now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: memoryEntries))
    try await writePage(v1.archive, owner: owner, to: seed, now: now)
    try await writePage(deletable.archive, owner: owner, to: seed, now: now)
    try await writePage(viewportPage.archive, owner: owner, to: seed, now: now)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: memoryEntries))

    // 1. Replacement race: late read must observe v2, never resurrect v1 into memory or result.
    let replaceGate = TimelineCachePauseGate()
    defer { replaceGate.resume() }
    let replaceRead = Task {
      try await cache.readForTesting(query: queryA, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == queryA {
          await replaceGate.pauseOnce()
        }
      }
    }
    await replaceGate.waitUntilPaused()
    try await writePage(v2.archive, owner: owner, to: cache, now: now)
    replaceGate.resume()
    #expect(try requireHit(await replaceRead.value).0.posts.first?.post.id == v2.post)
    #expect(
      try requireHit(await cache.read(query: queryA, owner: owner, now: now)).0.posts.first?.post.id
        == v2.post)

    // 2. Viewport update race: late read must not clobber a newer viewport with the old anchor.
    let viewportGate = TimelineCachePauseGate()
    defer { viewportGate.resume() }
    let viewportRead = Task {
      try await cache.readForTesting(query: queryC, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == queryC {
          await viewportGate.pauseOnce()
        }
      }
    }
    await viewportGate.waitUntilPaused()
    try await cache.updateViewport(updatedAnchor, query: queryC, owner: owner)
    viewportGate.resume()
    #expect(try requireHit(await viewportRead.value).0.viewport == updatedAnchor)
    #expect(
      try requireHit(await cache.read(query: queryC, owner: owner, now: now)).0.viewport
        == updatedAnchor)

    // 3. Deletion race (`clear(account:)`): late read must return `.miss(.absent)` and not cache.
    let deleteGate = TimelineCachePauseGate()
    defer { deleteGate.resume() }
    let deleteRead = Task {
      try await cache.readForTesting(query: queryB, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == queryB {
          await deleteGate.pauseOnce()
        }
      }
    }
    await deleteGate.waitUntilPaused()
    try await cache.clear(account: owner.id)
    deleteGate.resume()
    guard case .miss(.absent) = try await deleteRead.value else {
      Issue.record("Late read resurrected a cleared page")
      return
    }
    guard case .miss(.absent) = try await cache.read(query: queryB, owner: owner, now: now) else {
      Issue.record("Cleared page leaked into resident memory")
      return
    }
    await cache.close()
  }

  @Test func lateReadAppliesConcurrentOverlayDeletionAndManagementInvalidation() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "overlay-race-owner"), sessionGeneration: 1)
    let postID = "managed-post"
    let query = QueryIdentity(account: owner.id, timeline: .post, owner: postID)
    let page = try await makeArchive(query: query, owner: owner, postID: postID, now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy())
    try await writePage(page.archive, owner: owner, to: seed, now: now)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy())
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let readTask = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == query {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()

    try await cache.savePostDeletion(page.post, owner: owner)
    try await cache.invalidatePostManagement(page.post, owner: owner, profileChanged: false)

    gate.resume()
    let (loaded, freshness) = try requireHit(await readTask.value)
    #expect(loaded.posts.first?.post.content == nil)
    #expect(loaded.posts.first?.viewer.visibility == .unavailable("deleted"))
    #expect(loaded.fetchedAt == nil)
    #expect(freshness == .stale)
    await cache.close()
  }

  @Test func writeAdoptsConcurrentViewportAndPreservesObservationFreshness() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "retry-write-owner"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: owner.id, timeline: .search, owner: "page-a")
    let queryB = QueryIdentity(account: owner.id, timeline: .search, owner: "page-b")

    let store = TimelineStore()
    let pageA = try await makeArchive(
      query: queryA, owner: owner, postID: "shared-post", likes: 10,
      viewport: ViewportAnchor(entryID: "row-0", offset: 1), now: now, store: store)
    let confirmation = try #require(
      await store.confirmPostInteraction(
        .like, value: true, outcome: .applied, post: pageA.post, account: owner
      ).0)
    let newerB = try await makeArchive(
      query: queryB, owner: owner, postID: "shared-post", likes: 42, now: now, store: store)

    let cache = try TimelineFileCache(root: root, policy: makePolicy())
    // Seed confirmed interaction so observation freshness updates it when `newerB` writes.
    try await cache.savePostInteraction(confirmation, owner: owner)

    let ticketA = try await cache.prepareWrite(query: queryA, owner: owner)
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let writeATask = Task {
      try await cache.writeForTesting(pageA.archive, ticket: ticketA, now: now) { step in
        if case .afterPrepare(let q) = step, q == queryA {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()

    // While `write(queryA)` is paused off-actor, update its viewport AND commit `newerB` with
    // a newer version of the shared post.
    let latestAnchor = ViewportAnchor(entryID: "row-1", offset: 99)
    try await cache.updateViewport(latestAnchor, query: queryA, owner: owner)
    try await writePage(newerB.archive, owner: owner, to: cache, now: now)

    gate.resume()
    try await writeATask.value
    await cache.close()

    let cold = try TimelineFileCache(root: root, policy: makePolicy())
    let restoredA = try requireHit(await cold.read(query: queryA, owner: owner, now: now)).0
    #expect(restoredA.viewport == latestAnchor)
    #expect(restoredA.posts.first?.post.counts[.likes] == 42)
    await cold.close()
  }

  @Test func closeSessionAdvanceAndCancellationAbortInFlightOperations() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let authority = CredentialRevisionAuthority()
    let ownerV1 = AccountRef(id: AccountID(userID: "lifecycle-owner"), sessionGeneration: 1)
    let ownerV2 = AccountRef(id: ownerV1.id, sessionGeneration: 2)
    authority.record(account: ownerV1, revision: 1)

    let query = QueryIdentity(account: ownerV1.id, timeline: .home)
    let page = try await makeArchive(query: query, owner: ownerV1, postID: "post-1", now: now)

    // 1. Cancellation aborts off-actor write without writing to disk.
    let cancelCache = try TimelineFileCache(
      root: root, policy: makePolicy(), credentialAuthority: authority)
    let cancelTicket = try await cancelCache.prepareWrite(query: query, owner: ownerV1)
    let cancelGate = TimelineCachePauseGate()
    defer { cancelGate.resume() }
    let cancelTask = Task {
      try await cancelCache.writeForTesting(page.archive, ticket: cancelTicket, now: now) { step in
        if case .afterPrepare = step {
          await cancelGate.pauseOnce()
        }
      }
    }
    await cancelGate.waitUntilPaused()
    cancelTask.cancel()
    cancelGate.resume()
    await #expect(throws: CancellationError.self) {
      try await cancelTask.value
    }
    guard case .miss(.absent) = try await cancelCache.read(query: query, owner: ownerV1, now: now)
    else {
      Issue.record("Cancelled write left a snapshot behind")
      return
    }

    // 2. Session generation advance aborts off-actor write with `.superseded`.
    let sessionTicket = try await cancelCache.prepareWrite(query: query, owner: ownerV1)
    let sessionGate = TimelineCachePauseGate()
    defer { sessionGate.resume() }
    let sessionTask = Task {
      try await cancelCache.writeForTesting(page.archive, ticket: sessionTicket, now: now) {
        step in
        if case .afterPrepare = step {
          await sessionGate.pauseOnce()
        }
      }
    }
    await sessionGate.waitUntilPaused()
    authority.advanceGeneration(ownerV2)
    sessionGate.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      try await sessionTask.value
    }
    guard case .miss(.absent) = try await cancelCache.read(query: query, owner: ownerV2, now: now)
    else {
      Issue.record("Superseded session write persisted to disk")
      return
    }

    // 3. `close()` aborts both an in-flight off-actor write and an in-flight off-actor read.
    let closeWriteQuery = QueryIdentity(account: ownerV2.id, timeline: .search, owner: "close-w")
    let closeWritePage = try await makeArchive(
      query: closeWriteQuery, owner: ownerV2, postID: "post-close-w", now: now)
    let closeWriteTicket = try await cancelCache.prepareWrite(
      query: closeWriteQuery, owner: ownerV2)
    let closeWriteGate = TimelineCachePauseGate()
    defer { closeWriteGate.resume() }
    let closeWriteTask = Task {
      try await cancelCache.writeForTesting(
        closeWritePage.archive, ticket: closeWriteTicket, now: now
      ) { step in
        if case .afterPrepare = step {
          await closeWriteGate.pauseOnce()
        }
      }
    }
    await closeWriteGate.waitUntilPaused()
    await cancelCache.close()
    closeWriteGate.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      try await closeWriteTask.value
    }

    let reopenAfterClose = try TimelineFileCache(
      root: root, policy: makePolicy(), credentialAuthority: authority)
    guard
      case .miss(.absent) = try await reopenAfterClose.read(
        query: closeWriteQuery, owner: ownerV2, now: now)
    else {
      Issue.record("Closed cache still persisted an in-flight write")
      return
    }
    try await writePage(page.archive, owner: ownerV2, to: reopenAfterClose, now: now)
    await reopenAfterClose.close()

    let closeCache = try TimelineFileCache(
      root: root, policy: makePolicy(), credentialAuthority: authority)
    let closeReadGate = TimelineCachePauseGate()
    defer { closeReadGate.resume() }
    let closeReadTask = Task {
      try await closeCache.readForTesting(query: query, owner: ownerV2, now: now) { step in
        if case .afterDecode = step {
          await closeReadGate.pauseOnce()
        }
      }
    }
    await closeReadGate.waitUntilPaused()
    await closeCache.close()
    closeReadGate.resume()
    await #expect(throws: TimelineCacheError.superseded) {
      _ = try await closeReadTask.value
    }
  }

  @Test func offActorReadPreservesMissClassificationAndRecoversOnConcurrentReplacement()
    async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "miss-class-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let cache = try TimelineFileCache(
      root: root, policy: makePolicy(memoryEntries: 0, maximumEntryBytes: 64 * 1_024))
    let seed = try await makeArchive(query: query, owner: owner, postID: "seed-miss", now: now)
    try await writePage(seed.archive, owner: owner, to: cache, now: now)
    func sql(_ stmt: String) throws {
      try RoostCacheDatabase.executeSQL(root: root, stmt)
    }

    try sql("UPDATE timeline_page SET format_version = 1;")
    guard
      case .miss(.incompatible) = try await cache.readForTesting(
        query: query, owner: owner, now: now, stepHook: { _ in })
    else {
      Issue.record("Expected .incompatible miss on off-actor read")
      return
    }

    try sql("UPDATE timeline_page SET format_version = 10, byte_count = \(64 * 1_024 + 1);")
    guard
      case .miss(.oversized) = try await cache.readForTesting(
        query: query, owner: owner, now: now, stepHook: { _ in })
    else {
      Issue.record("Expected .oversized miss on off-actor read")
      return
    }

    try await writePage(seed.archive, owner: owner, to: cache, now: now)
    let path = try await cache.location(query)
    try Data("not valid json".utf8).write(to: path)
    guard
      case .miss(.corrupt) = try await cache.readForTesting(
        query: query, owner: owner, now: now, stepHook: { _ in })
    else {
      Issue.record("Expected .corrupt miss on off-actor read")
      return
    }

    // Re-seed and corrupt the file so the recovering read observes a corrupt body while a valid
    // snapshot replaces it during the off-actor decode pause.
    try await writePage(seed.archive, owner: owner, to: cache, now: now)
    let path2 = try await cache.location(query)
    try Data("not valid json".utf8).write(to: path2)

    // If a valid snapshot replaces a corrupt file while off-actor decode is in flight, the read
    // retries instead of reporting a stale `.corrupt` miss.
    let valid = try await makeArchive(query: query, owner: owner, postID: "recovered", now: now)
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let recoveringRead = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { step in
        if case .afterDecode(let q) = step, q == query {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()
    try await writePage(valid.archive, owner: owner, to: cache, now: now)
    gate.resume()
    #expect(try requireHit(await recoveringRead.value).0.posts.first?.post.id == valid.post)
    await cache.close()
  }

  @Test func lastSubscriberLeavingCancelsOldDecodeAndReschedulesWithoutOldTaskClearingNewFlight()
    async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "reschedule-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    let page = try await makeArchive(
      query: query, owner: owner, postID: "post-reschedule", now: now)
    try await writePage(page.archive, owner: owner, to: cache, now: now)

    let oldGate = UncancellablePauseGate()
    let newGate = TimelineCachePauseGate()
    let thirdJoinedGate = TimelineCachePauseGate()
    let oldTaskSawCancellation = Mutex(false)
    let oldFinishCompleted = AsyncStream<Void>.makeStream()
    let decodeCount = Mutex(0)
    defer {
      oldGate.resume()
      newGate.resume()
      thirdJoinedGate.resume()
    }

    let first = Task {
      try await TimelineFileCache.$pageReadTaskDidFinish.withValue({ _ in
        oldFinishCompleted.continuation.yield(())
      }) {
        try await cache.readForTesting(query: query, owner: owner, now: now) { step in
          if case .afterDecode = step {
            decodeCount.withLock { $0 += 1 }
            await oldGate.pauseOnce()
            oldTaskSawCancellation.withLock { $0 = Task.isCancelled }
          }
        }
      }
    }
    await oldGate.waitUntilPaused()

    // Last subscriber cancels and exits while the old decode task is still parked.
    first.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await first.value
    }
    #expect(await cache.activePageReadCountForTesting == 0)

    // Immediately reschedule a new decode while the old task has not yet finished.
    let second = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { step in
        switch step {
        case .afterDecode:
          decodeCount.withLock { $0 += 1 }
          await newGate.pauseOnce()
        case .joinedDecode:
          Issue.record("Rescheduled reader joined the cancelled flight")
        }
      }
    }
    await newGate.waitUntilPaused()

    // Let the old cancelled task finish and run finishPageRead; it must NOT clear the new flight.
    oldGate.resume()
    var oldFinishIterator = oldFinishCompleted.stream.makeAsyncIterator()
    _ = await oldFinishIterator.next()
    #expect(oldTaskSawCancellation.withLock { $0 })

    // A third reader arriving after the old task finished must still coalesce onto the new flight.
    let third = Task {
      try await cache.readForTesting(query: query, owner: owner, now: now) { step in
        switch step {
        case .joinedDecode:
          await thirdJoinedGate.pauseOnce()
        case .afterDecode:
          decodeCount.withLock { $0 += 1 }
          Issue.record("Old task completion cleared the rescheduled flight")
        }
      }
    }
    await thirdJoinedGate.waitUntilPaused()

    thirdJoinedGate.resume()
    newGate.resume()
    let secondHit = try requireHit(await second.value)
    let thirdHit = try requireHit(await third.value)
    #expect(secondHit.0.posts.first?.post.id == page.post)
    #expect(thirdHit.0.posts.first?.post.id == page.post)
    #expect(decodeCount.withLock { $0 } == 2)
    #expect(await cache.activePageReadCountForTesting == 0)
    await cache.close()
  }

  @Test(arguments: ["close", "clear", "retain"])
  func invalidationWakesPageReaderBeforeDecodeCompletes(_ action: String) async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "invalidation-page-a"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let page = try await makeArchive(query: query, owner: owner, postID: "post-inv", now: now)
    let seed = try TimelineFileCache(root: root, policy: makePolicy())
    try await writePage(page.archive, owner: owner, to: seed, now: now)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy())
    let gate = UncancellablePauseGate()
    let taskCancelled = Mutex(false)
    let finished = AsyncStream<Void>.makeStream()
    defer { gate.resume() }

    let readTask = Task {
      try await TimelineFileCache.$pageReadTaskDidFinish.withValue({ _ in
        finished.continuation.yield(())
      }) {
        try await cache.readForTesting(query: query, owner: owner, now: now) { step in
          if case .afterDecode = step {
            await gate.pauseOnce()
            taskCancelled.withLock { $0 = Task.isCancelled }
          }
        }
      }
    }
    await gate.waitUntilPaused()
    if action == "close" {
      await cache.close()
      await #expect(throws: TimelineCacheError.superseded) { _ = try await readTask.value }
    } else {
      if action == "clear" {
        try await cache.clear(account: owner.id)
      } else {
        try await cache.retainAccounts([AccountID(userID: "invalidation-page-b")])
      }
      guard case .miss(.absent) = try await readTask.value else {
        Issue.record("A removed page was returned to its reader")
        return
      }
    }
    gate.resume()
    var iterator = finished.stream.makeAsyncIterator()
    _ = await iterator.next()
    #expect(taskCancelled.withLock { $0 })
    #expect(await cache.activePageReadCountForTesting == 0)
    if action != "close" {
      guard case .miss(.absent) = try await cache.read(query: query, owner: owner, now: now) else {
        Issue.record("The cancelled decode repopulated a removed page")
        return
      }
      await cache.close()
    }
  }

  @Test func largeColdPageReadAndCancelledDecodePageBehaveCleanly() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "large-cold-page"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let anchor = ViewportAnchor(entryID: "row-0", offset: 24)
    let largeBody = String(repeating: "x", count: 20_000)
    let page = try await makeArchive(
      query: query, owner: owner, postID: "post-large", body: largeBody, viewport: anchor, now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    try await writePage(page.archive, owner: owner, to: seed, now: now)
    let snapshotPath = try await seed.location(query)
    let snapshotSize =
      try FileManager.default.attributesOfItem(atPath: snapshotPath.path)[.size] as? Int ?? 0
    #expect(snapshotSize >= 16 * 1_024)
    await seed.close()

    // Large cold page decodes through the off-actor coalesced path without hooks.
    let cold = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    let loaded = try requireHit(await cold.read(query: query, owner: owner, now: now)).0
    #expect(loaded.posts.first?.post.id == page.post)
    #expect(loaded.viewport == anchor)
    #expect(await cold.activePageReadCountForTesting == 0)

    // Cancelled decodePage throws CancellationError before reading or validating snapshot/sidecar.
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let cancelledDecode = Task {
      await gate.pauseOnce()
      return try TimelineFileCache.decodePageBody(
        snapshotPath, expectedBytes: snapshotSize, query: query, maximumEntryBytes: 262_144)
    }
    await gate.waitUntilPaused()
    cancelledDecode.cancel()
    gate.resume()
    await #expect(throws: CancellationError.self) {
      _ = try await cancelledDecode.value
    }
    await cold.close()
  }
}

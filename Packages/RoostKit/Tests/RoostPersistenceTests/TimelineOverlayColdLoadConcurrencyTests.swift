import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

@Suite("TimelineFileCache cold overlay load concurrency and safety", .timeLimit(.minutes(1)))
struct TimelineOverlayColdLoadConcurrencyTests {
  private func makeRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-overlay-cold-load-\(UUID().uuidString)", isDirectory: true)
  }

  private func makePolicy(memoryEntries: Int = 8) -> TimelineCachePolicy {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3_600, cleanupInterval: 60,
      byteCapacity: 16 * 1_048_576, maximumEntryBytes: 1_048_576,
      memoryEntries: memoryEntries)
  }

  private func makeArchive(
    query: QueryIdentity, owner: AccountRef, postIDs: [String],
    userID: String? = nil, username: String? = nil, now: Date
  ) async throws -> TimelineArchive {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var entities = EntityDelta()
    var entries: [TimelineEntry] = []
    if let userID {
      let identity = UserIdentity(userID: userID)
      var user = UserPatch(id: identity, fetchedAt: now)
      user.username = username.map(FieldInput.value) ?? .missing
      user.name = username.map(FieldInput.value) ?? .missing
      user.visibility = .value(.visible)
      entities.users.append(user)
    }
    for (index, postID) in postIDs.enumerated() {
      let post = PostIdentity(postID: postID)
      var patch = PostPatch(id: post)
      if let userID { patch.author = .value(UserIdentity(userID: userID)) }
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Body for \(postID)", textRevision: "1", indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(10)]
      entities.posts.append(patch)
      entities.postViewers.append(
        PostViewerPatch(account: owner.id, post: post, fields: [.liked: .value(false)]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(index)"),
          sortIndex: "\(postIDs.count - index)",
          content: .item(.post(.present(post), repost: nil))))
    }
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
    return try await store.archive(binding)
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

  @Test func warmAccountBReadCompletesDuringAccountAColdOverlayLoadAcrossOperations() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let ownerA = AccountRef(id: AccountID(userID: "cold-acct-a"), sessionGeneration: 1)
    let ownerB = AccountRef(id: AccountID(userID: "warm-acct-b"), sessionGeneration: 1)
    let queryA = QueryIdentity(account: ownerA.id, timeline: .search, owner: "page-a")
    let queryB = QueryIdentity(account: ownerB.id, timeline: .search, owner: "page-b")
    let deletedPost = PostIdentity(postID: "post-a-deleted")
    let keptPost = PostIdentity(postID: "post-a-kept")

    let pageA = try await makeArchive(
      query: queryA, owner: ownerA, postIDs: [deletedPost.postID, keptPost.postID],
      userID: "user-alpha", username: "alpha_handle", now: now)
    let pageB = try await makeArchive(
      query: queryB, owner: ownerB, postIDs: ["post-b-warm"], now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy())
    try await writePage(pageA, owner: ownerA, to: seed, now: now)
    try await writePage(pageB, owner: ownerB, to: seed, now: now)
    try await seed.savePostDeletion(deletedPost, owner: ownerA)
    await seed.close()

    // 1. Account B warm hit completes while Account A cold-loads overlay during read.
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy())
      _ = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))

      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let finished = Mutex(false)
      let taskA = Task {
        let result = try await cache.readForOverlayTesting(query: queryA, owner: ownerA, now: now) {
          step in
          if case .afterLoad(let account) = step, account == ownerA.id {
            await gate.pauseOnce()
          }
        }
        finished.withLock { $0 = true }
        return result
      }
      await gate.waitUntilPaused()

      let warmB = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))
      #expect(warmB.posts.first?.post.id == PostIdentity(postID: "post-b-warm"))
      #expect(!finished.withLock { $0 })

      gate.resume()
      let loadedA = try requireHit(await taskA.value)
      #expect(loadedA.deletedPosts?.contains(deletedPost) == true)
      #expect(finished.withLock { $0 })
      await cache.close()
    }

    // 2. Account B warm hit completes while Account A cold-loads overlay during write.
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy())
      _ = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))

      let updatedA = try await makeArchive(
        query: queryA, owner: ownerA, postIDs: [deletedPost.postID, keptPost.postID],
        userID: "user-alpha", username: "alpha_handle", now: now.addingTimeInterval(10))
      let ticket = try await cache.prepareWrite(query: queryA, owner: ownerA)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let finished = Mutex(false)
      let taskA = Task {
        try await cache.writeForOverlayTesting(
          updatedA, ticket: ticket, now: now.addingTimeInterval(10)
        ) { step in
          if case .afterLoad(let account) = step, account == ownerA.id {
            await gate.pauseOnce()
          }
        }
        finished.withLock { $0 = true }
      }
      await gate.waitUntilPaused()

      let warmB = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))
      #expect(warmB.posts.first?.post.id == PostIdentity(postID: "post-b-warm"))
      #expect(!finished.withLock { $0 })

      gate.resume()
      try await taskA.value
      #expect(finished.withLock { $0 })
      let loadedA = try requireHit(
        await cache.read(query: queryA, owner: ownerA, now: now.addingTimeInterval(10)))
      #expect(loadedA.deletedPosts?.contains(deletedPost) == true)
      await cache.close()
    }

    // 3. Account B warm hit completes while Account A cold-loads overlay during mentionSuggestions.
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy())
      _ = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))

      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let finished = Mutex(false)
      let taskA = Task {
        let candidates = try await cache.mentionSuggestionsForOverlayTesting(
          prefix: "alpha", owner: ownerA, now: now.addingTimeInterval(20)
        ) { step in
          if case .afterLoad(let account) = step, account == ownerA.id {
            await gate.pauseOnce()
          }
        }
        finished.withLock { $0 = true }
        return candidates
      }
      await gate.waitUntilPaused()

      let warmB = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))
      #expect(warmB.posts.first?.post.id == PostIdentity(postID: "post-b-warm"))
      #expect(!finished.withLock { $0 })

      gate.resume()
      let suggestions = try await taskA.value
      #expect(suggestions.map(\.username) == ["alpha_handle"])
      #expect(finished.withLock { $0 })
      await cache.close()
    }

    // 4. Account B warm hit completes while Account A cold-loads overlay during entityArchive.
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy())
      _ = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))

      let entityQuery = QueryIdentity(
        account: ownerA.id, timeline: .post, owner: keptPost.postID)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let finished = Mutex(false)
      let taskA = Task {
        let archive = try await cache.entityArchiveForOverlayTesting(
          query: entityQuery, owner: ownerA
        ) { step in
          if case .afterLoad(let account) = step, account == ownerA.id {
            await gate.pauseOnce()
          }
        }
        finished.withLock { $0 = true }
        return archive
      }
      await gate.waitUntilPaused()

      let warmB = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))
      #expect(warmB.posts.first?.post.id == PostIdentity(postID: "post-b-warm"))
      #expect(!finished.withLock { $0 })

      gate.resume()
      let found = try #require(await taskA.value)
      #expect(found.posts.contains { $0.post.id == keptPost })
      #expect(found.deletedPosts?.contains(deletedPost) == true)
      #expect(finished.withLock { $0 })
      await cache.close()
    }

    // 5. Account B warm hit completes while Account A cold-loads overlay during cleanup.
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy())
      _ = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))

      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let finished = Mutex(false)
      let cleanupTask = Task {
        let cleaned = try await cache.cleanupForOverlayTesting(
          now: now.addingTimeInterval(30), force: true
        ) { step in
          if case .afterLoad(let account) = step, account == ownerA.id {
            await gate.pauseOnce()
          }
        }
        finished.withLock { $0 = true }
        return cleaned
      }
      await gate.waitUntilPaused()

      let warmB = try requireHit(await cache.read(query: queryB, owner: ownerB, now: now))
      #expect(warmB.posts.first?.post.id == PostIdentity(postID: "post-b-warm"))
      #expect(!finished.withLock { $0 })

      gate.resume()
      let cleaned = try await cleanupTask.value
      #expect(!cleaned.skipped)
      #expect(finished.withLock { $0 })
      await cache.close()
    }
  }

  @Test func concurrentColdOverlayReadersShareOneLoadAndCancelIndependently() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "shared-overlay-owner"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let deletedPost = PostIdentity(postID: "post-deleted")
    let keptPost = PostIdentity(postID: "post-kept")
    let page = try await makeArchive(
      query: query, owner: owner, postIDs: [deletedPost.postID, keptPost.postID], now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    try await writePage(page, owner: owner, to: seed, now: now)
    try await seed.savePostDeletion(deletedPost, owner: owner)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    let loadGate = TimelineCachePauseGate()
    let joinedGate = TimelineCachePauseGate()
    let loadCount = Mutex(0)
    defer {
      loadGate.resume()
      joinedGate.resume()
    }

    let first = Task {
      try await cache.readForOverlayTesting(query: query, owner: owner, now: now) { step in
        if case .afterLoad = step {
          loadCount.withLock { $0 += 1 }
          await loadGate.pauseOnce()
        }
      }
    }
    await loadGate.waitUntilPaused()

    let second = Task {
      try await cache.readForOverlayTesting(query: query, owner: owner, now: now) { step in
        switch step {
        case .joinedLoad:
          await joinedGate.pauseOnce()
        case .afterLoad:
          loadCount.withLock { $0 += 1 }
          Issue.record("Cold overlay was loaded twice for the same disk version")
        }
      }
    }
    await joinedGate.waitUntilPaused()

    // Cancelling the first waiter must wake it immediately without cancelling the shared load.
    first.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await first.value
    }

    joinedGate.resume()
    loadGate.resume()
    let secondHit = try requireHit(await second.value)
    #expect(secondHit.deletedPosts?.contains(deletedPost) == true)
    #expect(secondHit.posts.contains { $0.post.id == keptPost })
    #expect(loadCount.withLock { $0 } == 1)
    await cache.close()
  }

  @Test func concurrentLocalConfirmationWriteIsNotOverwrittenByStaleColdLoad() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "local-write-race"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let post1 = PostIdentity(postID: "post-1")
    let post2 = PostIdentity(postID: "post-2")
    let page = try await makeArchive(
      query: query, owner: owner, postIDs: [post1.postID, post2.postID], now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy())
    try await writePage(page, owner: owner, to: seed, now: now)
    try await seed.savePostDeletion(post1, owner: owner)
    await seed.close()

    let cache = try TimelineFileCache(root: root, policy: makePolicy())
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }

    let readTask = Task {
      try await cache.readForOverlayTesting(query: query, owner: owner, now: now) { step in
        if case .afterLoad = step {
          await gate.pauseOnce()
        }
      }
    }
    await gate.waitUntilPaused()

    // Synchronous confirmation write advances overlay revision while the cold load is paused.
    try await cache.savePostDeletion(post2, owner: owner)

    gate.resume()
    let loaded = try requireHit(await readTask.value)
    #expect(loaded.deletedPosts?.contains(post1) == true)
    #expect(loaded.deletedPosts?.contains(post2) == true)

    let subsequent = try requireHit(await cache.read(query: query, owner: owner, now: now))
    #expect(subsequent.deletedPosts?.contains(post1) == true)
    #expect(subsequent.deletedPosts?.contains(post2) == true)
    await cache.close()
  }

  @Test func externalReplacementProtectsNewPartitionFromStaleCorruptAndOlderFormatLoads()
    async throws
  {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "external-replace"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let keptPost = PostIdentity(postID: "post-kept")
    let deletedPost = PostIdentity(postID: "post-deleted-v2")
    let page = try await makeArchive(
      query: query, owner: owner, postIDs: [keptPost.postID, deletedPost.postID], now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    try await writePage(page, owner: owner, to: seed, now: now)
    try await seed.savePostDeletion(deletedPost, owner: owner)
    let folder = try await seed.location(query).deletingLastPathComponent()
    let overlayURL = folder.appendingPathComponent("confirmations.overlay")
    let journalURL = folder.appendingPathComponent("confirmations.journal")
    // Force cleanup to fold the valid deletion into a clean base overlay we can copy as replacement.
    _ = try await seed.cleanup(now: now, force: true)
    let validOverlayBytes = try Data(contentsOf: overlayURL)
    await seed.close()

    // 1. Corrupt overlay replaced by a valid overlay while off-actor load is paused must NOT wipe
    // the new partition.
    try Data("corrupt-overlay-payload".utf8).write(to: overlayURL)
    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: query, owner: owner, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()

      // Replace the corrupt file atomically with the valid overlay before the stale load returns.
      let tempURL = folder.appendingPathComponent("valid-replacement.tmp")
      try validOverlayBytes.write(to: tempURL)
      _ = try FileManager.default.replaceItemAt(overlayURL, withItemAt: tempURL)
      if FileManager.default.fileExists(atPath: journalURL.path) {
        try FileManager.default.removeItem(at: journalURL)
      }

      gate.resume()
      let loaded = try requireHit(await readTask.value)
      #expect(loaded.deletedPosts?.contains(deletedPost) == true)
      #expect(FileManager.default.fileExists(atPath: overlayURL.path))
      await cache.close()
    }

    // 2. Older-format overlay replaced by a valid current-format overlay while paused must NOT
    // delete the replacement overlay.
    var olderJSON = try #require(
      JSONSerialization.jsonObject(with: validOverlayBytes) as? [String: Any])
    olderJSON["formatVersion"] = TimelineCacheOverlay.currentFormat - 1
    let olderBytes = try JSONSerialization.data(withJSONObject: olderJSON)
    try olderBytes.write(to: overlayURL)

    do {
      let cache = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: query, owner: owner, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()

      let tempURL = folder.appendingPathComponent("valid-current.tmp")
      try validOverlayBytes.write(to: tempURL)
      _ = try FileManager.default.replaceItemAt(overlayURL, withItemAt: tempURL)

      gate.resume()
      let loaded = try requireHit(await readTask.value)
      #expect(loaded.deletedPosts?.contains(deletedPost) == true)
      #expect(FileManager.default.fileExists(atPath: overlayURL.path))
      await cache.close()
    }
  }

  @Test func inFlightColdOverlayLoadRespectsClearRetainCloseGenerationAndRemoval() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let authority = CredentialRevisionAuthority()
    let ownerV1 = AccountRef(id: AccountID(userID: "invalidation-a"), sessionGeneration: 1)
    let ownerV2 = AccountRef(id: ownerV1.id, sessionGeneration: 2)
    let ownerB = AccountRef(id: AccountID(userID: "invalidation-b"), sessionGeneration: 1)
    authority.record(account: ownerV1, revision: 1)
    authority.record(account: ownerB, revision: 1)

    let queryA = QueryIdentity(account: ownerV1.id, timeline: .home)
    let pageA = try await makeArchive(
      query: queryA, owner: ownerV1, postIDs: ["post-1"], now: now)

    func seedAccountA() async throws -> URL {
      let seed = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      try await writePage(pageA, owner: ownerV1, to: seed, now: now)
      try await seed.savePostDeletion(PostIdentity(postID: "seed-del"), owner: ownerV1)
      let folder = try await seed.location(queryA).deletingLastPathComponent()
      await seed.close()
      return folder
    }

    // 1. clear(account:) during read must not install pre-clear overlay; during cleanup must not
    // recreate the cleared partition.
    let folderA = try await seedAccountA()
    do {
      let cache = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: queryA, owner: ownerV1, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      try await cache.clear(account: ownerV1.id)
      gate.resume()
      guard case .miss(.absent) = try await readTask.value else {
        Issue.record("Read after clear(account:) did not return .miss(.absent)")
        return
      }
      #expect(!FileManager.default.fileExists(atPath: folderA.path))
      await cache.close()
    }

    _ = try await seedAccountA()
    do {
      let cache = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      await cache.synchronizeAccount(ownerV1)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let cleanupTask = Task {
        try await cache.cleanupForOverlayTesting(now: now, force: true) { step in
          if case .afterLoad(let account) = step, account == ownerV1.id {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      try await cache.clear(account: ownerV1.id)
      gate.resume()
      _ = try await cleanupTask.value
      #expect(!FileManager.default.fileExists(atPath: folderA.path))
      await cache.close()
    }

    // 2. retainAccounts dropping account A while cold load is paused must not resurrect it.
    let standaloneRoot = makeRoot()
    defer { try? FileManager.default.removeItem(at: standaloneRoot) }
    do {
      let seed = try TimelineFileCache(root: standaloneRoot, policy: makePolicy(memoryEntries: 0))
      try await writePage(pageA, owner: ownerV1, to: seed, now: now)
      try await seed.savePostDeletion(PostIdentity(postID: "seed-del"), owner: ownerV1)
      let standaloneFolder = try await seed.location(queryA).deletingLastPathComponent()
      await seed.close()

      let cache = try TimelineFileCache(root: standaloneRoot, policy: makePolicy(memoryEntries: 0))
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: queryA, owner: ownerV1, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      try await cache.retainAccounts([ownerB.id])
      gate.resume()
      guard case .miss(.absent) = try await readTask.value else {
        Issue.record("Read after retainAccounts did not return .miss(.absent)")
        return
      }
      #expect(!FileManager.default.fileExists(atPath: standaloneFolder.path))
      await cache.close()
    }

    // 3. close() aborts in-flight cold overlay load with .superseded.
    _ = try await seedAccountA()
    do {
      let cache = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      await cache.synchronizeAccount(ownerV1)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: queryA, owner: ownerV1, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      await cache.close()
      gate.resume()
      await #expect(throws: TimelineCacheError.superseded) {
        _ = try await readTask.value
      }
    }

    // 4. Session generation advance aborts in-flight cold overlay load with .superseded.
    do {
      let cache = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: queryA, owner: ownerV1, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      authority.advanceGeneration(ownerV2)
      gate.resume()
      await #expect(throws: TimelineCacheError.superseded) {
        _ = try await readTask.value
      }
      await cache.close()
    }

    // 5. removalEpoch advance aborts in-flight cold overlay load with .superseded.
    do {
      let cache = try TimelineFileCache(
        root: root, policy: makePolicy(memoryEntries: 0), credentialAuthority: authority)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let readTask = Task {
        try await cache.readForOverlayTesting(query: queryA, owner: ownerV2, now: now) { step in
          if case .afterLoad = step {
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      authority.removeAccount(ownerV2.id)
      gate.resume()
      await #expect(throws: TimelineCacheError.superseded) {
        _ = try await readTask.value
      }
      await cache.close()
    }
  }

  @Test func largeColdOverlayAndJournalReplayWithoutHooks() async throws {
    let root = makeRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let owner = AccountRef(id: AccountID(userID: "large-cold-overlay"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let targetDeleted = PostIdentity(postID: "journal-deleted-post")
    let keptPost = PostIdentity(postID: "kept-post")
    let page = try await makeArchive(
      query: query, owner: owner, postIDs: [targetDeleted.postID, keptPost.postID], now: now)

    let seed = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    try await writePage(page, owner: owner, to: seed, now: now)
    let folder = try await seed.location(query).deletingLastPathComponent()
    let overlayURL = folder.appendingPathComponent("confirmations.overlay")
    await seed.close()

    // Write a large valid base overlay (> offActorLoadMinimumBytes) then append a journal deletion.
    var largeOverlay = TimelineCacheOverlay(account: owner.id)
    largeOverlay.revision = 1
    for index in 0..<500 {
      largeOverlay.deletedPosts.insert(
        PostIdentity(postID: "bulk-deleted-post-\(String(repeating: "x", count: 24))-\(index)"))
    }
    let encodedBase = try ConfirmedFactsStore.encodeOverlay(largeOverlay)
    #expect(encodedBase.count >= ConfirmedFactsStore.offActorLoadMinimumBytes)
    try encodedBase.write(to: overlayURL)

    let appender = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    try await appender.savePostDeletion(targetDeleted, owner: owner)
    await appender.close()

    let cold = try TimelineFileCache(root: root, policy: makePolicy(memoryEntries: 0))
    let loaded = try requireHit(await cold.read(query: query, owner: owner, now: now))
    #expect(loaded.deletedPosts?.contains(targetDeleted) == true)
    #expect(loaded.posts.contains { $0.post.id == keptPost })
    await cold.close()
  }
}

extension TimelineFileCache {
  fileprivate func writeForOverlayTesting(
    _ archive: TimelineArchive, ticket: TimelineCacheWrite, now: Date = Date(),
    overlayHook: @escaping @Sendable (OverlayLoadStep) async -> Void
  ) async throws {
    try await Self.$overlayLoadStep.withValue(overlayHook) {
      try await self.write(archive, ticket: ticket, now: now)
    }
  }

  fileprivate func readForOverlayTesting(
    query: QueryIdentity, owner: AccountRef, now: Date = Date(),
    overlayHook: @escaping @Sendable (OverlayLoadStep) async -> Void
  ) async throws -> TimelineCacheRead {
    try await Self.$overlayLoadStep.withValue(overlayHook) {
      try await self.read(query: query, owner: owner, now: now)
    }
  }

  fileprivate func cleanupForOverlayTesting(
    now: Date = Date(), force: Bool = false,
    overlayHook: @escaping @Sendable (OverlayLoadStep) async -> Void
  ) async throws -> CacheCleanup {
    try await Self.$overlayLoadStep.withValue(overlayHook) {
      try await self.cleanup(now: now, force: force)
    }
  }

  fileprivate func entityArchiveForOverlayTesting(
    query: QueryIdentity, owner: AccountRef,
    overlayHook: @escaping @Sendable (OverlayLoadStep) async -> Void
  ) async throws -> TimelineArchive? {
    try await Self.$overlayLoadStep.withValue(overlayHook) {
      try await self.entityArchive(query: query, owner: owner)
    }
  }

  fileprivate func mentionSuggestionsForOverlayTesting(
    prefix: String, owner: AccountRef, now: Date = Date(),
    overlayHook: @escaping @Sendable (OverlayLoadStep) async -> Void
  ) async throws -> [MentionCandidate] {
    try await Self.$overlayLoadStep.withValue(overlayHook) {
      try await self.mentionSuggestions(prefix: prefix, owner: owner, now: now)
    }
  }
}

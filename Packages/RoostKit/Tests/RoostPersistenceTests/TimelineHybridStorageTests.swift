import Foundation
import RoostDomain
import RoostIdentity
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

@Suite("Timeline hybrid storage (P1-b)")
struct TimelineHybridStorageTests {
  private let now = Date(timeIntervalSince1970: 50_000)

  private func makeRoot(_ tag: String = "hybrid") -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "roost-tl-\(tag)-\(UUID().uuidString)", isDirectory: true)
  }

  private func runSQLite(_ root: URL, _ sql: String) throws {
    try RoostCacheDatabase.executeSQL(root: root, sql)
  }

  private func makeArchive(
    owner: AccountRef, query: QueryIdentity, postIDs: [String] = ["p-1"],
    users: [(id: String, name: String, username: String)] = [("u-1", "Alice", "alice")],
    textPrefix: String = "Hello", anchor: ViewportAnchor? = nil, fetchedAt: Date? = nil
  ) async throws -> TimelineArchive {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var entries: [TimelineEntry] = []
    var entities = EntityDelta()
    for (idx, postID) in postIDs.enumerated() {
      let pid = PostIdentity(postID: postID)
      var patch = PostPatch(id: pid)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "\(textPrefix)-\(postID)", textRevision: "r-\(postID)",
            indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(10 + idx), .bookmarks: .value(1)]
      entities.posts.append(patch)
      entities.postViewers.append(
        PostViewerPatch(
          account: owner.id, post: pid, fields: [.liked: .value(false), .bookmarked: .value(false)])
      )
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(postID)"),
          sortIndex: "\(1000 - idx)",
          content: .item(.post(.present(pid), repost: nil))))
    }
    for u in users {
      let uid = UserIdentity(userID: u.id)
      var up = UserPatch(id: uid, fetchedAt: fetchedAt ?? now)
      up.name = .value(u.name)
      up.username = .value(u.username)
      entities.users.append(up)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "user-\(u.id)"),
          sortIndex: "u-\(u.id)",
          content: .item(.user(uid))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: fetchedAt ?? now)
    try await store.setViewport(anchor, binding: binding)
    return try await store.archive(binding)
  }

  private func requireHit(_ result: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let archive, _) = result else {
      throw CocoaError(.fileReadCorruptFile)
    }
    return archive
  }

  @Test func legacyDirectoryDroppedAndUnchangedBodyReusedAndOldBodyGCd() async throws {
    let root = makeRoot("legacy-gc")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let legacy = root.appendingPathComponent("roost-timelines-v1/old-partition", isDirectory: true)
    try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: legacy.appendingPathComponent("old.snapshot"))

    let stageCount = Mutex(0)
    let writer = AtomicCacheFile(stage: { data, url in
      stageCount.withLock { $0 += 1 }
      try AtomicCacheFile.writeStage(data, url, synchronize: nil)
    })
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1024 * 1024, maximumEntryBytes: 1024 * 1024, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy, writer: writer)
    let owner = AccountRef(id: AccountID(userID: "acct-1"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)

    let v1 = try await makeArchive(owner: owner, query: query, postIDs: ["p1"], textPrefix: "v1")
    try await cache.write(v1, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    let firstURL = try await cache.location(query)
    #expect(!FileManager.default.fileExists(atPath: legacy.deletingLastPathComponent().path))
    #expect(firstURL.pathExtension == "page")
    #expect(stageCount.withLock { $0 } == 1)

    // Re-writing identical body content (even with a different viewport) reuses the `.page` file.
    let v1Scrolled = v1.replacingViewport(ViewportAnchor(entryID: "row-p1", offset: 88))
    try await cache.write(
      v1Scrolled, ticket: cache.prepareWrite(query: query, owner: owner),
      now: now.addingTimeInterval(10))
    #expect(try await cache.location(query) == firstURL)
    #expect(stageCount.withLock { $0 } == 1)

    // Writing a new body publishes a new `.page` file and GCs the unreferenced old one.
    let v2 = try await makeArchive(
      owner: owner, query: query, postIDs: ["p2"], textPrefix: "v2",
      anchor: ViewportAnchor(entryID: "row-p2", offset: 88))
    try await cache.write(
      v2, ticket: cache.prepareWrite(query: query, owner: owner), now: now.addingTimeInterval(20))
    let secondURL = try await cache.location(query)
    #expect(secondURL != firstURL)
    #expect(FileManager.default.fileExists(atPath: secondURL.path))
    #expect(!FileManager.default.fileExists(atPath: firstURL.path))

    await cache.close()
    RoostCacheDatabase.close(root: root)
    let cold = try TimelineFileCache(root: root, policy: policy)
    let restored = try requireHit(await cold.read(query: query, owner: owner, now: now))
    #expect(restored.posts.contains { $0.post.id.postID == "p2" })
    #expect(restored.viewport == ViewportAnchor(entryID: "row-p2", offset: 88))
    await cold.close()
  }

  @Test func viewportUpdatesNeverRewritePageBodyAndEnforceLimitsAndAuthority() async throws {
    let root = makeRoot("viewport")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let stageCount = Mutex(0)
    let writer = AtomicCacheFile(stage: { data, url in
      stageCount.withLock { $0 += 1 }
      try AtomicCacheFile.writeStage(data, url, synchronize: nil)
    })
    let authority = CredentialRevisionAuthority()
    let owner = AccountRef(id: AccountID(userID: "acct-vp"), sessionGeneration: 1)
    authority.record(account: owner, revision: 1)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1024 * 1024, maximumEntryBytes: 1024 * 1024, memoryEntries: 0)
    let cache = try TimelineFileCache(
      root: root, policy: policy, writer: writer, credentialAuthority: authority)
    let query = QueryIdentity(account: owner.id, timeline: .home)

    let body = try await makeArchive(owner: owner, query: query)
    try await cache.write(body, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    let pageURL = try await cache.location(query)
    let originalBytes = try Data(contentsOf: pageURL)
    let writesAfterBody = stageCount.withLock { $0 }

    let anchor = ViewportAnchor(entryID: "row-p-1", offset: 42)
    for _ in 0..<25 {
      try await cache.updateViewport(anchor, query: query, owner: owner)
    }
    #expect(stageCount.withLock { $0 } == writesAfterBody)
    #expect(try Data(contentsOf: pageURL) == originalBytes)

    // Oversized viewport is rejected.
    let huge = ViewportAnchor(
      entryID: String(repeating: "x", count: TimelineFileCache.maximumViewportBytes + 1), offset: 0)
    await #expect(throws: TimelineCacheError.oversized) {
      try await cache.updateViewport(huge, query: query, owner: owner)
    }

    // Superseded session is rejected.
    let nextGen = AccountRef(id: owner.id, sessionGeneration: 2)
    authority.record(account: nextGen, revision: 1)
    await cache.synchronizeAccount(nextGen)
    await #expect(throws: TimelineCacheError.superseded) {
      try await cache.updateViewport(nil, query: query, owner: owner)
    }
    try await cache.updateViewport(nil, query: query, owner: nextGen)
    await cache.close()

    let cold = try TimelineFileCache(root: root, policy: policy, credentialAuthority: authority)
    #expect(try requireHit(await cold.read(query: query, owner: nextGen, now: now)).viewport == nil)
    await cold.close()
  }

  @Test func entityLookupAndMentionSuggestionsWorkWithoutScanningAllPages() async throws {
    let root = makeRoot("lookup")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1024 * 1024, maximumEntryBytes: 1024 * 1024, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let owner = AccountRef(id: AccountID(userID: "acct-lu"), sessionGeneration: 1)
    let home = QueryIdentity(account: owner.id, timeline: .home)
    let archive = try await makeArchive(
      owner: owner, query: home, postIDs: ["needle-42"],
      users: [("u-9", "Boya Xie", "BoyaHandle"), ("u-10", "Bob", "bob_dev")])
    try await cache.write(archive, ticket: cache.prepareWrite(query: home, owner: owner), now: now)
    await cache.close()

    let cold = try TimelineFileCache(root: root, policy: policy)
    let postHit = try await cold.entityArchive(
      query: QueryIdentity(account: owner.id, timeline: .post, owner: "needle-42"), owner: owner)
    #expect(postHit?.posts.contains { $0.post.id.postID == "needle-42" } == true)

    let handleHit = try await cold.entityArchive(
      query: QueryIdentity(account: owner.id, timeline: .userName, owner: "boyahandle"),
      owner: owner)
    #expect(handleHit?.users.contains { $0.id.userID == "u-9" } == true)

    let mentions = try await cold.mentionSuggestions(prefix: "bo", owner: owner, now: now)
    #expect(Set(mentions.map(\.username)) == Set(["BoyaHandle", "bob_dev"]))
    await cold.close()
  }

  @Test func corruptFactRowResetsPartitionAndCorruptDBRebuildsAndSweepsOrphans() async throws {
    let root = makeRoot("corrupt")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    let owner = AccountRef(id: AccountID(userID: "acct-c"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 1024 * 1024, maximumEntryBytes: 1024 * 1024, memoryEntries: 0)

    let cache = try TimelineFileCache(root: root, policy: policy)
    let archive = try await makeArchive(owner: owner, query: query, postIDs: ["p-secret"])
    try await cache.write(archive, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    try await cache.savePostDeletion(PostIdentity(postID: "p-secret"), owner: owner)
    let pageURL = try await cache.location(query)
    await cache.close()
    RoostCacheDatabase.close(root: root)

    // Corrupt a `timeline_fact` row -> partition must reset and return `.miss(.unreadable)`.
    try runSQLite(root, "UPDATE timeline_fact SET category = 'bogus_corrupt' WHERE category = 'deleted_post';")
    let cold = try TimelineFileCache(root: root, policy: policy)
    guard case .miss(.unreadable) = try await cold.read(query: query, owner: owner, now: now) else {
      Issue.record("Expected .miss(.unreadable) after corrupting timeline_fact row")
      return
    }
    #expect(!FileManager.default.fileExists(atPath: pageURL.path))

    // Write again, then corrupt the SQLite file header -> rebuilds empty DB and sweeps orphan `.page`.
    try await cold.write(archive, ticket: cold.prepareWrite(query: query, owner: owner), now: now)
    let pageURL2 = try await cold.location(query)
    #expect(FileManager.default.fileExists(atPath: pageURL2.path))
    await cold.close()
    RoostCacheDatabase.close(root: root)

    let dbURL = root.appendingPathComponent("roost-cache.sqlite")
    try Data("NOT A SQLITE DATABASE HEADER!!".utf8).write(to: dbURL)
    let rebuilt = try TimelineFileCache(root: root, policy: policy)
    guard case .miss(.absent) = try await rebuilt.read(query: query, owner: owner, now: now) else {
      Issue.record("Expected .miss(.absent) after corrupt SQLite header rebuild")
      return
    }
    let swept = try await rebuilt.cleanup(now: now, force: true)
    #expect(swept.removedFiles >= 1)
    #expect(!FileManager.default.fileExists(atPath: pageURL2.path))
    await rebuilt.close()
  }

  @Test func randomizedSequenceMaintainsParityWithReferenceModelAcrossRestarts() async throws {
    let root = makeRoot("parity")
    defer {
      RoostCacheDatabase.close(root: root)
      try? FileManager.default.removeItem(at: root)
    }
    struct LCG {
      var state: UInt64
      mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
      }
      mutating func int(_ upper: Int) -> Int { Int(next() % UInt64(upper)) }
    }
    var rng = LCG(state: 0xC0FFEE_12345678)
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 86_400, cleanupInterval: 0,
      byteCapacity: 4 * 1024 * 1024, maximumEntryBytes: 1024 * 1024, memoryEntries: 2)
    let accounts = [
      AccountRef(id: AccountID(userID: "p-a"), sessionGeneration: 1),
      AccountRef(id: AccountID(userID: "p-b"), sessionGeneration: 1),
    ]
    var cache = try TimelineFileCache(root: root, policy: policy)
    var expectedPosts: [QueryIdentity: Set<String>] = [:]
    var expectedViewports: [QueryIdentity: ViewportAnchor?] = [:]
    var pendingViewports: [QueryIdentity: ViewportAnchor?] = [:]
    var deletedPosts: [AccountID: Set<String>] = [:]
    var clock = now

    for step in 0..<80 {
      clock = clock.addingTimeInterval(5)
      let owner = accounts[rng.int(accounts.count)]
      let q = QueryIdentity(account: owner.id, timeline: .search, owner: "q-\(rng.int(3))")
      switch rng.int(6) {
      case 0, 1: // write page
        let ids = ["post-\(rng.int(5))", "post-\(rng.int(5))"]
        let unique = Array(Set(ids)).sorted()
        let arch = try await makeArchive(
          owner: owner, query: q, postIDs: unique, textPrefix: "s\(step)", fetchedAt: clock)
        let ticket = try await cache.prepareWrite(query: q, owner: owner)
        try await cache.write(arch, ticket: ticket, now: clock)
        expectedPosts[q] = Set(unique)
        expectedViewports[q] = pendingViewports[q] ?? nil
      case 2: // delete post
        let pid = "post-\(rng.int(5))"
        try await cache.savePostDeletion(PostIdentity(postID: pid), owner: owner)
        deletedPosts[owner.id, default: []].insert(pid)
      case 3: // update viewport
        let anchor: ViewportAnchor? =
          rng.int(3) == 0 ? nil : ViewportAnchor(entryID: "user-u-1", offset: Double(step))
        try await cache.updateViewport(anchor, query: q, owner: owner)
        pendingViewports[q] = anchor
        if expectedPosts[q] != nil { expectedViewports[q] = anchor }
      case 4: // cold restart
        await cache.close()
        RoostCacheDatabase.close(root: root)
        pendingViewports.removeAll()
        cache = try TimelineFileCache(root: root, policy: policy)
      default: // cleanup
        _ = try await cache.cleanup(now: clock, force: true)
      }

      // Verify read parity for `q`.
      let read = try await cache.read(query: q, owner: owner, now: clock)
      if let expected = expectedPosts[q] {
        let got = try requireHit(read)
        let del = deletedPosts[owner.id] ?? []
        let present = Set(got.posts.filter { $0.post.content != nil }.map(\.post.id.postID))
        #expect(present == expected.subtracting(del))
        if let expVP = expectedViewports[q] {
          #expect(got.viewport == expVP)
        }
      } else {
        guard case .miss(.absent) = read else {
          Issue.record("Expected miss for unwritten \(q)")
          return
        }
      }
    }
    await cache.close()
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Synchronization
import Testing

@testable import RoostPersistence

struct TimelineLookupIndexTests {
  private let a = AccountRef(id: AccountID(userID: "acct-a"), sessionGeneration: 1)
  private let b = AccountRef(id: AccountID(userID: "acct-b"), sessionGeneration: 1)
  private let instant = Date(timeIntervalSince1970: 10_000)

  private func tempRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  private func policy(memoryEntries: Int = 8, byteCapacity: Int = 16 * 1_024 * 1_024)
    -> TimelineCachePolicy
  {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3_600, cleanupInterval: 3_600,
      byteCapacity: byteCapacity, maximumEntryBytes: 8 * 1_024 * 1_024,
      memoryEntries: memoryEntries)
  }

  private func makeArchive(
    owner: AccountRef, filter: String, postID: String?, userID: String?, username: String?,
    name: String? = nil, date: Date? = nil
  ) async throws -> TimelineArchive {
    let timestamp = date ?? instant
    let query = QueryIdentity(account: owner.id, timeline: .search, filter: filter)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    var entries: [TimelineEntry] = []
    if let userID {
      let identity = UserIdentity(userID: userID)
      var user = UserPatch(id: identity, fetchedAt: timestamp)
      user.username = username.map(FieldInput.value) ?? .missing
      user.name = name.map(FieldInput.value) ?? .missing
      user.visibility = .value(.visible)
      delta.users.append(user)
      if postID == nil {
        entries.append(
          TimelineEntry(
            id: EntryIdentity(query: query, entryID: "entry-user"), sortIndex: "opaque",
            content: .item(.user(identity))))
      }
    }
    if let postID {
      let identity = PostIdentity(postID: postID)
      var post = PostPatch(id: identity)
      if let userID { post.author = .value(UserIdentity(userID: userID)) }
      post.counts[.likes] = .value(1)
      delta.posts.append(post)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-post"), sortIndex: "opaque",
          content: .item(.post(.present(identity), repost: nil))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: timestamp)
    return try await store.archive(binding)
  }

  private func save(
    _ archive: TimelineArchive, owner: AccountRef, cache: TimelineFileCache, date: Date? = nil
  ) async throws {
    let ticket = try await cache.prepareWrite(query: archive.query, owner: owner)
    try await cache.write(archive, ticket: ticket, now: date ?? instant)
  }

  @Test func entityArchivePreservesWindowOrderResidentFirstAndReadOnlyMtime() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    // Write 18 pages (index 0 oldest ... 17 newest), plus an empty page at index 16.
    var paths: [URL] = []
    for index in 0..<18 {
      let archive: TimelineArchive
      if index == 16 {
        archive = try await makeArchive(
          owner: a, filter: "page-\(index)", postID: nil, userID: nil, username: nil)
      } else {
        archive = try await makeArchive(
          owner: a, filter: "page-\(index)", postID: "post-\(index)", userID: "user-\(index)",
          username: "Handle\(index)")
      }
      try await save(archive, owner: a, cache: writer)
      let path = try await writer.location(archive.query)
      let modified = instant.addingTimeInterval(Double(index * 10))
      try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: path.path)
      paths.append(path)
    }
    await writer.close()

    let cold = try TimelineFileCache(root: root, policy: policy(memoryEntries: 4))
    let mtimesBefore = try paths.map {
      try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
    }

    // Repeated misses populate and reuse the bounded lookup index without touching mtime.
    for _ in 0..<2 {
      #expect(
        try await cold.entityArchive(
          query: QueryIdentity(account: a.id, timeline: .post, owner: "missing"), owner: a) == nil)
      #expect(
        try await cold.entityArchive(
          query: QueryIdentity(account: a.id, timeline: .user, owner: "missing"), owner: a) == nil)
      #expect(
        try await cold.entityArchive(
          query: QueryIdentity(account: a.id, timeline: .userName, owner: "missing"), owner: a)
          == nil)
    }
    #expect(await cold.lookupIndexCount == 16)
    #expect(await cold.lookupIndexEstimatedBytes > 0)
    #expect(await cold.lookupIndexEstimatedBytes <= 1_024 * 1_024)

    // Page 0 and 1 fall outside the 16 most recent snapshots (pages 2..17).
    #expect(
      try await cold.entityArchive(
        query: QueryIdentity(account: a.id, timeline: .post, owner: "post-1"), owner: a) == nil)
    // Page 2 (oldest within top 16) matches post, user, and case-insensitive username.
    let hitPost = try await cold.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .post, owner: "post-2"), owner: a)
    #expect(hitPost?.query.filter == "page-2")
    let hitUser = try await cold.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .user, owner: "user-2"), owner: a)
    #expect(hitUser?.query.filter == "page-2")
    let hitName = try await cold.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .userName, owner: "handle2"), owner: a)
    #expect(hitName?.query.filter == "page-2")

    // Resident-first: load older page-3 into memory, write a newer page with the same post-3 on
    // disk via a newer mtime, and verify resident page-3 still wins when present in memory.
    let page3Query = QueryIdentity(account: a.id, timeline: .search, filter: "page-3")
    guard case .hit = try await cold.read(query: page3Query, owner: a, now: instant) else {
      Issue.record("Expected page-3 resident read hit")
      return
    }
    let dupOnDisk = try await makeArchive(
      owner: a, filter: "page-3-newer", postID: "post-3", userID: "user-3", username: "Handle3")
    let dupPath = try await cold.location(dupOnDisk.query)
    let dupEnvelope = TimelineFileCache.Envelope(
      formatVersion: TimelineFileCache.formatVersion, storedAt: instant, archive: dupOnDisk)
    try JSONEncoder().encode(dupEnvelope).write(to: dupPath, options: .atomic)
    try FileManager.default.setAttributes(
      [.modificationDate: instant.addingTimeInterval(999)], ofItemAtPath: dupPath.path)
    let residentHit = try await cold.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .post, owner: "post-3"), owner: a)
    #expect(residentHit?.query.filter == "page-3")

    let mtimesAfter = try paths.map {
      try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date
    }
    #expect(mtimesAfter == mtimesBefore)
    await cold.close()
  }

  @Test func anotherAccountsWritesDoNotRestartLocalLookupsOrHideResults() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    let page = try await makeArchive(
      owner: a, filter: "local", postID: "post-a", userID: "user-a", username: "first")
    let other = try await makeArchive(
      owner: b, filter: "other", postID: "post-b", userID: "user-b", username: "second")
    try await save(page, owner: a, cache: cache)
    let decodes = Mutex(0)
    let interleave: @Sendable (TimelineFileCache.LookupScanStep) async -> Void = { step in
      guard case .afterDecodeSnapshot = step else { return }
      decodes.withLock { $0 += 1 }
      do {
        try await save(other, owner: b, cache: cache)
      } catch {
        Issue.record(error)
      }
    }
    let users = try await cache.mentionSuggestionsForTesting(
      prefix: "", owner: a, now: instant, stepHook: interleave)
    #expect(users.map(\.username) == ["first"])
    #expect(decodes.withLock { $0 } == 1)
    let query = QueryIdentity(account: a.id, timeline: .post, owner: "post-a")
    let hit = try await cache.entityArchiveForTesting(query: query, owner: a, stepHook: interleave)
    #expect(hit?.query == page.query)
    #expect(decodes.withLock { $0 } == 2)
    await cache.close()
  }

  @Test func replacingSnapshotAfterDecodeDiscardsBothEntityAndMentionResults() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    let first = try await makeArchive(
      owner: a, filter: "window", postID: "post-a", userID: "user-a", username: "first")
    let second = try await makeArchive(
      owner: a, filter: "window", postID: "post-b", userID: "user-b", username: "second")
    try await save(second, owner: a, cache: writer)
    let file = try await writer.location(second.query)
    let newData = try Data(contentsOf: file)
    try await save(first, owner: a, cache: writer)
    let original = try Data(contentsOf: file)
    await writer.close()
    let reader = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    let oldQuery = QueryIdentity(account: a.id, timeline: .post, owner: "post-a")
    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let lookup = Task {
      try await reader.entityArchiveForTesting(query: oldQuery, owner: a) { step in
        if case .afterDecodeSnapshot = step { await gate.pauseOnce() }
      }
    }
    await gate.waitUntilPaused()
    try newData.write(to: file, options: .atomic)
    gate.resume()
    #expect(try await lookup.value == nil)

    let mentionGate = TimelineCachePauseGate()
    defer { mentionGate.resume() }
    let suggestions = Task {
      try await reader.mentionSuggestionsForTesting(prefix: "", owner: a, now: instant) { step in
        if case .afterDecodeSnapshot = step { await mentionGate.pauseOnce() }
      }
    }
    await mentionGate.waitUntilPaused()
    try original.write(to: file, options: .atomic)
    mentionGate.resume()
    #expect(try await suggestions.value.map(\.username) == ["first"])
    #expect(
      try await reader.mentionSuggestions(prefix: "", owner: a, now: instant).map(\.username)
        == ["first"])
    await reader.close()
  }

  @Test func sameLengthExternalReplacementAndCorruptValidationFailureAreHandledSafely()
    async throws
  {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let initial = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    let first = try await makeArchive(
      owner: a, filter: "slot-1", postID: "post-aaaa", userID: "user-aaaa", username: "alpha01")
    try await save(first, owner: a, cache: initial)
    let path1 = try await initial.location(first.query)
    let baseMtime = try #require(
      FileManager.default.attributesOfItem(atPath: path1.path)[.modificationDate] as? Date)
    await initial.close()

    let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
    // Populate lookupIndex with a miss for post-bbbb.
    #expect(
      try await cache.entityArchive(
        query: QueryIdentity(account: a.id, timeline: .post, owner: "post-bbbb"), owner: a) == nil)
    #expect(await cache.lookupIndexCount == 1)

    // External in-place same-length replacement with restored modificationDate.
    let originalData = try Data(contentsOf: path1)
    let replacedString = try #require(String(data: originalData, encoding: .utf8))
      .replacingOccurrences(of: "post-aaaa", with: "post-bbbb")
      .replacingOccurrences(of: "user-aaaa", with: "user-bbbb")
      .replacingOccurrences(of: "alpha01", with: "bravo02")
    let replacedData = Data(replacedString.utf8)
    #expect(replacedData.count == originalData.count)
    try replacedData.write(to: path1)
    try FileManager.default.setAttributes([.modificationDate: baseMtime], ofItemAtPath: path1.path)

    let afterReplace = try await cache.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .post, owner: "post-bbbb"), owner: a)
    #expect(afterReplace?.posts.contains { $0.post.id.postID == "post-bbbb" } == true)
    #expect(
      try await cache.entityArchive(
        query: QueryIdentity(account: a.id, timeline: .post, owner: "post-aaaa"), owner: a) == nil)

    // Write a newer snapshot that passes partial ID decode but fails `validate()` (duplicate entry).
    let badArchive = try await makeArchive(
      owner: a, filter: "slot-bad", postID: "post-bbbb", userID: "user-evil", username: "evil99")
    let badPath = try await cache.location(badArchive.query)
    let validBadData = try JSONEncoder().encode(
      TimelineFileCache.Envelope(
        formatVersion: TimelineFileCache.formatVersion, storedAt: instant, archive: badArchive))
    var json = try #require(JSONSerialization.jsonObject(with: validBadData) as? [String: Any])
    var archiveJSON = try #require(json["archive"] as? [String: Any])
    let entriesJSON = try #require(archiveJSON["entries"] as? [Any])
    archiveJSON["entries"] = entriesJSON + entriesJSON
    json["archive"] = archiveJSON
    try JSONSerialization.data(withJSONObject: json).write(to: badPath, options: .atomic)
    try FileManager.default.setAttributes(
      [.modificationDate: baseMtime.addingTimeInterval(60)], ofItemAtPath: badPath.path)

    // Pre-filter miss on bad snapshot, then hit falls through corrupt newer page to valid older page.
    #expect(
      try await cache.entityArchive(
        query: QueryIdentity(account: a.id, timeline: .post, owner: "post-none"), owner: a) == nil)
    let fallback = try await cache.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .post, owner: "post-bbbb"), owner: a)
    #expect(fallback?.query.filter == "slot-1")
    // Mention suggestions must never emit users from the validation-failing snapshot.
    let mentions = try await cache.mentionSuggestions(prefix: "", owner: a, now: instant)
    #expect(mentions.map(\.username) == ["bravo02"])
    await cache.close()
  }

  @Test func isolationConfirmedFactsSymlinksAndCancellationRemainIntact() async throws {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))

    let archiveA = try await makeArchive(
      owner: a, filter: "a-page", postID: "post-a", userID: a.id.userID, username: "oldself",
      name: "Old Self")
    let archiveB = try await makeArchive(
      owner: b, filter: "b-page", postID: "post-b", userID: "user-b", username: "otheracct")
    try await save(archiveA, owner: a, cache: cache)
    try await save(archiveB, owner: b, cache: cache)

    // Account isolation on entityArchive and mentionSuggestions.
    #expect(
      try await cache.entityArchive(
        query: QueryIdentity(account: a.id, timeline: .post, owner: "post-b"), owner: a) == nil)
    #expect(
      try await cache.mentionSuggestions(prefix: "other", owner: a, now: instant).isEmpty)
    #expect(
      try await cache.mentionSuggestions(prefix: "other", owner: b, now: instant).map(\.username)
        == ["otheracct"])

    // Confirmed deletion and own-profile edit take effect without resurrecting stale snapshot state.
    try await cache.savePostDeletion(PostIdentity(postID: "post-a"), owner: a)
    var updatedSelf = UserRecord(id: UserIdentity(userID: a.id.userID))
    updatedSelf.username = "newself"
    updatedSelf.name = "New Self"
    updatedSelf.visibility = .visible
    updatedSelf.fetchedAt = instant.addingTimeInterval(5)
    try await cache.saveOwnProfile(updatedSelf, owner: a)

    let deletedHit = try await cache.entityArchive(
      query: QueryIdentity(account: a.id, timeline: .post, owner: "post-a"), owner: a)
    #expect(
      deletedHit?.posts.first { $0.post.id.postID == "post-a" }?.viewer.visibility
        == .unavailable("deleted"))
    #expect(deletedHit?.posts.first { $0.post.id.postID == "post-a" }?.post.counts.isEmpty == true)
    #expect(
      try await cache.mentionSuggestions(prefix: "new", owner: a, now: instant).map(\.username)
        == ["newself"])
    #expect(try await cache.mentionSuggestions(prefix: "old", owner: a, now: instant).isEmpty)

    // Clearing account A removes only A's lookup index entries; B remains intact.
    try await cache.clear(account: a.id)
    #expect(await cache.lookupIndexCount == 1)
    #expect(
      try await cache.entityArchive(
        query: QueryIdentity(account: b.id, timeline: .post, owner: "post-b"), owner: b) != nil)
    #expect(await cache.lookupIndexCount == 1)

    // Cancellation propagates out of entityArchive during disk scan.
    await #expect(throws: CancellationError.self) {
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.cancelAll()
        group.addTask {
          _ = try await cache.entityArchive(
            query: QueryIdentity(account: b.id, timeline: .post, owner: "missing"), owner: b)
        }
        _ = try await group.next()
      }
    }

    // Symlink snapshot is rejected without following.
    let linkQuery = QueryIdentity(account: b.id, timeline: .search, filter: "symlink-slot")
    let linkPath = try await cache.location(linkQuery)
    let external = root.appendingPathComponent("external-secret")
    try Data("secret".utf8).write(to: external)
    try FileManager.default.createSymbolicLink(at: linkPath, withDestinationURL: external)
    await #expect(throws: TimelineCacheError.unsafePath) {
      _ = try await cache.entityArchive(
        query: QueryIdentity(account: b.id, timeline: .post, owner: "missing"), owner: b)
    }
    #expect(try Data(contentsOf: external) == Data("secret".utf8))
    await cache.close()
  }

  @Test func lookupIndexEnforcesEntryAndByteBoundsAndPurgesMatchingPages() {
    var index = TimelineLookupIndex(maximumEntries: 2, maximumBytes: 1_024)
    let stamp = SnapshotFileStamp(
      dev: 1, ino: 1, size: 100, mtimeSec: 1, mtimeNsec: 0, ctimeSec: 1, ctimeNsec: 0)
    let q1 = QueryIdentity(account: a.id, timeline: .search, filter: "1")
    let q2 = QueryIdentity(account: a.id, timeline: .search, filter: "2")
    let q3 = QueryIdentity(account: b.id, timeline: .search, filter: "3")
    index.storeKeys(account: a.id, fileName: "1.snapshot", stamp: stamp, query: q1, slot: .invalid)
    index.storeKeys(account: a.id, fileName: "2.snapshot", stamp: stamp, query: q2, slot: .invalid)
    #expect(index.count == 2)
    #expect(index.estimatedBytes == 512)
    // Touch 1.snapshot so 2.snapshot becomes the LRU victim.
    #expect(index.keysLookup(for: a.id, fileName: "1.snapshot", stamp: stamp) != nil)
    index.storeKeys(account: b.id, fileName: "3.snapshot", stamp: stamp, query: q3, slot: .invalid)
    #expect(index.count == 2)
    #expect(index.keysLookup(for: a.id, fileName: "2.snapshot", stamp: stamp) == nil)
    #expect(index.keysLookup(for: a.id, fileName: "1.snapshot", stamp: stamp) != nil)
    #expect(index.keysLookup(for: b.id, fileName: "3.snapshot", stamp: stamp) != nil)

    index.removePages { $0.account == a.id }
    #expect(index.count == 1)
    #expect(index.estimatedBytes == 256)
    index.removePages { _ in true }
    #expect(index.count == 0)
    #expect(index.estimatedBytes == 0)
  }

  private func makeUser(
    _ id: String, username: String, name: String? = nil, visibility: UserVisibility = .visible,
    fetchedAt: Date
  ) -> UserRecord {
    var record = UserRecord(id: UserIdentity(userID: id))
    record.username = username
    record.name = name
    record.visibility = visibility
    record.fetchedAt = fetchedAt
    return record
  }

  @Test func coldMentionScanDoesNotBlockResidentReadAndReusesValidatedPagesAfterExpiryAndOverlay()
    async throws
  {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = try TimelineFileCache(root: root, policy: policy(memoryEntries: 4))
    var lastQuery: QueryIdentity?
    for pageIndex in 0..<16 {
      let query = QueryIdentity(account: a.id, timeline: .user, owner: "wide-\(pageIndex)")
      lastQuery = query
      var users: [UserRecord] = []
      users.reserveCapacity(300)
      for authorIndex in 0..<300 {
        let userID =
          (pageIndex == 15 && authorIndex == 0) ? a.id.userID : "user-\(pageIndex)-\(authorIndex)"
        users.append(
          makeUser(
            userID, username: "auth\(pageIndex)u\(authorIndex)",
            name: "Author \(pageIndex)-\(authorIndex)", fetchedAt: instant))
      }
      let archive = TimelineArchive(query: query, users: users, fetchedAt: instant)
      try await save(archive, owner: a, cache: writer, date: instant)
      let path = try await writer.location(query)
      try FileManager.default.setAttributes(
        [.modificationDate: instant.addingTimeInterval(Double(pageIndex * 10))],
        ofItemAtPath: path.path)
    }
    await writer.close()

    let cold = try TimelineFileCache(root: root, policy: policy(memoryEntries: 4))
    let residentQuery = try #require(lastQuery)
    guard case .hit = try await cold.read(query: residentQuery, owner: a, now: instant) else {
      Issue.record("Expected resident read hit before mention scan")
      return
    }

    let gate = TimelineCachePauseGate()
    defer { gate.resume() }
    let coldDecodes = Mutex(0)
    let scanFinished = Mutex(false)
    let scanTask = Task {
      let matches = try await cold.mentionSuggestionsForTesting(
        prefix: "auth", owner: a, now: instant
      ) { step in
        if case .afterDecodeSnapshot = step {
          coldDecodes.withLock { $0 += 1 }
          await gate.pauseOnce()
        }
      }
      scanFinished.withLock { $0 = true }
      return matches
    }
    await gate.waitUntilPaused()

    // While the cold scan is suspended off-actor, a concurrent resident read completes immediately.
    guard case .hit = try await cold.read(query: residentQuery, owner: a, now: instant) else {
      Issue.record("Expected concurrent resident read hit while mention scan paused")
      return
    }
    #expect(!scanFinished.withLock { $0 })

    gate.resume()
    let firstMatches = try await scanTask.value
    #expect(firstMatches.count == 8)
    #expect(coldDecodes.withLock { $0 } == 16)
    #expect(await cold.lookupIndexMentionCount == 16)
    #expect(await cold.lookupIndexKeysCount == 0)
    #expect(await cold.lookupIndexMentionEstimatedBytes <= 1_024 * 1_024)

    // Advancing past the 60s result TTL rebuilds from stamp-validated mention pages with 0 decodes.
    let later = instant.addingTimeInterval(61)
    let expiryDecodes = Mutex(0)
    let secondMatches = try await cold.mentionSuggestionsForTesting(
      prefix: "auth", owner: a, now: later
    ) { step in
      if case .afterDecodeSnapshot = step {
        expiryDecodes.withLock { $0 += 1 }
      }
    }
    #expect(expiryDecodes.withLock { $0 } == 0)
    #expect(secondMatches == firstMatches)

    // Overlay mutation invalidates mentionIndexes but still reuses validated pages with 0 decodes.
    let updatedSelf = makeUser(
      a.id.userID, username: "zselfnew", name: "Self Updated",
      fetchedAt: instant.addingTimeInterval(5))
    try await cold.saveOwnProfile(updatedSelf, owner: a)
    let overlayDecodes = Mutex(0)
    let selfMatches = try await cold.mentionSuggestionsForTesting(
      prefix: "zself", owner: a, now: later
    ) { step in
      if case .afterDecodeSnapshot = step {
        overlayDecodes.withLock { $0 += 1 }
      }
    }
    #expect(overlayDecodes.withLock { $0 } == 0)
    #expect(selfMatches.map(\.username) == ["zselfnew"])
    await cold.close()
  }

  @Test func inFlightMentionScanStopsOnClearRetainCloseAuthorityOverlayWriteAndCancellation()
    async throws
  {
    // 1. clear(account:) mid-scan prevents re-pollution and returns empty.
    do {
      let root = tempRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
      try await save(
        try await makeArchive(
          owner: a, filter: "p1", postID: nil, userID: "u1", username: "alpha01"),
        owner: a, cache: cache)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let task = Task {
        try await cache.mentionSuggestionsForTesting(prefix: "alp", owner: a, now: instant) {
          step in
          if case .afterDecodeSnapshot = step { await gate.pauseOnce() }
        }
      }
      await gate.waitUntilPaused()
      try await cache.clear(account: a.id)
      gate.resume()
      #expect(try await task.value.isEmpty)
      #expect(await cache.lookupIndexCount == 0)
      await cache.close()
    }

    // 2. retainAccounts mid-scan drops cleared account without re-polluting; kept account survives.
    do {
      let root = tempRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
      try await save(
        try await makeArchive(
          owner: a, filter: "a1", postID: nil, userID: "ua", username: "alpha01"),
        owner: a, cache: cache)
      try await save(
        try await makeArchive(
          owner: b, filter: "b1", postID: nil, userID: "ub", username: "bravo01"),
        owner: b, cache: cache)
      #expect(
        try await cache.mentionSuggestions(prefix: "bra", owner: b, now: instant).map(\.username)
          == ["bravo01"])
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let task = Task {
        try await cache.mentionSuggestionsForTesting(prefix: "alp", owner: a, now: instant) {
          step in
          if case .afterDecodeSnapshot = step { await gate.pauseOnce() }
        }
      }
      await gate.waitUntilPaused()
      try await cache.retainAccounts([b.id])
      gate.resume()
      #expect(try await task.value.isEmpty)
      #expect(await cache.lookupIndexCount == 1)
      await cache.close()
    }

    // 3. sessionGeneration advance, authority removal, and close() fail with superseded and do not
    //    pollute lookupIndex.
    for mode in 0..<3 {
      let root = tempRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let authority = CredentialRevisionAuthority()
      authority.record(account: a, revision: 1)
      let cache = try TimelineFileCache(
        root: root, policy: policy(memoryEntries: 0), credentialAuthority: authority)
      try await save(
        try await makeArchive(
          owner: a, filter: "p1", postID: nil, userID: "u1", username: "alpha01"),
        owner: a, cache: cache)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let task = Task {
        try await cache.mentionSuggestionsForTesting(prefix: "alp", owner: a, now: instant) {
          step in
          if case .afterDecodeSnapshot = step { await gate.pauseOnce() }
        }
      }
      await gate.waitUntilPaused()
      switch mode {
      case 0:
        let next = AccountRef(id: a.id, sessionGeneration: 2)
        authority.advanceGeneration(next)
        await cache.synchronizeAccount(next)
      case 1:
        authority.removeAccount(a.id)
      default:
        await cache.close()
      }
      gate.resume()
      await #expect(throws: TimelineCacheError.superseded) {
        _ = try await task.value
      }
      #expect(await cache.lookupIndexCount == 0)
      await cache.close()
    }

    // 4. Overlay edit and new page write mid-scan trigger a retry so stale state is never cached.
    do {
      let root = tempRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
      try await save(
        try await makeArchive(
          owner: a, filter: "p1", postID: nil, userID: a.id.userID, username: "oldself"),
        owner: a, cache: cache)
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let task = Task {
        try await cache.mentionSuggestionsForTesting(prefix: "", owner: a, now: instant) { step in
          if case .afterDecodeSnapshot = step { await gate.pauseOnce() }
        }
      }
      await gate.waitUntilPaused()
      try await cache.saveOwnProfile(
        makeUser(a.id.userID, username: "newself", fetchedAt: instant.addingTimeInterval(5)),
        owner: a)
      try await save(
        try await makeArchive(
          owner: a, filter: "p2", postID: nil, userID: "u2", username: "freshuser"),
        owner: a, cache: cache)
      gate.resume()
      let result = try await task.value
      #expect(Set(result.map(\.username)) == ["freshuser", "newself"])
      // Cached result for the next call within 60s must also contain the updated users.
      let cached = try await cache.mentionSuggestions(prefix: "", owner: a, now: instant)
      #expect(Set(cached.map(\.username)) == ["freshuser", "newself"])
      await cache.close()
    }

    // 5. Cancellation stops after the paused snapshot without decoding remaining pages.
    do {
      let root = tempRoot()
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))
      for idx in 0..<3 {
        try await save(
          try await makeArchive(
            owner: a, filter: "c-\(idx)", postID: nil, userID: "u-\(idx)",
            username: "cancel\(idx)"),
          owner: a, cache: cache)
      }
      let gate = TimelineCachePauseGate()
      defer { gate.resume() }
      let decodedCount = Mutex(0)
      let task = Task {
        try await cache.mentionSuggestionsForTesting(prefix: "cancel", owner: a, now: instant) {
          step in
          if case .afterDecodeSnapshot = step {
            decodedCount.withLock { $0 += 1 }
            await gate.pauseOnce()
          }
        }
      }
      await gate.waitUntilPaused()
      task.cancel()
      gate.resume()
      await #expect(throws: CancellationError.self) {
        _ = try await task.value
      }
      #expect(decodedCount.withLock { $0 } == 1)
      #expect(await cache.lookupIndexCount == 0)
      await cache.close()
    }
  }

  @Test func mentionScanPreservesCapLatestFetchedAtAndListInvalidationWithoutRedecode() async throws
  {
    let root = tempRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy(memoryEntries: 0))

    // Newest page fills the 500-user cap (u-0..u-499) at t=0.
    let newestQuery = QueryIdentity(account: a.id, timeline: .search, filter: "newest")
    let newestUsers = (0..<500).map { idx in
      makeUser("u-\(idx)", username: "first\(idx)", fetchedAt: instant)
    }
    try await save(
      TimelineArchive(query: newestQuery, users: newestUsers, fetchedAt: instant),
      owner: a, cache: cache, date: instant)
    let newestPath = try await cache.location(newestQuery)
    try FileManager.default.setAttributes(
      [.modificationDate: instant.addingTimeInterval(30)], ofItemAtPath: newestPath.path)

    // Older page updates already-collected u-0 with a newer fetchedAt, and adds overflow u-500.
    let olderQuery = QueryIdentity(account: a.id, timeline: .search, filter: "older")
    let olderUsers = [
      makeUser("u-0", username: "updated0", fetchedAt: instant.addingTimeInterval(10)),
      makeUser("u-500", username: "overflow500", fetchedAt: instant.addingTimeInterval(10)),
    ]
    try await save(
      TimelineArchive(query: olderQuery, users: olderUsers, fetchedAt: instant),
      owner: a, cache: cache, date: instant)
    let olderPath = try await cache.location(olderQuery)
    try FileManager.default.setAttributes(
      [.modificationDate: instant.addingTimeInterval(20)], ofItemAtPath: olderPath.path)

    // List members page that will be invalidated by saveListSummary.
    let listQuery = QueryIdentity(account: a.id, timeline: .listMembers, owner: "list-1")
    let listArchive = TimelineArchive(
      query: listQuery,
      users: [makeUser("u-1", username: "listmember1", fetchedAt: instant.addingTimeInterval(20))],
      fetchedAt: instant)
    try await save(listArchive, owner: a, cache: cache, date: instant)
    let listPath = try await cache.location(listQuery)
    try FileManager.default.setAttributes(
      [.modificationDate: instant.addingTimeInterval(10)], ofItemAtPath: listPath.path)

    #expect(
      try await cache.mentionSuggestions(prefix: "updated0", owner: a, now: instant).map(\.username)
        == ["updated0"])
    #expect(
      try await cache.mentionSuggestions(prefix: "overflow", owner: a, now: instant).isEmpty)
    #expect(
      try await cache.mentionSuggestions(prefix: "listmember", owner: a, now: instant).map(
        \.username) == ["listmember1"])

    // Updating the list invalidates the listMembers page using cached ValidatedMentionPages only.
    try await cache.saveListSummary(
      ListSummary(id: "list-1", name: "Edited", ownerID: a.id.userID), owner: a)
    let decodes = Mutex(0)
    let afterListUpdate = try await cache.mentionSuggestionsForTesting(
      prefix: "listmember", owner: a, now: instant
    ) { step in
      if case .afterDecodeSnapshot = step { decodes.withLock { $0 += 1 } }
    }
    #expect(decodes.withLock { $0 } == 0)
    #expect(afterListUpdate.isEmpty)
    #expect(
      try await cache.mentionSuggestions(prefix: "first1", owner: a, now: instant).contains {
        $0.username == "first1"
      })
    await cache.close()
  }

  @Test func batchAdmissionPreventsSequentialScanThrashingOverMentionBudget() {
    let stamp = SnapshotFileStamp(
      dev: 1, ino: 1, size: 100, mtimeSec: 1, mtimeNsec: 0, ctimeSec: 1, ctimeNsec: 0)
    func page(_ idx: Int) -> ValidatedMentionPage {
      let query = QueryIdentity(account: a.id, timeline: .search, filter: "p-\(idx)")
      let archive = TimelineArchive(
        query: query, users: [makeUser("u-\(idx)", username: "user\(idx)", fetchedAt: instant)],
        fetchedAt: instant)
      return ValidatedMentionPage(
        envelope: TimelineFileCache.Envelope(
          formatVersion: TimelineFileCache.formatVersion, storedAt: instant, archive: archive))
    }

    var index = TimelineLookupIndex(
      maximumEntries: 4, maximumBytes: 4_096, maximumMentionEntries: 3,
      maximumMentionBytes: 100_000)
    let window1 = Set((0..<5).map { "\($0).snapshot" })
    let b1 = index.beginBatch()
    for i in 0..<5 {
      let query = QueryIdentity(account: a.id, timeline: .search, filter: "p-\(i)")
      index.storeMention(
        account: a.id, fileName: "\(i).snapshot", stamp: stamp, query: query, page: page(i),
        batch: b1, activeWindow: window1)
    }
    #expect(index.mentionPageCount == 3)

    // Batch 2 scans the same 5 files: prefix 0..2 all hit instead of 0/5 LRU thrashing.
    let b2 = index.beginBatch()
    var hits = 0
    for i in 0..<5 {
      if case .validated = index.mentionLookup(
        for: a.id, fileName: "\(i).snapshot", stamp: stamp, batch: b2)
      {
        hits += 1
      } else {
        let query = QueryIdentity(account: a.id, timeline: .search, filter: "p-\(i)")
        index.storeMention(
          account: a.id, fileName: "\(i).snapshot", stamp: stamp, query: query, page: page(i),
          batch: b2, activeWindow: window1)
      }
    }
    #expect(hits == 3)

    // Batch 3 introduces a brand-new page at index 0: it evicts furthest-back 2.snapshot so 0 & 1
    // still hit cleanly.
    let b3 = index.beginBatch()
    let window3: Set<String> = ["new.snapshot", "0.snapshot", "1.snapshot", "2.snapshot"]
    let newQuery = QueryIdentity(account: a.id, timeline: .search, filter: "p-new")
    index.storeMention(
      account: a.id, fileName: "new.snapshot", stamp: stamp, query: newQuery, page: page(99),
      batch: b3, activeWindow: window3)
    var b3Hits: [String] = []
    for name in ["new.snapshot", "0.snapshot", "1.snapshot", "2.snapshot"] {
      if case .validated = index.mentionLookup(
        for: a.id, fileName: name, stamp: stamp, batch: b3)
      {
        b3Hits.append(name)
      }
    }
    #expect(b3Hits == ["new.snapshot", "0.snapshot", "1.snapshot"])
  }
}

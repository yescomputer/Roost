import Foundation
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostProtocol
import Synchronization
import Testing

@testable import RoostPersistence

struct TimelineFileWorkloadTests {
  @Test func pageWriteFailureClosesTheActualIntervalWithoutClaimingASavedCopy() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let observations = Mutex<[DiagnosticObservation]>([])
    let diagnostics = Diagnostics(category: .persistence) {
      observation in observations.withLock { $0.append(observation) }
    }
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(stage: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }),
      diagnostics: diagnostics)
    let ticket = try await cache.prepareWrite(query: query, owner: owner)
    do {
      try await cache.write(archive(), ticket: ticket, now: now)
      Issue.record("A failed cache write was accepted")
    } catch {
      #expect((error as NSError).code == CocoaError.fileWriteOutOfSpace.rawValue)
    }
    #expect(
      observations.withLock { $0 } == [
        .intervalBegan(.cachePageWrite),
        .event(DiagnosticRecord(event: .cacheWriteFailed, cause: .storage, stage: .cacheWrite)),
        .intervalEnded(.cachePageWrite),
      ])
    #expect(try await cache.storedBytes() == 0)
  }

  private let owner = AccountRef(id: AccountID(userID: "file-workload-owner"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 10_000)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .bookmarks) }
  private var policy: TimelineCachePolicy {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 16 * 1024 * 1024, maximumEntryBytes: 8 * 1024 * 1024, memoryEntries: 0)
  }
  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }
  private func archive(
    query: QueryIdentity? = nil, rows: Int = 2, store: TimelineStore = TimelineStore(),
    likes: Int? = nil, labelBytes: Int = 1024, ownRepost: Bool = false
  ) async throws -> TimelineArchive {
    let query = query ?? self.query
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    var delta = EntityDelta()
    let post = PostIdentity(postID: "workload-post")
    if let likes {
      var patch = PostPatch(id: post)
      patch.counts[.likes] = .value(likes)
      if ownRepost {
        // The owner's own repost is an overlay fact stored on disk, unlike plain observations.
        patch.author = .value(UserIdentity(userID: owner.id.userID))
        patch.repost = .value(.present(PostIdentity(postID: "workload-original")))
      }
      delta.posts = [patch]
    }
    let entries = (0..<rows).map { index in
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-\(index)"), sortIndex: "opaque-\(index)",
        content: .item(
          index == 0 && likes != nil
            ? .post(.present(post), repost: nil)
            : .label(String(repeating: "x", count: labelBytes))))
    }
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh, instructions: [.add(entries)],
          cursors: [.bottom: .value(TimelineCursor(token: "opaque-bottom"))]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: now)
    try await store.setViewport(ViewportAnchor(entryID: "row-0", offset: 1), binding: binding)
    return try await store.archive(binding)
  }
  private func save(_ archive: TimelineArchive, cache: TimelineFileCache) async throws {
    try await cache.write(
      archive, ticket: cache.prepareWrite(query: archive.query, owner: owner), now: now)
  }
  private func read(_ cache: TimelineFileCache, query: QueryIdentity? = nil) async throws
    -> TimelineArchive
  {
    guard
      case .hit(let archive, .fresh) = try await cache.read(
        query: query ?? self.query, owner: owner, now: now)
    else { throw Failure.expectedFreshHit }
    return archive
  }
  private enum Failure: Error { case expectedFreshHit, stagedWrite }

  @Test func repeatedViewportUpdatesNeverRewriteOrSynchronizeTheLargePage() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let initial = try TimelineFileCache(root: root, policy: policy)
    let body = try await archive(rows: 300, labelBytes: 4096)
    try await save(body, cache: initial)
    let path = try await initial.location(query)
    let before = try Data(contentsOf: path)
    #expect(before.count > 1_000_000)
    let identity = try TimelineViewportFile.ContentIdentity(
      path, maximumBytes: policy.maximumEntryBytes)
    await initial.close()
    let synchronizations = Mutex(0)
    let updater = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        synchronizations.withLock { $0 += 1 }
        try file.synchronize()
      }))
    for index in 0..<50 {
      try await updater.updateViewport(
        ViewportAnchor(entryID: "row-299", offset: Double(index)), query: query, owner: owner)
    }
    #expect(synchronizations.withLock { $0 } == 0)
    #expect(try Data(contentsOf: path) == before)
    #expect(
      try TimelineViewportFile.ContentIdentity(path, maximumBytes: policy.maximumEntryBytes)
        == identity)
    #expect(try Data(contentsOf: TimelineViewportFile.location(path)).count < 1024)
    await updater.close()
    let restarted = try TimelineFileCache(root: root, policy: policy)
    let restored = try await read(restarted)
    #expect(restored.viewport == ViewportAnchor(entryID: "row-299", offset: 49))
    #expect(restored.entries == body.entries && restored.cursors == body.cursors)
    #expect(restored.fetchedAt == body.fetchedAt)
    try await restarted.updateViewport(nil, query: query, owner: owner)
    await restarted.close()
    #expect(try await read(TimelineFileCache(root: root, policy: policy)).viewport == nil)
  }

  @Test func viewportDoesNotSupersedeAPendingWriteAndOldSidecarsCannotOverrideNewContent()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let body = try await archive()
    try await save(body, cache: cache)
    let pending = try await cache.prepareWrite(query: query, owner: owner)
    let anchor = ViewportAnchor(entryID: "row-1", offset: 42)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    let path = try await cache.location(query)
    let previous = try TimelineViewportFile.ContentIdentity(
      path, maximumBytes: policy.maximumEntryBytes)
    try await cache.write(body, ticket: pending, now: now)
    #expect(
      try TimelineViewportFile.ContentIdentity(path, maximumBytes: policy.maximumEntryBytes)
        != previous)
    await cache.close()
    let restarted = try TimelineFileCache(root: root, policy: policy)
    #expect(try await read(restarted).viewport == anchor)
    try await save(body.replacingViewport(nil), cache: restarted)
    await restarted.close()
    #expect(try await read(TimelineFileCache(root: root, policy: policy)).viewport == nil)
  }

  @Test func invalidOrForeignViewportFilesLeaveTheOriginalPageUsable() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    let body = try await archive()
    try await save(body, cache: cache)
    let path = try await cache.location(query)
    let sidecar = TimelineViewportFile.location(path)
    try await cache.updateViewport(
      ViewportAnchor(entryID: "row-1", offset: 9), query: query, owner: owner)
    await cache.close()
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: sidecar)) as? [String: Any])
    let foreign = QueryIdentity(account: AccountID(userID: "another"), timeline: .bookmarks)
    object["query"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(foreign))
    let foreignBytes = try JSONSerialization.data(withJSONObject: object)
    let variants = [
      Data("broken".utf8), Data(repeating: 32, count: TimelineViewportFile.maximumBytes + 1),
      foreignBytes,
    ]
    for data in variants {
      try data.write(to: sidecar)
      let probe = try TimelineFileCache(root: root, policy: policy)
      #expect(try await read(probe).viewport == body.viewport)
      await probe.close()
    }
    try FileManager.default.removeItem(at: sidecar)
    let external = root.appendingPathComponent("user-data")
    let original = Data("private user bytes".utf8)
    try original.write(to: external)
    try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: external)
    let reopened = try TimelineFileCache(root: root, policy: policy)
    #expect(try await read(reopened).viewport == body.viewport)
    await #expect(throws: TimelineCacheError.self) {
      try await reopened.updateViewport(nil, query: query, owner: owner)
    }
    #expect(try Data(contentsOf: external) == original)
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    await reopened.synchronizeAccount(next)
    await #expect(throws: TimelineCacheError.superseded) {
      try await reopened.updateViewport(nil, query: query, owner: owner)
    }
  }

  @Test func aFailedViewportStageKeepsThePreviousSidecarAndSnapshot() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root, policy: policy)
    try await save(archive(), cache: cache)
    let anchor = ViewportAnchor(entryID: "row-1", offset: 11)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    let path = try await cache.location(query)
    let before = try Data(contentsOf: path)
    let position = try Data(contentsOf: TimelineViewportFile.location(path))
    await cache.close()
    let failing = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile { data, url in
        try Data(data.prefix(data.count / 2)).write(to: url)
        throw Failure.stagedWrite
      })
    await #expect(throws: Failure.self) {
      try await failing.updateViewport(nil, query: query, owner: owner)
    }
    #expect(try Data(contentsOf: path) == before)
    #expect(try Data(contentsOf: TimelineViewportFile.location(path)) == position)
    await failing.close()
    #expect(try await read(TimelineFileCache(root: root, policy: policy)).viewport == anchor)
  }

  @Test(arguments: [false, true])
  func ordinaryContentWritesSkipSyncAndUnchangedOverlayWritesButConfirmedFactsStayDurable(
    restartBeforeConfirmation: Bool
  )
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let synchronizations = Mutex(0)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        synchronizations.withLock { $0 += 1 }
        try file.synchronize()
      }))
    let body = try await archive()
    try await save(body, cache: cache)
    #expect(synchronizations.withLock { $0 } == 1)  // First account overlay only.
    try await save(body, cache: cache)
    #expect(synchronizations.withLock { $0 } == 1)
    try await save(archive(likes: 1), cache: cache)
    #expect(synchronizations.withLock { $0 } == 1)  // Read observations stay in memory.
    try await save(archive(likes: 1, ownRepost: true), cache: cache)
    #expect(synchronizations.withLock { $0 } == 1)  // A disposable base rewrite.
    let path = try await cache.location(query)
    let active: TimelineFileCache
    if restartBeforeConfirmation {
      await cache.close()
      active = try TimelineFileCache(
        root: root, policy: policy,
        writer: AtomicCacheFile(synchronize: { file in
          synchronizations.withLock { $0 += 1 }
          try file.synchronize()
        }))
    } else {
      active = cache
    }
    var profile = UserRecord(id: UserIdentity(userID: owner.id.userID))
    profile.name = "Confirmed"
    try await active.saveOwnProfile(profile, owner: owner)
    #expect(synchronizations.withLock { $0 } == 2)  // Flush base before appending a durable fact.
    try await save(body, cache: active)
    #expect(synchronizations.withLock { $0 } == 3)  // Durable journal compaction.
    let overlay = try JSONDecoder().decode(
      TimelineCacheOverlay.self,
      from: Data(
        contentsOf: path.deletingLastPathComponent().appendingPathComponent("confirmations.overlay")
      ))
    #expect(overlay.ownProfile?.name == "Confirmed" && overlay.revision == 1)
    #expect(
      !FileManager.default.fileExists(
        atPath: path.deletingLastPathComponent().appendingPathComponent("confirmations.journal")
          .path))
    try await active.updateViewport(
      ViewportAnchor(entryID: "row-1", offset: 13), query: query, owner: owner)
    let result = try await active.cleanup(now: now, force: true)
    #expect(result.removedFiles == 0)
    await active.close()
    let cold = try TimelineFileCache(root: root, policy: policy)
    #expect(try await read(cold).viewport == ViewportAnchor(entryID: "row-1", offset: 13))
    let files = try FileManager.default.contentsOfDirectory(
      at: path.deletingLastPathComponent(), includingPropertiesForKeys: [.fileSizeKey])
    let logicalBytes = try files.reduce(0) {
      $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
    #expect(result.remainingBytes == logicalBytes)
    _ = try await cold.cleanup(now: now.addingTimeInterval(3601), force: true)
    #expect(!FileManager.default.fileExists(atPath: TimelineViewportFile.location(path).path))
  }

  @Test func aFailedBaseSynchronizationRetainsTheConfirmationUntilADurableSave() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let fail = Mutex(false)
    let cache = try TimelineFileCache(
      root: root, policy: policy,
      writer: AtomicCacheFile(synchronize: { file in
        if fail.withLock({ $0 }) { throw Failure.stagedWrite }
        try file.synchronize()
      }))
    let body = try await archive(likes: 1, ownRepost: true)
    try await save(body, cache: cache)
    let path = try await cache.location(query)
    let file = path.deletingLastPathComponent().appendingPathComponent("confirmations.overlay")
    let before = try Data(contentsOf: file)
    var profile = UserRecord(id: UserIdentity(userID: owner.id.userID))
    profile.name = "Confirmed despite local failure"
    fail.withLock { $0 = true }
    await #expect(throws: Failure.self) { try await cache.saveOwnProfile(profile, owner: owner) }
    #expect(try Data(contentsOf: file) == before)
    fail.withLock { $0 = false }
    try await save(body, cache: cache)
    let restored = try JSONDecoder().decode(TimelineCacheOverlay.self, from: Data(contentsOf: file))
    #expect(restored.ownProfile?.name == profile.name && restored.revision == 1)
    await cache.close()
    #expect(try await read(TimelineFileCache(root: root, policy: policy)).posts == body.posts)
  }

  @Test func warmWritesPreserveNewerPostsAcrossSevenResidentPagesWithoutRereadingTheirFiles()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    var previous: [TimelineArchive] = []
    for index in 0..<7 {
      let query = QueryIdentity(account: owner.id, timeline: .search, owner: "page-\(index)")
      previous.append(try await archive(query: query, store: store, likes: 1))
      try await save(archive(query: query, store: store, likes: 2), cache: cache)
    }
    // Deliberately unreadable files make any write-before-read fallback lose the newer value.
    // The seven warm pages must instead merge with their retained in-memory representations.
    for body in previous { try Data("broken".utf8).write(to: await cache.location(body.query)) }
    for body in previous {
      try await save(body, cache: cache)
      #expect(try await read(cache, query: body.query).posts.first?.post.counts[.likes] == 2)
    }
  }

  @Test func residentPageCostEvictsByBytesAsWellAsEntriesWithoutOverflow() {
    var cache = LRUCache<String, Int>(capacity: 8, maximumCost: 5)
    cache.insert(1, for: "a", cost: 2)
    cache.insert(2, for: "b", cost: 3)
    #expect(cache.value(for: "a") == 1)
    cache.insert(3, for: "c", cost: 2)
    #expect(cache.value(for: "b") == nil && cache.cost == 4 && cache.count == 2)
    cache.insert(4, for: "c", cost: 6)
    #expect(cache.value(for: "c") == nil && cache.cost == 2)
    cache.removeAll()
    #expect(cache.cost == 0 && cache.count == 0)
    var large = LRUCache<String, Int>(capacity: 8)
    large.insert(1, for: "large", cost: Int.max)
    large.insert(2, for: "small", cost: 1)
    #expect(large.value(for: "large") == nil && large.cost == 1)
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Synchronization
import Testing

@testable import RoostPersistence

struct TimelineOverlayTests {
  private struct Fixture {
    let root: URL
    let owner: AccountRef
    let store: TimelineStore
    let binding: TimelineBinding
    let cache: TimelineFileCache
    let policy: TimelineCachePolicy
    let post: PostIdentity
    let archive: TimelineArchive
    let now: Date
    var folder: URL {
      get async throws { try await cache.location(binding.query).deletingLastPathComponent() }
    }
  }
  private func fixture(pages: Int = 1) async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let owner = AccountRef(id: AccountID(userID: "synthetic-overlay-owner"), sessionGeneration: 1)
    let post = PostIdentity(postID: "synthetic-overlay-post")
    let store = TimelineStore()
    let policy = TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 60,
      byteCapacity: 4096, maximumEntryBytes: 4096, memoryEntries: 0)
    let cache = try TimelineFileCache(root: root, policy: policy)
    let now = Date()
    var last: (TimelineBinding, TimelineArchive)?
    for index in 0..<pages {
      let query = QueryIdentity(account: owner.id, timeline: .search, owner: "page-\(index)")
      let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
      let ticket = try await store.begin(.refresh, binding: binding)
      var patch = PostPatch(id: post)
      patch.content = .value(
        .plain(
          TextDocument(
            rawText: "Private original body " + String(repeating: "x", count: 1000),
            textRevision: "synthetic-original", indexUnit: .unicodeScalar)))
      patch.counts = [.likes: .value(10), .bookmarks: .value(2)]
      let entry = TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row"), sortIndex: "opaque",
        content: .item(.post(.present(post), repost: nil)))
      var entities = EntityDelta()
      entities.posts = [patch]
      entities.postViewers = [
        PostViewerPatch(
          account: owner.id, post: post,
          fields: [.liked: .value(false), .bookmarked: .value(false)])
      ]
      try await store.commit(
        NormalizedBatch(
          entities: entities,
          patch: TimelinePatch(
            query: query, direction: .refresh, instructions: [.add([entry])],
            cursors: [.bottom: .value(TimelineCursor(token: "opaque-bottom"))]), issues: []),
        ticket: ticket,
        lease: RequestLease(
          credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation), now: now)
      try await store.setViewport(ViewportAnchor(entryID: "row", offset: 12), binding: binding)
      let archive = try await store.archive(binding)
      try await cache.write(
        archive, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
      last = (binding, archive)
    }
    let (binding, archive) = try #require(last)
    return Fixture(
      root: root, owner: owner, store: store, binding: binding, cache: cache, policy: policy,
      post: post,
      archive: archive, now: now)
  }
  private func confirmation(_ f: Fixture, action: PostAction = .like) async throws
    -> ConfirmedPostInteraction
  {
    try #require(
      await f.store.confirmPostInteraction(
        action, value: true, outcome: .applied, post: f.post, account: f.owner
      ).0)
  }
  private func hit(_ value: TimelineCacheRead) throws -> TimelineArchive {
    guard case .hit(let archive, _) = value else { throw CocoaError(.fileReadCorruptFile) }
    return archive
  }

  @Test func confirmationsAppendOnlySmallFactsWithoutReadingOrRewritingPageBodies() async throws {
    let f = try await fixture(pages: 8)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let folder = try await f.folder
    let pages = try FileManager.default.contentsOfDirectory(
      at: folder, includingPropertiesForKeys: nil
    )
    .filter { $0.pathExtension == "snapshot" }
    let originals = try Dictionary(
      uniqueKeysWithValues: pages.map { ($0, try Data(contentsOf: $0)) })
    #expect(originals.values.reduce(0) { $0 + $1.count } > f.policy.byteCapacity)
    // A persisted overlay means even a cold confirmation must not scan this unrelated page.
    let oversized = folder.appendingPathComponent(String(repeating: "a", count: 64) + ".snapshot")
    let unrelated = Data(repeating: 0, count: f.policy.maximumEntryBytes + 1)
    try unrelated.write(to: oversized)
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    try await cold.savePostInteraction(confirmation(f), owner: f.owner)
    for (file, data) in originals { #expect(try Data(contentsOf: file) == data) }
    #expect(try Data(contentsOf: oversized) == unrelated)
    let journal = try Data(contentsOf: folder.appendingPathComponent("confirmations.journal"))
    #expect(journal.count < 2048)
    #expect(!String(decoding: journal, as: UTF8.self).contains("Private original body"))
    await cold.close()
    let reopened = try TimelineFileCache(root: f.root, policy: f.policy)
    let saved = try hit(await reopened.read(query: f.binding.query, owner: f.owner, now: f.now))
    #expect(saved.posts.first?.viewer.fields[.liked] == true)
    #expect(saved.posts.first?.post.counts[.likes] == 11)
    #expect(saved.entries == f.archive.entries && saved.viewport == f.archive.viewport)
  }

  @Test(arguments: [false, true])
  func corruptOrTruncatedJournalsResetThePartitionWithoutExposingSavedContent(truncated: Bool)
    async throws
  {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await f.cache.savePostInteraction(confirmation(f), owner: f.owner)
    let journal = try await f.folder.appendingPathComponent("confirmations.journal")
    var bytes = try Data(contentsOf: journal)
    if truncated { bytes.removeLast() } else { bytes[bytes.count - 1] ^= 1 }
    try bytes.write(to: journal)
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    guard case .miss(.unreadable) = try await cold.read(query: f.binding.query, owner: f.owner)
    else {
      Issue.record("A damaged confirmation journal exposed an unmodified saved page")
      return
    }
    // The disposable partition was reset instead of failing every later read and write.
    #expect(!FileManager.default.fileExists(atPath: journal.deletingLastPathComponent().path))
    guard case .miss(.absent) = try await cold.read(query: f.binding.query, owner: f.owner) else {
      Issue.record("A reset partition still served a page")
      return
    }
    try await cold.write(
      f.archive, ticket: cold.prepareWrite(query: f.binding.query, owner: f.owner))
    _ = try hit(await cold.read(query: f.binding.query, owner: f.owner))
  }

  @Test func aFailedAppendRetainsItsFactAndTheNextSavePersistsBothRevisions() async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let journal = try await f.folder.appendingPathComponent("confirmations.journal")
    try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
    do {
      try await f.cache.savePostInteraction(confirmation(f), owner: f.owner)
      Issue.record("Expected a journal storage failure")
    } catch {}
    #expect(
      try hit(await f.cache.read(query: f.binding.query, owner: f.owner)).posts.first?.viewer
        .fields[.liked] == true)
    try FileManager.default.removeItem(at: journal)
    try await f.cache.savePostInteraction(confirmation(f, action: .bookmark), owner: f.owner)
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    let saved = try hit(await cold.read(query: f.binding.query, owner: f.owner))
    #expect(saved.posts.first?.viewer.fields[.liked] == true)
    #expect(saved.posts.first?.viewer.fields[.bookmarked] == true)
  }

  @Test func scheduledFoldingErasesDeletedBodiesAndRetainsFreshnessAndPositions() async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await f.cache.savePostDeletion(f.post, owner: f.owner)
    let page = try await f.cache.location(f.binding.query)
    #expect(
      String(decoding: try Data(contentsOf: page), as: UTF8.self).contains("Private original body"))
    _ = try await f.cache.cleanup(now: f.now, force: true)
    #expect(
      !String(decoding: try Data(contentsOf: page), as: UTF8.self).contains("Private original body")
    )
    let journal = try await f.folder.appendingPathComponent("confirmations.journal")
    #expect(!FileManager.default.fileExists(atPath: journal.path))
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    let saved = try hit(await cold.read(query: f.binding.query, owner: f.owner, now: f.now))
    #expect(saved.deletedPosts == [f.post] && saved.posts.first?.post.content == nil)
    #expect(saved.fetchedAt == f.archive.fetchedAt && saved.viewport == f.archive.viewport)
    #expect(saved.entries == f.archive.entries && saved.cursors == f.archive.cursors)
  }

  @Test func aRemovedBaseIsRecreatedAndOwnerValidationUsesNoSyntheticQuery() async throws {
    let f = try await fixture(pages: 8)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let folder = try await f.folder
    try FileManager.default.removeItem(at: folder.appendingPathComponent("confirmations.overlay"))
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    try await cold.savePostInteraction(confirmation(f), owner: f.owner)
    try Data(repeating: 0, count: 5000).write(
      to: folder.appendingPathComponent(String(repeating: "b", count: 64) + ".snapshot"))
    try await cold.savePostInteraction(confirmation(f, action: .bookmark), owner: f.owner)
    let replacement = AccountRef(id: f.owner.id, sessionGeneration: 2)
    try await cold.validateOwner(replacement)
    await #expect(throws: TimelineCacheError.superseded) { try await cold.validateOwner(f.owner) }
    await #expect(throws: TimelineCacheError.superseded) {
      try await cold.savePostDeletion(f.post, owner: f.owner)
    }
  }

  @Test func anOlderBaseAndItsJournalAreDiscardedForRereading() async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await f.cache.savePostDeletion(f.post, owner: f.owner)
    let folder = try await f.folder
    let base = folder.appendingPathComponent("confirmations.overlay")
    var json = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: base)) as? [String: Any])
    json["formatVersion"] = TimelineCacheOverlay.currentFormat - 1
    try JSONSerialization.data(withJSONObject: json).write(to: base)
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    try await cold.savePostDeletion(f.post, owner: f.owner)
    let rewritten = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: base)) as? [String: Any])
    #expect(rewritten["formatVersion"] as? Int == TimelineCacheOverlay.currentFormat)
    #expect(rewritten["revision"] as? Int == 0)
  }

  @Test func aJournalWithoutItsBaseResetsThePartitionInsteadOfLookingEmpty() async throws {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    try await f.cache.savePostDeletion(f.post, owner: f.owner)
    // Repeating only the same deletion after a reset can legitimately yield identical bytes.
    try await f.cache.savePostDeletion(PostIdentity(postID: "old-journal-only"), owner: f.owner)
    let folder = try await f.folder
    let journal = folder.appendingPathComponent("confirmations.journal")
    let original = try Data(contentsOf: journal)
    try FileManager.default.removeItem(at: folder.appendingPathComponent("confirmations.overlay"))
    await f.cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    guard case .miss(.unreadable) = try await cold.read(query: f.binding.query, owner: f.owner)
    else {
      Issue.record("A journal without its base exposed a deleted body")
      return
    }
    // The page that predates the lost base went with the partition, so the deleted body cannot
    // return, and new confirmations are recorded again.
    #expect(!FileManager.default.fileExists(atPath: journal.path))
    try await cold.savePostDeletion(f.post, owner: f.owner)
    #expect(
      FileManager.default.fileExists(
        atPath: folder.appendingPathComponent("confirmations.overlay").path))
    let replacement = try Data(contentsOf: journal)
    #expect(replacement != original)
    var replayed = TimelineCacheOverlay(account: f.owner.id)
    try TimelineCacheOverlayJournalRecord.replay(replacement, into: &replayed)
    #expect(replayed.revision == 1)
    #expect(replayed.deletedPosts == [f.post])
    guard case .miss(.absent) = try await cold.read(query: f.binding.query, owner: f.owner) else {
      Issue.record("A reset partition still served a page")
      return
    }
  }

  @Test func failedCompactionsRetainNewFactsUntilABaseSaveWithoutARevisionGap()
    async throws
  {
    let f = try await fixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let calls = Mutex(0)
    let journal = try await f.folder.appendingPathComponent("confirmations.journal")
    await f.cache.close()
    let cache = try TimelineFileCache(
      root: f.root, policy: f.policy,
      writer: AtomicCacheFile { data, url in
        let fail = calls.withLock { value in
          value += 1
          return value <= 2
        }
        if fail { throw CocoaError(.fileWriteUnknown) }
        try AtomicCacheFile.writeStage(data, url)
      })
    _ = try hit(await cache.read(query: f.binding.query, owner: f.owner))
    // Fill the journal after the base is loaded to exercise the bounded compaction path.
    try Data(repeating: 0, count: 8 * 1_024 * 1_024).write(to: journal)
    await #expect(throws: CocoaError.self) {
      try await cache.savePostInteraction(confirmation(f), owner: f.owner)
    }
    #expect(
      try hit(await cache.read(query: f.binding.query, owner: f.owner)).posts.first?.viewer
        .fields[.liked] == true)
    await #expect(throws: CocoaError.self) {
      try await cache.savePostInteraction(confirmation(f, action: .bookmark), owner: f.owner)
    }
    #expect(
      try hit(await cache.read(query: f.binding.query, owner: f.owner)).posts.first?.viewer
        .fields[.bookmarked] == true)
    try await cache.invalidatePostManagement(f.post, owner: f.owner, profileChanged: false)
    await cache.close()
    let cold = try TimelineFileCache(root: f.root, policy: f.policy)
    let saved = try hit(await cold.read(query: f.binding.query, owner: f.owner))
    #expect(saved.posts.first?.viewer.fields[.liked] == true)
    #expect(saved.posts.first?.viewer.fields[.bookmarked] == true)
    #expect(calls.withLock { $0 } == 3)
  }
}

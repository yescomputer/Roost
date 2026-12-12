import Foundation
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostPersistence

struct TimelineViewportDeduplicationTests {
  private let owner = AccountRef(id: AccountID(userID: "vp-dedup-owner"), sessionGeneration: 1)
  private let now = Date(timeIntervalSince1970: 20_000)
  private var query: QueryIdentity { QueryIdentity(account: owner.id, timeline: .home) }
  private var policy: TimelineCachePolicy {
    TimelineCachePolicy(
      readFreshness: 300, retention: 3600, cleanupInterval: 0,
      byteCapacity: 16 * 1024 * 1024, maximumEntryBytes: 8 * 1024 * 1024, memoryEntries: 0)
  }

  private func root() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  }

  private func archive(anchor: ViewportAnchor? = nil, text: String = "v1") async throws
    -> TimelineArchive
  {
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let entries = [
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-0"), sortIndex: "1",
        content: .item(.label(text))),
      TimelineEntry(
        id: EntryIdentity(query: query, entryID: "row-1"), sortIndex: "0",
        content: .item(.label(text))),
    ]
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      now: now)
    try await store.setViewport(anchor, binding: binding)
    return try await store.archive(binding)
  }

  private final class Writes: Sendable {
    private let count = Mutex(0)
    var total: Int { count.withLock { $0 } }
    func reset() { count.withLock { $0 = 0 } }
    var writer: AtomicCacheFile {
      AtomicCacheFile(stage: { [self] data, url in
        count.withLock { $0 += 1 }
        try AtomicCacheFile.writeStage(data, url, synchronize: nil)
      })
    }
  }

  private func readViewport(_ root: URL) async throws -> ViewportAnchor? {
    let reader = try TimelineFileCache(root: root, policy: policy)
    do {
      let result = try await reader.read(query: query, owner: owner, now: now)
      await reader.close()
      guard case .hit(let saved, _) = result else {
        Issue.record("Expected cache hit")
        return nil
      }
      return saved.viewport
    } catch {
      await reader.close()
      throw error
    }
  }

  @Test func repeatedIdenticalViewportUpdatesSkipRedundantAtomicWrites() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let initial = try TimelineFileCache(root: root, policy: policy)
    let body = try await archive(anchor: ViewportAnchor(entryID: "row-0", offset: 1))
    try await initial.write(
      body, ticket: initial.prepareWrite(query: query, owner: owner), now: now)
    await initial.close()

    let writes = Writes()
    let cache = try TimelineFileCache(
      root: root, policy: policy, writer: writes.writer)
    let anchor = ViewportAnchor(entryID: "row-1", offset: 42)
    for _ in 0..<50 {
      try await cache.updateViewport(anchor, query: query, owner: owner)
    }
    #expect(writes.total == 1)

    for _ in 0..<10 {
      try await cache.updateViewport(nil, query: query, owner: owner)
    }
    #expect(writes.total == 2)

    let changed = ViewportAnchor(entryID: "row-0", offset: 7)
    try await cache.updateViewport(changed, query: query, owner: owner)
    #expect(writes.total == 3)
    await cache.close()

    #expect(try await readViewport(root) == changed)
  }

  @Test func viewportRewritesWhenSidecarMissingCorruptOversizedForeignOrContentChanged()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = Writes()
    let cache = try TimelineFileCache(
      root: root, policy: policy, writer: writes.writer)
    let bodyV1 = try await archive(anchor: ViewportAnchor(entryID: "row-0", offset: 1), text: "v1")
    try await cache.write(
      bodyV1, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    let path = try await cache.location(query)
    let sidecar = TimelineViewportFile.location(path)
    writes.reset()

    let anchor = ViewportAnchor(entryID: "row-1", offset: 19)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 1)

    // 1. Deleted sidecar must be rewritten.
    try FileManager.default.removeItem(at: sidecar)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 2)

    // 2. Corrupt sidecar must be rewritten.
    try Data("broken".utf8).write(to: sidecar)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 3)

    // 3. Oversized sidecar must be rewritten.
    try Data(repeating: 32, count: TimelineViewportFile.maximumBytes + 1).write(to: sidecar)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 4)

    // 4. Foreign-query sidecar must be rewritten.
    let identity = try TimelineViewportFile.ContentIdentity(
      path, maximumBytes: policy.maximumEntryBytes)
    let foreign = QueryIdentity(account: AccountID(userID: "other"), timeline: .home)
    let wrongQuery = TimelineViewportFile(
      formatVersion: TimelineViewportFile.currentFormat, query: foreign, content: identity,
      anchor: anchor)
    try JSONEncoder().encode(wrongQuery).write(to: sidecar)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 5)

    // 5. Old formatVersion sidecar must be rewritten.
    let oldFormat = TimelineViewportFile(
      formatVersion: TimelineViewportFile.currentFormat - 1, query: query, content: identity,
      anchor: anchor)
    try JSONEncoder().encode(oldFormat).write(to: sidecar)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == 6)

    // 6. Snapshot content change invalidates the old sidecar identity and forces rewrite.
    let bodyV2 = try await archive(anchor: ViewportAnchor(entryID: "row-0", offset: 1), text: "v2")
    try await cache.write(
      bodyV2, ticket: cache.prepareWrite(query: query, owner: owner), now: now)
    let afterContentWrite = writes.total
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == afterContentWrite + 1)
    try await cache.updateViewport(anchor, query: query, owner: owner)
    #expect(writes.total == afterContentWrite + 1)

    await cache.close()
    #expect(try await readViewport(root) == anchor)
  }

  @Test func viewportSkipPathPreservesAuthorityCancellationSymlinkSizeAndPendingWriteAdoption()
    async throws
  {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let authority = CredentialRevisionAuthority()
    authority.record(account: owner, revision: 1)
    let initial = try TimelineFileCache(
      root: root, policy: policy, credentialAuthority: authority)
    let anchorA = ViewportAnchor(entryID: "row-0", offset: 1)
    let anchorB = ViewportAnchor(entryID: "row-1", offset: 25)
    let body = try await archive(anchor: anchorA)
    try await initial.write(
      body, ticket: initial.prepareWrite(query: query, owner: owner), now: now)
    try await initial.updateViewport(anchorB, query: query, owner: owner)
    await initial.close()

    // Cold instance: skipping a matching updateViewport must still populate latestViewports so a
    // pending content write adopts anchorB instead of reverting to anchorA.
    let coldWrites = Writes()
    let cold = try TimelineFileCache(
      root: root, policy: policy, writer: coldWrites.writer,
      credentialAuthority: authority)
    let pending = try await cold.prepareWrite(query: query, owner: owner)
    try await cold.updateViewport(anchorB, query: query, owner: owner)
    #expect(coldWrites.total == 0)
    try await cold.write(body, ticket: pending, now: now)
    await cold.close()
    #expect(try await readViewport(root) == anchorB)

    // Verify ownership, size limit, cancellation, symlink, and authority revocation on skip path.
    let checks = try TimelineFileCache(
      root: root, policy: policy, credentialAuthority: authority)
    try await checks.updateViewport(anchorB, query: query, owner: owner)
    let wrongOwner = AccountRef(id: AccountID(userID: "wrong-owner"), sessionGeneration: 1)
    await #expect(throws: TimelineCacheError.wrongOwner) {
      try await checks.updateViewport(anchorB, query: query, owner: wrongOwner)
    }
    let hugeAnchor = ViewportAnchor(
      entryID: String(repeating: "a", count: TimelineViewportFile.maximumBytes + 1), offset: 0)
    await #expect(throws: TimelineCacheError.oversized) {
      try await checks.updateViewport(hugeAnchor, query: query, owner: owner)
    }

    let cancelledTask = Task {
      try? await Task.sleep(for: .seconds(10))
      try await checks.updateViewport(anchorB, query: query, owner: owner)
    }
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
      try await cancelledTask.value
    }

    let path = try await checks.location(query)
    let sidecar = TimelineViewportFile.location(path)
    let external = root.appendingPathComponent("external")
    let externalBytes = Data("untouched".utf8)
    try externalBytes.write(to: external)
    try? FileManager.default.removeItem(at: sidecar)
    try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: external)
    await #expect(throws: TimelineCacheError.unsafePath) {
      try await checks.updateViewport(anchorB, query: query, owner: owner)
    }
    #expect(try Data(contentsOf: external) == externalBytes)
    try FileManager.default.removeItem(at: sidecar)

    // Restore valid matching sidecar, then verify session superseding and authority revocation.
    try await checks.updateViewport(anchorB, query: query, owner: owner)
    let nextGen = AccountRef(id: owner.id, sessionGeneration: 2)
    authority.record(account: nextGen, revision: 1)
    await checks.synchronizeAccount(nextGen)
    await #expect(throws: TimelineCacheError.superseded) {
      try await checks.updateViewport(anchorB, query: query, owner: owner)
    }
    try await checks.updateViewport(anchorB, query: query, owner: nextGen)
    authority.removeAccount(owner.id)
    await #expect(throws: TimelineCacheError.superseded) {
      try await checks.updateViewport(anchorB, query: query, owner: nextGen)
    }
    await checks.close()
  }
}

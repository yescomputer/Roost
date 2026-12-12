import Foundation
import RoostDomain
import RoostIdentity
import Synchronization
import Testing

@testable import RoostApplication
@testable import RoostPersistence

private actor SyntheticTimelineSource: TimelineDataSource {
  var rowCount: Int
  var liked: Bool

  init(rowCount: Int, liked: Bool = true) {
    self.rowCount = rowCount
    self.liked = liked
  }

  func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
    let query = ticket.binding.query
    var entries: [TimelineEntry] = []
    var delta = EntityDelta()
    if query.timeline == .post, let postID = query.owner {
      let id = PostIdentity(postID: postID)
      delta.posts.append(PostPatch(id: id))
      delta.postViewers.append(
        PostViewerPatch(account: query.account, post: id, fields: [.liked: .value(liked)]))
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "entry-" + postID), sortIndex: "0",
          content: .item(.post(.present(id), repost: nil))))
    }
    for index in 0..<rowCount {
      let id = PostIdentity(postID: "p-\(index)")
      let author = UserIdentity(userID: "u-\(index)")
      var patch = PostPatch(id: id)
      patch.author = .value(author)
      patch.counts[.likes] = .value(index)
      delta.posts.append(patch)
      var user = UserPatch(id: author, fetchedAt: Date(timeIntervalSince1970: 5_000))
      user.name = .value("User \(index)")
      delta.users.append(user)
      entries.append(
        TimelineEntry(
          id: EntryIdentity(query: query, entryID: "row-\(index)"),
          sortIndex: "\(rowCount - index)",
          content: .item(.post(.present(id), repost: nil))))
    }
    return TimelineReadDelivery(
      batch: NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add(entries)]),
        issues: []),
      lease: RequestLease(
        credential: CredentialRef(
          account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation),
      receivedAt: Date())
  }

  func validate(_ lease: RequestLease) async throws {}
}

private final class CloseStageGate: Sendable {
  private struct State: Sendable {
    var entered = false
    var waiter: CheckedContinuation<Void, Never>?
  }
  private let state = Mutex(State())
  private let semaphore = DispatchSemaphore(value: 0)

  func enterAndWait() {
    let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
      s.entered = true
      let w = s.waiter
      s.waiter = nil
      return w
    }
    waiter?.resume()
    _ = semaphore.wait(timeout: .now() + .seconds(10))
  }

  func waitUntilEntered() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let entered = state.withLock { s -> Bool in
        if s.entered { return true }
        s.waiter = continuation
        return false
      }
      if entered { continuation.resume() }
    }
  }

  func release() {
    semaphore.signal()
  }
}

struct TimelineReaderCloseTests {
  private let owner = AccountRef(id: AccountID(userID: "reader-close-owner"), sessionGeneration: 1)

  @Test func closeProbeUnbindsWithoutBuildingSnapshotOrOverwritingSavedViewport() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try TimelineFileCache(root: root)
    let store = TimelineStore()
    let source = SyntheticTimelineSource(rowCount: 40, liked: true)
    let reader = TimelineReader(store: store, cache: cache, source: source)

    let post = PostIdentity(postID: "probe-post")
    let postQuery = QueryIdentity(account: owner.id, timeline: .post, owner: post.postID)
    let savedAnchor = ViewportAnchor(entryID: "row-5", offset: 18)
    let page = try await reader.open(slotID: UUID(), query: postQuery, account: owner)
    #expect(try await reader.load(.refresh, binding: page))
    await reader.close(page, viewport: savedAnchor, observation: 1)

    let buildsBeforeProbe = await store.snapshotProjectionBuildCount
    let liked = try await reader.postInteractionState(
      PostInteractionTarget(owner: owner, post: post, action: .like))
    #expect(liked)
    #expect(await store.snapshotProjectionBuildCount == buildsBeforeProbe)
    #expect(await store.bindingCount == 0)

    if case .hit(let restored, _) = try await cache.read(query: postQuery, owner: owner) {
      #expect(restored.viewport == savedAnchor)
    } else {
      Issue.record("Expected saved post page to remain intact after probe")
    }
    await cache.close()
  }

  @Test func readerCloseSkipsArchiveRebuildAndPreservesEmptyNilObservationAndSerialization()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = CloseStageGate()
    defer { gate.release() }
    let blockEnabled = Mutex(false)
    let blockAnchor = ViewportAnchor(entryID: "row-20", offset: 99)
    let cache = try TimelineFileCache(
      root: root, policy: .standard,
      writer: AtomicCacheFile(stage: { data, temporary in
        try AtomicCacheFile.writeStage(data, temporary, synchronize: nil)
        if blockEnabled.withLock({ $0 }), data.range(of: Data("\"row-20\"".utf8)) != nil {
          gate.enterAndWait()
        }
      }))
    let store = TimelineStore()
    let source = SyntheticTimelineSource(rowCount: 300)
    let reader = TimelineReader(store: store, cache: cache, source: source)
    let query = QueryIdentity(account: owner.id, timeline: .home)

    // 1. Closing a 300-post page does not build a snapshot/archive and honors observation order.
    let first = try await reader.open(slotID: UUID(), query: query, account: owner)
    #expect(try await reader.load(.refresh, binding: first))
    let anchor10 = ViewportAnchor(entryID: "row-10", offset: 14)
    let staleAnchor = ViewportAnchor(entryID: "row-1", offset: 2)
    try await reader.viewport(anchor10, binding: first, observation: 5)
    let buildsBeforeClose = await store.snapshotProjectionBuildCount
    await reader.close(first, viewport: staleAnchor, observation: 3)
    #expect(await store.snapshotProjectionBuildCount == buildsBeforeClose)
    #expect(await store.bindingCount == 0)
    if case .hit(let saved, _) = try await cache.read(query: query, owner: owner) {
      #expect(saved.viewport == anchor10)
    } else {
      Issue.record("Expected saved home page")
    }

    // 2. Closing a non-empty page with nil anchor clears the saved viewport without archive build.
    let second = try await reader.open(slotID: UUID(), query: query, account: owner)
    _ = try await reader.restore(second)
    let buildsBeforeClear = await store.snapshotProjectionBuildCount
    await reader.close(second, viewport: nil, observation: 6)
    #expect(await store.snapshotProjectionBuildCount == buildsBeforeClear)
    if case .hit(let cleared, _) = try await cache.read(query: query, owner: owner) {
      #expect(cleared.viewport == nil)
    } else {
      Issue.record("Expected saved home page after clearing viewport")
    }

    // 3. Closing an empty page does not overwrite an existing saved viewport.
    try await cache.updateViewport(anchor10, query: query, owner: owner)
    let empty = try await reader.open(slotID: UUID(), query: query, account: owner)
    await reader.close(empty, viewport: nil, observation: 1)
    #expect(await store.bindingCount == 0)
    if case .hit(let preserved, _) = try await cache.read(query: query, owner: owner) {
      #expect(preserved.viewport == anchor10)
    } else {
      Issue.record("Expected saved viewport to survive empty-page close")
    }

    // 4. Per-query close serialization ensures restore observes the closing viewport write.
    let third = try await reader.open(slotID: UUID(), query: query, account: owner)
    _ = try await reader.restore(third)
    blockEnabled.withLock { $0 = true }
    let closingTask = Task {
      await reader.close(third, viewport: blockAnchor, observation: 10)
    }
    await gate.waitUntilEntered()
    let fourth = try await reader.open(slotID: UUID(), query: query, account: owner)
    let restoreFinished = Mutex(false)
    let restoreTask = Task {
      let state = try await reader.restore(fourth)
      restoreFinished.withLock { $0 = true }
      return state
    }
    try await Task.sleep(for: .milliseconds(20))
    #expect(restoreFinished.withLock { $0 } == false)
    gate.release()
    await closingTask.value
    _ = try await restoreTask.value
    #expect(try await store.viewport(fourth) == blockAnchor)
    await reader.close(fourth)
    await cache.close()
  }
}

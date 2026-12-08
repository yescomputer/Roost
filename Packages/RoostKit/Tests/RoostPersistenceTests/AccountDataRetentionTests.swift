import Dispatch
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostProtocol
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

struct AccountDataRetentionTests {
  private let instant = Date(timeIntervalSince1970: 1_000)

  private func install(_ id: String, store: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  private func remove(_ account: AccountID, store: PersistenceActor) async throws {
    let row = try #require(
      try await store.loadAccounts().accounts.first { $0.registration.id == account })
    let plan = try await store.beginRemoval(account: account, expected: row.revision)
    try await store.completeRemoval(account: account, expected: plan.revision)
  }

  private func observation(_ owner: AccountRef, post: String) -> SeenObservation {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    return SeenObservation(
      owner: owner,
      occurrence: OccurrenceIdentity(
        entry: EntryIdentity(query: query, entryID: post), post: PostIdentity(postID: post),
        sortIndex: "1"), observedAt: instant)
  }

  private func media(_ owner: AccountRef?, _ name: String) -> MediaByteKey {
    MediaByteKey(
      scope: owner.map { .account($0.id) } ?? .publicResource, resource: "fixture:" + name,
      variant: "original")
  }

  /// A snapshot whose bottom cursor is an opaque "token" string, like every paged timeline.
  private func snapshot(_ owner: AccountRef) async throws -> TimelineArchive {
    let query = QueryIdentity(account: owner.id, timeline: .home)
    let store = TimelineStore()
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "entry"), sortIndex: "1",
                content: .item(.label("cached")))
            ])
          ], cursors: [.bottom: .value(TimelineCursor(token: "cursor-token-" + owner.id.userID))]),
        issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation), now: instant)
    return try await store.archive(binding)
  }

  @Test func test_SESSION_06_removalDeletesReadingHistoryAndMediaWithTheAccountOnly()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("r.store"))
    let first = try await install("100001", store: database)
    let second = try await install("100002", store: database)
    let seen = try SeenStore(persistence: database)
    let history = seen.readingHistory
    for owner in [first, second] {
      let event = observation(owner, post: owner == first ? "a" : "b")
      let ticket = try #require(try await history.ticket(owner: owner, startedAt: instant))
      let receipt = try await seen.observe(event)
      try await history.record(
        event, receipt: receipt,
        content: ReadingHistoryContent(
          text: owner.id.userID, authorName: nil, authorHandle: nil, kinds: [.text]), ticket: ticket
      )
    }
    let cache = try MediaDiskCache(persistence: database, root: root, clock: { self.instant })
    try await cache.store(Data("first".utf8), for: media(first, "a"), owner: first)
    try await cache.store(Data("second".utf8), for: media(second, "b"), owner: second)
    try await cache.store(Data("public".utf8), for: media(nil, "p"))

    try await remove(first.id, store: database)
    // The rows went in the removal's own save; the files follow with the retention pass.
    let returning = try await install("100001", store: database, generation: 2)
    await #expect(throws: ReadingHistoryError.superseded) {
      try await history.read(owner: first, now: instant)
    }
    try await history.retainAccounts([returning.id, second.id])
    await history.synchronize(returning)
    #expect(try await history.read(owner: returning, now: instant).entries.isEmpty)
    #expect(
      try await history.read(owner: second, now: instant).entries.first?.content?.text
        == second.id.userID)
    #expect(try await seen.snapshot(owner: returning).occurrences.isEmpty)
    #expect(try await cache.load(media(returning, "a"), owner: returning) == nil)
    let namespace = root.appendingPathComponent("roost-media-v1")
      .appendingPathComponent(PersistenceActor.mediaNamespace(first.id))
    #expect(FileManager.default.fileExists(atPath: namespace.path))
    try await cache.retainAccounts([second.id])
    #expect(!FileManager.default.fileExists(atPath: namespace.path))
    // The other account and public media are untouched.
    #expect(try await seen.snapshot(owner: second).occurrences.count == 1)
    #expect(try await cache.load(media(second, "b"), owner: second)?.data == Data("second".utf8))
    #expect(try await cache.load(media(nil, "p"))?.data == Data("public".utf8))
  }

  @Test func test_STORAGE_12_retentionFollowsAccountsNotTokenNamedData() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("t.store"))
    let kept = try await install("100001", store: database)
    let gone = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    let timelines = try TimelineFileCache(root: root)
    for owner in [kept, gone] {
      let ticket = try await timelines.prepareWrite(
        query: QueryIdentity(account: owner.id, timeline: .home), owner: owner)
      try await timelines.write(snapshot(owner), ticket: ticket, now: instant)
    }
    // A late observation for an account that is already gone is swept as well.
    let seen = try SeenStore(persistence: database)
    _ = try await seen.observe(observation(gone, post: "late"))
    _ = try await seen.observe(observation(kept, post: "kept"))

    try await timelines.retainAccounts([kept.id])
    try await seen.retainAccounts([kept.id])
    let query = QueryIdentity(account: kept.id, timeline: .home)
    guard
      case .hit(let archive, _) = try await timelines.read(query: query, owner: kept, now: instant)
    else {
      Issue.record("The kept account's snapshot must survive")
      return
    }
    #expect(archive.cursors[.bottom] == TimelineCursor(token: "cursor-token-100001"))
    let removed = try await timelines.read(
      query: QueryIdentity(account: gone.id, timeline: .home), owner: gone, now: instant)
    guard case .miss(.absent) = removed else {
      Issue.record("The removed account's snapshot must be gone")
      return
    }
    #expect(try await seen.snapshot(owner: gone).occurrences.isEmpty)
    #expect(try await seen.snapshot(owner: kept).occurrences.count == 1)
  }

  @Test(arguments: [false, true])
  func removalRejectsOldWritesInExistingAndLazilyCreatedWorkers(createdBeforeRemoval: Bool)
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("retired-workload", store: database)
    let seen = try SeenStore(persistence: database)
    let cache = try MediaDiskCache(persistence: database, root: root)
    let key = media(owner, "retired")
    if createdBeforeRemoval {
      _ = try await seen.observe(observation(owner, post: "before"))
      try await cache.store(Data("before".utf8), for: key, owner: owner)
    }
    try await remove(owner.id, store: database)
    await #expect(throws: SeenError.superseded) {
      try await seen.observe(observation(owner, post: "after"))
    }
    await #expect(throws: MediaCacheError.superseded) {
      try await cache.store(Data("after".utf8), for: key, owner: owner)
    }
    await #expect(throws: ReadingHistoryError.superseded) {
      try await seen.readingHistory.ticket(owner: owner)
    }
    let returning = try await install("retired-workload", store: database, generation: 2)
    try await seen.readingHistory.retainAccounts([returning.id])
    #expect(try await seen.snapshot(owner: returning).occurrences.isEmpty)
    #expect(try await cache.load(key, owner: returning) == nil)
    #expect(try await seen.readingHistory.ticket(owner: returning) != nil)
  }
}

private final class OpenExecutionGate: Sendable {
  private struct State: Sendable {
    var entered = false
    var observations = 0
    var sawMainThread = false
    var releasedInTime = false
  }
  private let state = Mutex(State())
  private let allowFinish = DispatchSemaphore(value: 0)

  var entered: Bool { state.withLock(\.entered) }
  var observations: Int { state.withLock(\.observations) }
  var sawMainThread: Bool { state.withLock(\.sawMainThread) }
  var releasedInTime: Bool { state.withLock(\.releasedInTime) }

  func record(onMainThread: Bool) {
    let shouldHold = state.withLock { current -> Bool in
      current.observations += 1
      current.sawMainThread = current.sawMainThread || onMainThread
      let first = !current.entered
      current.entered = true
      return first
    }
    guard shouldHold else { return }
    let waited = allowFinish.wait(timeout: .now() + .seconds(5))
    state.withLock { $0.releasedInTime = (waited == .success) }
  }

  func release() { allowFinish.signal() }
}

struct StorageResponsivenessTests {
  /// Opening an existing store, including SwiftData's own migration of a changed model, runs
  /// off the main actor, so a page on the main actor keeps running (and can show Loading).
  @Test @MainActor func test_STORAGE_11_openingRunsOffTheMainActor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("accounts.store")
    do {
      let old = try await PersistenceActor.open(url: url)
      for index in 0..<300 {
        let account = AccountRef(id: AccountID(userID: "\(100_000 + index)"), sessionGeneration: 1)
        let context = UUID()
        try await old.beginLogin(account: account.id, contextID: context)
        try await old.installLogin(
          AccountMetadata(
            registration: AccountRegistration(id: account.id, loginContextID: context),
            credential: CredentialRef(
              account: account, audience: .xWeb, mode: .cookie, revision: 1),
            vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
        try await old.commitLogin(contextID: context)
        try await old.finishLoginCleanup(contextID: context)
      }
    }
    let gate = OpenExecutionGate()
    let opening = Task { @MainActor in
      try await PersistenceActor.open(url: url) { onMainThread in
        gate.record(onMainThread: onMainThread)
      }
    }
    defer { gate.release() }
    while !gate.entered {
      await Task.yield()
    }
    var ticks = 0
    for _ in 0..<20 {
      ticks += 1
      await Task.yield()
    }
    gate.release()
    let database = try await opening.value
    #expect(gate.observations == 2)
    #expect(!gate.sawMainThread)
    #expect(gate.releasedInTime)
    #expect(ticks == 20)
    #expect(try await database.loadAccounts().accounts.count == 300)
  }
}

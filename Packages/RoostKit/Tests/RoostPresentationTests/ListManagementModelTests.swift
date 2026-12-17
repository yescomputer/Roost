import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostNetworking
import RoostPlatform
import RoostProtocol
import Testing

@testable import RoostPersistence
@testable import RoostUI

private actor ModelLists: ListManaging {
  private let holds: Bool
  private var waiting: CheckedContinuation<Void, Never>?
  private var limited: Bool
  private var failSetMember: Bool
  private let starts = AsyncStream<Void>.makeStream()
  private(set) var creates = 0
  init(holds: Bool = false, limited: Bool = false, failSetMember: Bool = false) {
    self.holds = holds
    self.limited = limited
    self.failSetMember = failSetMember
  }
  func setLimited(_ limited: Bool) { self.limited = limited }
  func setFailSetMember(_ fail: Bool) { self.failSetMember = fail }
  func started() -> AsyncStream<Void> { starts.stream }
  func finish() {
    waiting?.resume()
    waiting = nil
  }
  func read(_ list: String, owner: AccountRef) -> ListSummary {
    ListSummary(id: list, name: "New", isPrivate: true, ownerID: owner.id.userID)
  }
  func create(_ details: ListDetails, owner: AccountRef) async throws -> ListSummary {
    creates += 1
    if limited { throw RequestFailure.scheduling(.localThrottle(retryAfter: .seconds(30))) }
    if holds {
      await withCheckedContinuation {
        waiting = $0
        starts.continuation.yield(())
      }
    }
    return read("list", owner: owner)
  }
  func resumeCreation(owner: AccountRef) -> ListSummary? { nil }
  func recoverCreation(_ list: String, owner: AccountRef) -> ListSummary {
    read(list, owner: owner)
  }
  func update(_ list: String, details: ListDetails, owner: AccountRef) -> ListSummary {
    read(list, owner: owner)
  }
  func delete(_ list: String, owner: AccountRef) {}
  func resumeDeletion(_ list: String, owner: AccountRef) -> Bool { false }
  func setMember(_ desired: Bool, user: UserIdentity, list: String, owner: AccountRef)
    async throws -> ListSummary
  {
    if failSetMember { throw ListManagementError.rejected }
    return read(list, owner: owner)
  }
}
private struct UnusedListSource: TimelineDataSource {
  func fetch(_ ticket: TimelineLoadTicket) throws -> TimelineReadDelivery {
    throw TimelineReadError.unconfigured
  }
  func validate(_ lease: RequestLease) {}
}

@MainActor struct ListManagementModelTests {
  private let owner = AccountRef(id: AccountID(userID: "synthetic-owner"), sessionGeneration: 1)
  private let details = ListDetails(name: "New", description: "", isPrivate: true)
  @Test func localThrottleBlocksRepeatedSubmissionsWithoutStartingUnrelatedReads() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: UnusedListSource())
    await reader.synchronizeAccount(owner)
    let source = ModelLists(limited: true)
    let model = ListManagementModel(manager: source, reader: reader, owner: owner)
    #expect(await model.create(details, owner: owner) == nil)
    #expect(model.cooldown.waiting && !model.busy)
    #expect(await model.create(details, owner: owner) == nil)
    #expect(await source.creates == 1)
    #expect(model.readBarrier(for: QueryIdentity(account: owner.id, timeline: .lists)) == nil)
    #expect(model.pinningReadAfter == nil)
    // Expiry is tested by LocalRequestCooldownTests; only an explicit retry dispatches here.
    model.cooldown.reset()
    await source.setLimited(false)
    #expect(await model.create(details, owner: owner) != nil)
    #expect(await source.creates == 2)
    #expect(!model.cooldown.waiting && model.error == nil)
  }

  @Test func listChangesRefreshOnlyTheAffectedDirectoriesAndFeeds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: UnusedListSource())
    await reader.synchronizeAccount(owner)
    let model = ListManagementModel(manager: ModelLists(), reader: reader, owner: owner)
    let directory = QueryIdentity(account: owner.id, timeline: .lists)
    let feed = QueryIdentity(account: owner.id, timeline: .list, owner: "list")
    let members = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list")
    let other = QueryIdentity(account: owner.id, timeline: .list, owner: "other-list")
    _ = await model.update("list", details: details, owner: owner)
    #expect(model.summaries["list"]?.name == "New")
    #expect(model.readBarrier(for: feed) == nil && model.readBarrier(for: directory) == nil)
    #expect(model.pinningReadAfter == nil)
    _ = await model.create(details, owner: owner)
    let created = try #require(model.readBarrier(for: directory))
    #expect(model.readBarrier(for: feed) == nil && model.pinningReadAfter == nil)
    // A confirmed member addition records a barrier for that list's member directory only.
    let person = UserRowModel(
      id: UserIdentity(userID: "person"), name: "Person", username: "person",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    let otherMembers = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "other-list")
    await model.changeMember(true, user: person.id, list: "list", owner: owner, profile: person)
    #expect(model.membership["list"]?[person.id] == true)
    #expect(model.addedMembers["list"] == [person])
    let memberBarrier = try #require(model.readBarrier(for: members))
    #expect(model.readBarrier(for: feed) == nil && model.readBarrier(for: otherMembers) == nil)
    #expect(model.readBarrier(for: other) == nil)
    #expect(model.readBarrier(for: directory) == created && model.pinningReadAfter == nil)
    // Removing a member clears the projected addition without advancing the member read barrier.
    await model.changeMember(false, user: person.id, list: "list", owner: owner)
    #expect(model.membership["list"]?[person.id] == false)
    #expect(model.addedMembers["list"] == nil)
    #expect(model.readBarrier(for: members) == memberBarrier)
    #expect(await model.delete("list", owner: owner))
    #expect(model.readBarrier(for: members) == nil)
    #expect(model.pinningReadAfter != nil && model.pinningNeedsCheck == nil)
    model.invalidate()
    #expect(model.readBarrier(for: feed) == nil && model.readBarrier(for: directory) == nil)
    #expect(model.readBarrier(for: members) == nil && model.addedMembers.isEmpty)
    #expect(model.pinningReadAfter == nil)
  }

  @Test func confirmedMemberAdditionTriggersSingleMemberDirectoryReadWhenVisible() async throws {
    actor CountingMembersSource: TimelineDataSource {
      private(set) var fetchCount = 0
      private var memberIDs: [String] = []
      func setMembers(_ ids: [String]) { memberIDs = ids }
      func fetch(_ ticket: TimelineLoadTicket) async throws -> TimelineReadDelivery {
        fetchCount += 1
        var delta = EntityDelta()
        var entries: [TimelineEntry] = []
        for (index, id) in memberIDs.enumerated() {
          let userID = UserIdentity(userID: id)
          var patch = UserPatch(id: userID, fetchedAt: .now)
          patch.name = .value("User \(id)")
          patch.username = .value("user_\(id)")
          patch.visibility = .value(.visible)
          delta.users.append(patch)
          entries.append(
            TimelineEntry(
              id: EntryIdentity(query: ticket.binding.query, entryID: "member-\(id)"),
              sortIndex: "\(100 - index)", content: .item(.user(userID))))
        }
        let batch = NormalizedBatch(
          entities: delta,
          patch: TimelinePatch(
            query: ticket.binding.query, direction: ticket.direction,
            instructions: [.clear, .add(entries), .terminate(.append)]),
          issues: [])
        let lease = RequestLease(
          credential: CredentialRef(
            account: ticket.binding.account, audience: .xWeb, mode: .cookie, revision: 1),
          queryGeneration: ticket.generation)
        return TimelineReadDelivery(batch: batch, lease: lease, receivedAt: .now)
      }
      func validate(_ lease: RequestLease) {}
      func release(_ lease: RequestLease) {}
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let timelineSource = CountingMembersSource()
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: timelineSource)
    await reader.synchronizeAccount(owner)
    let listSource = ModelLists()
    let listManager = ListManagementModel(manager: listSource, reader: reader, owner: owner)

    let membersQuery = QueryIdentity(account: owner.id, timeline: .listMembers, owner: "list")
    let page = TimelinePageModel()
    page.start(
      query: membersQuery, account: owner, reader: reader,
      exposureActive: false, sceneActive: true,
      path: NetworkPathState(generation: 1, isSatisfied: true))

    // Wait for initial empty read.
    for _ in 0..<80 {
      if page.phase == .ready, await timelineSource.fetchCount == 1, !page.awaitingRefresh {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await timelineSource.fetchCount == 1)
    #expect(page.rows.isEmpty)

    // Hide the member directory (e.g. user switched to Find people).
    page.sceneActivity(false, renderingID: page.renderingID)

    // Failed write rolls back, adds no projected row, and queues no read.
    await listSource.setFailSetMember(true)
    let failedUser = UserRowModel(
      id: UserIdentity(userID: "u-fail"), name: "Fail", username: "fail",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    await listManager.changeMember(
      true, user: failedUser.id, list: "list", owner: owner, profile: failedUser)
    #expect(listManager.membership["list"]?[failedUser.id] == nil)
    #expect(listManager.addedMembers["list"] == nil)
    #expect(listManager.readBarrier(for: membersQuery) == nil)
    #expect(await timelineSource.fetchCount == 1)

    // Confirmed additions while hidden record local rows and defer one refresh until visible.
    await listSource.setFailSetMember(false)
    let addedOne = UserRowModel(
      id: UserIdentity(userID: "u-1"), name: "Alice", username: "alice",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    let addedTwo = UserRowModel(
      id: UserIdentity(userID: "u-2"), name: "Bob", username: "bob",
      avatar: nil, bio: nil, followers: nil, following: nil, available: true)
    await timelineSource.setMembers(["u-1", "u-2"])
    await listManager.changeMember(
      true, user: addedOne.id, list: "list", owner: owner, profile: addedOne)
    if let barrier = listManager.readBarrier(for: membersQuery) {
      page.reload(notBefore: barrier)
    }
    await listManager.changeMember(
      true, user: addedTwo.id, list: "list", owner: owner, profile: addedTwo)
    if let barrier = listManager.readBarrier(for: membersQuery) {
      page.reload(notBefore: barrier)
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await timelineSource.fetchCount == 1)
    #expect(listManager.addedMembers["list"] == [addedTwo, addedOne])

    // Returning to Members performs exactly one confirmation read.
    page.sceneActivity(true, renderingID: page.renderingID)
    for _ in 0..<80 {
      if await timelineSource.fetchCount == 2, page.rows.count == 2, !page.awaitingRefresh {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await timelineSource.fetchCount == 2)
    #expect(page.rows.count == 2)

    // Switching away and back without new mutations sends no additional request.
    page.sceneActivity(false, renderingID: page.renderingID)
    page.sceneActivity(true, renderingID: page.renderingID)
    if let barrier = listManager.readBarrier(for: membersQuery) {
      page.reload(notBefore: barrier)
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await timelineSource.fetchCount == 2)
  }

  @Test func accountSwitchRejectsLateCreationAndRepeatedTapDoesNotWriteAgain() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let reader = TimelineReader(
      store: TimelineStore(), cache: try TimelineFileCache(root: root), source: UnusedListSource())
    await reader.synchronizeAccount(owner)
    let held = ModelLists(holds: true)
    var starts = await held.started().makeAsyncIterator()
    let model = ListManagementModel(manager: held, reader: reader, owner: owner)
    let job = Task { await model.create(details, owner: owner) }
    _ = await starts.next()
    #expect(model.busy)
    #expect(await model.create(details, owner: owner) == nil)
    #expect(await held.creates == 1)
    model.invalidate()
    await held.finish()
    #expect(await job.value == nil)
    #expect(
      !model.busy && model.summaries.isEmpty && model.membership.isEmpty && model.revision == 0)
  }
  @Test func readDoesNotProjectAWriteAndConfirmedServerChangeSurvivesCacheFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = TimelineStore()
    let query = QueryIdentity(account: owner.id, timeline: .lists)
    let binding = try await store.bind(slotID: UUID(), query: query, account: owner)
    let ticket = try await store.begin(.refresh, binding: binding)
    let old = ListSummary(id: "list", name: "Old", isPrivate: true, ownerID: owner.id.userID)
    let row = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "occurrence"), sortIndex: "1",
      content: .item(.list(old)))
    try await store.commit(
      NormalizedBatch(
        entities: EntityDelta(),
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [.add([row])], cursors: [:]), issues: []), ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let good = try TimelineFileCache(root: root)
    await good.synchronizeAccount(owner)
    let cacheTicket = try await good.prepareWrite(query: query, owner: owner)
    try await good.write(store.archive(binding), ticket: cacheTicket)
    await good.close()
    RoostCacheDatabase.close(root: root)
    let dbURL = root.appendingPathComponent("roost-cache.sqlite")
    try FileManager.default.removeItem(at: dbURL)
    try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-wal"))
    try? FileManager.default.removeItem(at: URL(fileURLWithPath: dbURL.path + "-shm"))
    try FileManager.default.createDirectory(at: dbURL, withIntermediateDirectories: false)
    let bad = try TimelineFileCache(root: root)
    let reader = TimelineReader(store: store, cache: bad, source: UnusedListSource())
    await reader.synchronizeAccount(owner)
    let model = ListManagementModel(manager: ModelLists(), reader: reader, owner: owner)
    #expect(await model.refresh("list", owner: owner)?.name == "New")
    #expect(model.revision == 0 && !model.cacheFailed)
    #expect(try await store.snapshot(binding).state.entries.first?.content == .item(.list(old)))
    #expect(await model.update("list", details: details, owner: owner)?.name == "New")
    #expect(model.cacheFailed && model.error == nil && model.revision == 1)
    #expect(try await store.snapshot(binding).state.entries.first?.content != .item(.list(old)))
  }
}

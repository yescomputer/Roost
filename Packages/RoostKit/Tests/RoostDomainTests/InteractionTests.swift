import Foundation
import RoostIdentity
import RoostProtocol
import Synchronization
import Testing

@testable import RoostDomain

/// Answers each write only when the test says so and records how many ran at once.
private actor ScriptedWrites: PostMutationPerforming {
  struct Call: Equatable {
    let action: PostAction
    let desired: Bool
    let owner: AccountRef
  }
  private(set) var calls: [Call] = []
  private(set) var maximumInFlight = 0
  private var inFlight = 0
  private var pending: [CheckedContinuation<MutationOutcome, any Error>] = []
  private var arrivals: [CheckedContinuation<Void, Never>] = []

  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    calls.append(Call(action: action, desired: desired, owner: owner))
    inFlight += 1
    maximumInFlight = max(maximumInFlight, inFlight)
    for arrival in arrivals { arrival.resume() }
    arrivals.removeAll()
    defer { inFlight -= 1 }
    return try await withCheckedThrowingContinuation { pending.append($0) }
  }
  func waitForCalls(_ count: Int) async {
    while calls.count < count { await withCheckedContinuation { arrivals.append($0) } }
  }
  func answer(_ result: Result<MutationOutcome, any Error>) {
    guard !pending.isEmpty else { return }
    pending.removeFirst().resume(with: result)
  }
}

private enum WriteFailure: Error { case rejected }

struct InteractionTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "90071992547409931234")

  /// Binds a page that shows the post with a stated like count and a viewer state.
  private func page(_ store: TimelineStore, timeline: TimelineKind, account: AccountRef? = nil)
    async throws -> TimelineBinding
  {
    let account = account ?? owner
    let query = QueryIdentity(account: account.id, timeline: timeline, owner: "p")
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var patch = PostPatch(id: post)
    patch.counts[.likes] = .value(10)
    var entities = EntityDelta()
    entities.posts = [patch]
    entities.postViewers = [
      PostViewerPatch(account: account.id, post: post, fields: [.liked: .value(false)])
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: query, entryID: "e"), sortIndex: "1",
      content: .item(.post(.present(post), repost: nil)))
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(query: query, direction: .refresh, instructions: [.add([entry])]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    return binding
  }

  private func liked(_ store: TimelineStore, _ binding: TimelineBinding) async throws -> (
    Bool?, Int?
  ) {
    let projection = try await store.snapshot(binding).posts[post]
    return (projection?.viewer.fields[.liked], projection?.post.counts[.likes])
  }

  private func settle(_ coordinator: PostInteractionCoordinator, _ target: PostInteractionTarget)
    async
  {
    while case .pending = await coordinator.state(for: target) { await Task.yield() }
  }

  @Test(.timeLimit(.minutes(1)))
  func test_ACTION_01_nothingIsCommittedBeforeTheServerConfirmsOrAfterItFails() async throws {
    let store = TimelineStore()
    let home = try await page(store, timeline: .home)
    let writes = ScriptedWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let target = PostInteractionTarget(owner: owner, post: post, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(1)
    #expect(try await liked(store, home) == (false, 10))
    await writes.answer(.failure(WriteFailure.rejected))
    while await coordinator.state(for: target) != .failed(true) { await Task.yield() }
    #expect(try await liked(store, home) == (false, 10))
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(2)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    #expect(try await liked(store, home) == (true, 11))
  }

  @Test(.timeLimit(.minutes(1)))
  func aReadConfirmationSettlesTheFailedIntentWithoutChangingCountsOrSendingAgain() async throws {
    let store = TimelineStore()
    let home = try await page(store, timeline: .home)
    let writes = ScriptedWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let target = PostInteractionTarget(owner: owner, post: post, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(1)
    await writes.answer(.failure(WriteFailure.rejected))
    while await coordinator.state(for: target) != .failed(true) { await Task.yield() }
    // Model a new authoritative response stating the applied value and its updated count.
    let ticket = try await store.begin(.refresh, binding: home)
    var entities = EntityDelta()
    var patch = PostPatch(id: post)
    patch.counts[.likes] = .value(11)
    entities.posts = [patch]
    entities.postViewers = [
      PostViewerPatch(account: owner.id, post: post, fields: [.liked: .value(true)])
    ]
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(query: home.query, direction: .refresh, instructions: []), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: owner,
          audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation))
    await coordinator.reconcileRead(true, target: target)
    #expect(await coordinator.state(for: target) == .idle)
    #expect(await writes.calls.count == 1)
    #expect(try await liked(store, home) == (true, 11))
    await coordinator.submit(false, target: target, confirmed: true)
    await writes.waitForCalls(2)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    #expect(try await liked(store, home) == (false, 10))
  }

  /// A marker read back after its send was answered, or after a check settled it, restores
  /// nothing; a marker of another operation still does, and only its own operation settles it.
  @Test(.timeLimit(.minutes(1)))
  func lateMarkersOfAnsweredOrSettledOperationsRestoreNothing() async throws {
    let operations = Mutex<[UUID]>([])
    let answers = Mutex<[Bool]>([true, false])
    let queue = IntentQueue<String, Bool, Void>(
      send: { _, _, operation in
        operations.withLock { $0.append(operation) }
        if answers.withLock({ $0.removeFirst() }) { return }
        throw MutationOutcomeUnknown()
      },
      confirm: { _, _, _, _ in })
    await queue.submit(true, for: "post", confirmed: false)
    while await queue.state(for: "post") != .idle { await Task.yield() }
    let answered = try #require(operations.withLock { $0.first })
    await queue.restoreUnknown(true, operation: answered, for: "post")
    #expect(await queue.state(for: "post") == .idle)

    await queue.submit(false, for: "post", confirmed: true)
    while await queue.state(for: "post") != .unknown(false) { await Task.yield() }
    let lost = try #require(operations.withLock { $0.last })
    let elsewhere = UUID()
    await queue.restoreUnknown(true, operation: elsewhere, for: "post")
    #expect(await queue.unknownOperation(for: "post") == elsewhere)
    #expect(!(await queue.resolve("post", operation: lost)))
    #expect(await queue.resolve("post", operation: elsewhere))
    await queue.restoreUnknown(true, operation: elsewhere, for: "post")
    #expect(await queue.state(for: "post") == .idle)
  }

  @Test func test_ACTION_02_alreadySatisfiedCodesStayWithinTheirActionAndDirection() {
    let codes = AlreadySatisfiedCodes([
      .init(.like, desired: true): [139], .init(.like, desired: false): [144],
      .init(.repost, desired: true): [327],
    ])
    #expect(codes.satisfied(.like, desired: true, serviceCodes: [139]))
    #expect(!codes.satisfied(.bookmark, desired: true, serviceCodes: [139]))
    #expect(!codes.satisfied(.like, desired: false, serviceCodes: [139]))
    #expect(codes.satisfied(.like, desired: false, serviceCodes: [144]))
    #expect(codes.satisfied(.repost, desired: true, serviceCodes: [327]))
    #expect(!codes.satisfied(.like, desired: true, serviceCodes: [327]))
    #expect(!AlreadySatisfiedCodes().satisfied(.like, desired: true, serviceCodes: [139]))
  }

  @Test(.timeLimit(.minutes(1)))
  func test_ACTION_03_aRepeatedConfirmationChangesTheCountOnlyOnce() async throws {
    let store = TimelineStore()
    let home = try await page(store, timeline: .home)
    let writes = ScriptedWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let events = await coordinator.events()
    let target = PostInteractionTarget(owner: owner, post: post, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(1)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    // A page still showing the old state sends again; the server says it already holds it.
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(2)
    await writes.answer(.success(.alreadySatisfied))
    await settle(coordinator, target)
    #expect(try await liked(store, home) == (true, 11))
    var iterator = events.makeAsyncIterator()
    let first = try #require(await iterator.next())
    let second = try #require(await iterator.next())
    #expect(first.operation != second.operation && first.value && second.value)
  }

  @Test(.timeLimit(.minutes(1)))
  func test_ACTION_04_rapidTogglesSendOneAtATimeAndEndOnTheLastIntent() async throws {
    let store = TimelineStore()
    let home = try await page(store, timeline: .home)
    let writes = ScriptedWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let target = PostInteractionTarget(owner: owner, post: post, action: .like)
    // on → off → on while the first request is still waiting: only the first is sent.
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(1)
    await coordinator.submit(false, target: target, confirmed: false)
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    #expect(await writes.calls.map(\.desired) == [true])
    // off → on after the first confirmation: each newer intent is sent after the previous one.
    await coordinator.submit(false, target: target, confirmed: true)
    await writes.waitForCalls(2)
    await coordinator.submit(true, target: target, confirmed: true)
    await writes.answer(.success(.applied))
    await writes.waitForCalls(3)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    #expect(await writes.calls.map(\.desired) == [true, false, true])
    #expect(await writes.maximumInFlight == 1)
    #expect(try await liked(store, home) == (true, 11))
  }

  @Test(.timeLimit(.minutes(1)))
  func test_ACTION_05_confirmedStateReachesEveryPageOfTheAccountOnly() async throws {
    let store = TimelineStore()
    let home = try await page(store, timeline: .home)
    let detail = try await page(store, timeline: .post)
    let other = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    let otherHome = try await page(store, timeline: .home, account: other)
    let updates = try await store.snapshots(detail)
    let writes = ScriptedWrites()
    let coordinator = PostInteractionCoordinator(store: store, performer: writes)
    let target = PostInteractionTarget(owner: owner, post: post, action: .like)
    await coordinator.submit(true, target: target, confirmed: false)
    await writes.waitForCalls(1)
    await writes.answer(.success(.applied))
    await settle(coordinator, target)
    #expect(try await liked(store, home) == (true, 11))
    #expect(try await liked(store, detail) == (true, 11))
    #expect(try await liked(store, otherHome) == (false, 10))
    var iterator = updates.makeAsyncIterator()
    var sawUpdate = false
    while let snapshot = await iterator.next() {
      if snapshot.posts[post]?.viewer.fields[.liked] == true {
        sawUpdate = true
        break
      }
    }
    #expect(sawUpdate)
    // A confirmation for a replaced session cannot write into the new one.
    await store.synchronizeAccount(AccountRef(id: owner.id, sessionGeneration: 2))
    let stale = PostInteractionTarget(owner: owner, post: post, action: .bookmark)
    await coordinator.submit(true, target: stale, confirmed: false)
    await writes.waitForCalls(2)
    await writes.answer(.success(.applied))
    await settle(coordinator, stale)
    await #expect(throws: OwnershipError.self) { try await store.snapshot(home) }
  }
}

/// Follows commit only what X confirmed: the relationship once per confirmation, and the
/// follower count by one only from a known previous state.
struct FollowCoordinatorTests {
  private actor Confirming: FollowPerforming {
    private(set) var sent: [Bool] = []
    func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef) async throws
      -> MutationOutcome
    {
      sent.append(desired)
      return .applied
    }
  }

  @Test(.timeLimit(.minutes(1))) func confirmedFollowsUpdateTheRelationshipAndCount()
    async throws
  {
    let store = TimelineStore()
    let account = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
    let user = UserIdentity(userID: "fixture-user")
    let query = QueryIdentity(account: account.id, timeline: .userName, owner: "fixture")
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var patch = UserPatch(id: user, fetchedAt: Date())
    patch.followers = .value(10)
    var delta = EntityDelta()
    delta.users = [patch]
    try await store.commit(
      NormalizedBatch(
        entities: delta,
        patch: TimelinePatch(
          query: query, direction: .refresh,
          instructions: [
            .add([
              TimelineEntry(
                id: EntryIdentity(query: query, entryID: "u"), sortIndex: "1",
                content: .item(.user(user)))
            ])
          ]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
    let performer = Confirming()
    let coordinator = FollowCoordinator(store: store, performer: performer)
    let target = FollowTarget(owner: account, user: user)
    let snapshots = try await store.snapshots(binding)
    var updates = snapshots.makeAsyncIterator()
    await coordinator.submit(true, target: target, confirmed: false)
    while let snapshot = await updates.next() {
      if snapshot.relationships[user]?.fields[.following] == true { break }
    }
    #expect(await store.relationship(account: account.id, user: user)?.fields[.following] == true)
    #expect(try await store.snapshot(binding).users[user]?.followers == 11)
    await coordinator.submit(false, target: target, confirmed: true)
    while let snapshot = await updates.next() {
      if snapshot.relationships[user]?.fields[.following] == false { break }
    }
    #expect(try await store.snapshot(binding).users[user]?.followers == 10)
    #expect(await performer.sent == [true, false])
  }
}

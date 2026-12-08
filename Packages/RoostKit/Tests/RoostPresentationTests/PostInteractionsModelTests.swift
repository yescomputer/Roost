import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

/// Holds each write until the test lets it finish, with the outcome the test chooses.
private actor HeldWrites: PostMutationPerforming {
  enum Answer { case confirm, refuse, lost }
  nonisolated let entered = TestEvents<Int>()
  private var waiting: [CheckedContinuation<Answer, Never>] = []
  private(set) var sent: [(PostAction, Bool)] = []
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    sent.append((action, desired))
    let answer = await withCheckedContinuation {
      waiting.append($0)
      entered.send(sent.count)
    }
    switch answer {
    case .confirm: return .applied
    case .refuse: throw URLError(.badServerResponse)
    // The request went out and the connection dropped before X answered.
    case .lost: throw MutationOutcomeUnknown()
    }
  }
  func finish(confirming confirmed: Bool) { finish(confirmed ? .confirm : .refuse) }
  func finish(_ answer: Answer) {
    guard !waiting.isEmpty else { return }
    waiting.removeFirst().resume(returning: answer)
  }
  var pending: Int { waiting.count }
}

/// Records each interaction confirmation saved for the account, as the offline copy would.
private actor SavedInteractions: PostInteractionSaving {
  private(set) var saved: [ConfirmedPostInteraction] = []
  func savePostInteraction(_ confirmation: ConfirmedPostInteraction, owner: AccountRef)
    async throws
  { saved.append(confirmation) }
}

private struct ImmediateRefusal: PostMutationPerforming {
  func perform(_ action: PostAction, desired: Bool, post: PostIdentity, owner: AccountRef)
    async throws -> MutationOutcome
  {
    throw URLError(.badServerResponse)
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct PostInteractionsModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)

  private func post(liked: Bool?, likes: Int?, author: UserRowModel? = nil) -> PostRowModel {
    var row = PostRowModel(
      id: PostIdentity(postID: "1"), owner: owner, revision: 1, author: author, text: nil,
      createdAt: nil, counts: likes.map { [.likes: $0] } ?? [:], media: [], quote: nil,
      repostedBy: nil, article: nil, available: true)
    if let liked { row.viewer = [.liked: liked] }
    return row
  }

  @Test(arguments: [false, true])
  func likeConfirmationNamesTheActionAndAuthorAndOffersADistinctCancel(liked: Bool) throws {
    let model = PostInteractionsModel(coordinator: nil)
    let author = UserRowModel(
      id: UserIdentity(userID: "SYNTHETIC-author"), name: "Synthetic author",
      username: "synthetic_author", avatar: nil, bio: nil, followers: nil, following: nil,
      available: true)
    let row = post(liked: liked, likes: 12, author: author)
    let confirmation = ActionConfirmation(owner: owner)
    confirmation.setActive(true)
    model.requestToggle(.like, of: row, confirmation: confirmation, required: true)
    let request = try #require(confirmation.pending)
    #expect(request.heading == (liked ? "Remove this like?" : "Like this post?"))
    #expect(request.cancelTitle == (liked ? "Keep like" : "Not now"))
    #expect(request.title == (liked ? "Unlike" : "Like"))
    #expect(request.message == "Post author: @synthetic_author")
    confirmation.cancel()
    #expect(model.states.isEmpty)
  }

  private func sent(_ writes: HeldWrites, count: Int) async {
    do { _ = try await writes.entered.next(where: { $0 >= count }) } catch { Issue.record(error) }
  }

  private func settle(_ model: PostInteractionsModel, until done: () -> Bool) async {
    await expectObservation(done)
  }

  @Test func aWriteThatRefusesImmediatelyStillPublishesItsFailureAndEndsOptimism() async throws {
    let model = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: TimelineStore(), performer: ImmediateRefusal())
    )
    let row = post(liked: false, likes: 12)
    model.toggle(.like, of: row)
    #expect(model.isPending(.like, of: row))
    try await waitForObservation { model.failure?.action == .like }
    #expect(!model.isPending(.like, of: row))
    #expect(!model.isOn(.like, of: row))
    #expect(model.count(.like, of: row) == 12)
  }

  /// While X has not answered, the change shows at once with its count moved by one; a refusal
  /// is reported and the post shows its confirmed state and count again. Nothing is sent where
  /// the post has no identity.
  @Test(.timeLimit(.minutes(1))) func waitingChangesShowAndRefusalsAreReported() async throws {
    let writes = HeldWrites()
    let model = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: TimelineStore(), performer: writes))
    let row = post(liked: false, likes: 12)
    #expect(!model.isOn(.like, of: row) && model.count(.like, of: row) == 12)
    model.toggle(.like, of: row)
    #expect(model.isOn(.like, of: row) && model.isPending(.like, of: row))
    #expect(!model.confirmedValue(.like, of: row) && model.count(.like, of: row) == 13)
    await sent(writes, count: 1)
    #expect(await writes.pending == 1)
    await writes.finish(confirming: false)
    await settle(model) { model.failure != nil }
    #expect(model.failure?.action == .like)
    #expect(!model.isOn(.like, of: row) && !model.isPending(.like, of: row))
    #expect(model.count(.like, of: row) == 12)
    // An unknown starting state shows the change but does not guess the count.
    let unknown = post(liked: nil, likes: 12)
    model.toggle(.like, of: unknown)
    #expect(model.isOn(.like, of: unknown) && model.count(.like, of: unknown) == 12)
    await sent(writes, count: 2)
    await writes.finish(confirming: true)
    await settle(model) { !model.isPending(.like, of: unknown) }
    let withoutID = PostRowModel(
      id: nil, owner: owner, revision: 1, author: nil, text: nil, createdAt: nil, counts: [:],
      media: [], quote: nil, repostedBy: nil, article: nil, available: true)
    model.toggle(.bookmark, of: withoutID)
    #expect(!model.isOn(.bookmark, of: withoutID))
    #expect(await writes.sent.count == 2)
  }
  @Test(.timeLimit(.minutes(1))) func retryResendsADefiniteFailureWithoutReadingFirst()
    async throws
  {
    let writes = HeldWrites()
    let coordinator = PostInteractionCoordinator(store: TimelineStore(), performer: writes)
    let model = PostInteractionsModel(coordinator: coordinator)
    model.toggle(.like, of: post(liked: false, likes: 12))
    await sent(writes, count: 1)
    await writes.finish(confirming: false)
    await settle(model) { model.failure != nil }
    #expect(await model.retryFailure(isCurrent: { true }))
    #expect(model.failure == nil)
    // The same write goes out again at once; nothing is read before it.
    await sent(writes, count: 2)
    #expect(await writes.sent.last?.1 == true)
    await writes.finish(confirming: true)
    await settle(model) { model.states.isEmpty }
  }
  @Test(.timeLimit(.minutes(1))) func retryCannotWriteAfterTheAccountScopeChanges()
    async throws
  {
    let writes = HeldWrites()
    let model = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(store: TimelineStore(), performer: writes))
    model.toggle(.like, of: post(liked: false, likes: 12))
    await sent(writes, count: 1)
    await writes.finish(confirming: false)
    await settle(model) { model.failure != nil }
    #expect(!(await model.retryFailure(isCurrent: { false })))
    #expect(await writes.sent.count == 1)
    #expect(model.failure != nil)
  }

  // MARK: Repost outcomes against a store that holds the post, as the detail page shows it.

  private let ownPost = PostIdentity(postID: "1")

  /// A fresh read of the post as X answers it, committed the way a refresh or a check commits it.
  private func serverRead(
    _ store: TimelineStore, _ binding: TimelineBinding, reposted: Bool, reposts: Int
  ) async throws {
    var post = PostPatch(id: ownPost)
    post.author = .value(UserIdentity(userID: owner.id.userID))
    post.counts[.reposts] = .value(reposts)
    var entities = EntityDelta()
    entities.posts = [post]
    entities.postViewers = [
      PostViewerPatch(
        account: owner.id, post: ownPost, fields: [.reposted: .value(reposted)],
        visibility: .value(.visible))
    ]
    let entry = TimelineEntry(
      id: EntryIdentity(query: binding.query, entryID: "post"), sortIndex: "1",
      content: .item(.post(.present(ownPost), repost: nil)))
    let ticket = try await store.begin(.refresh, binding: binding)
    try await store.commit(
      NormalizedBatch(
        entities: entities,
        patch: TimelinePatch(
          query: binding.query, direction: .refresh, instructions: [.clear, .add([entry])]),
        issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        queryGeneration: ticket.generation))
  }

  private func detail(reposted: Bool, reposts: Int) async throws
    -> (TimelineStore, TimelineBinding)
  {
    let store = TimelineStore()
    let binding = try await store.bind(
      slotID: UUID(), query: QueryIdentity(account: owner.id, timeline: .post, owner: "1"),
      account: owner)
    try await serverRead(store, binding, reposted: reposted, reposts: reposts)
    return (store, binding)
  }

  /// The post as the page shows it now.
  private func shown(_ store: TimelineStore, _ binding: TimelineBinding) async throws
    -> PostRowModel
  {
    let rows = try await TimelineProjector().project(store.snapshot(binding))
    guard case .post(let row)? = rows.first?.children.first?.content else {
      throw URLError(.cannotParseResponse)
    }
    return row
  }

  /// A slow repost waits visibly: the button is dimmed and unavailable while its value and count
  /// stay what X last said, even across a refresh. X's answer
  /// confirms it once; undoing it is the same path back.
  @Test(.timeLimit(.minutes(1))) func aSlowRepostWaitsThenConfirmsAndUndoes() async throws {
    let (store, binding) = try await detail(reposted: false, reposts: 0)
    let writes = HeldWrites()
    let saved = SavedInteractions()
    let model = PostInteractionsModel(
      coordinator: PostInteractionCoordinator(
        store: store, performer: writes, interactionPersistence: saved))
    await model.prepareObservation()
    var row = try await shown(store, binding)
    model.toggle(.repost, of: row)
    await sent(writes, count: 1)
    #expect(model.isOn(.repost, of: row) && model.isPending(.repost, of: row))
    // The press shows at once with its count; X's confirmed value is unchanged.
    #expect(!model.confirmedValue(.repost, of: row) && model.count(.repost, of: row) == 1)
    // A refresh while X has not answered keeps the wait; another press is not a second write.
    try await serverRead(store, binding, reposted: false, reposts: 0)
    row = try await shown(store, binding)
    #expect(model.isOn(.repost, of: row) && model.isPending(.repost, of: row))
    model.requestToggle(.repost, of: row, confirmation: nil, required: false)
    #expect(await writes.sent.count == 1)
    await writes.finish(.confirm)
    await settle(model) { model.states.isEmpty }
    row = try await shown(store, binding)
    #expect(row.viewer[.reposted] == true && row.counts[.reposts] == 1)
    #expect(model.isOn(.repost, of: row) && !model.isPending(.repost, of: row))
    #expect(model.failure == nil && model.failureFeedback == 0)
    #expect(await saved.saved.count == 1)
    model.toggle(.repost, of: row)
    await sent(writes, count: 2)
    #expect(await writes.sent.last?.1 == false)
    await writes.finish(.confirm)
    await settle(model) { model.states.isEmpty }
    row = try await shown(store, binding)
    #expect(row.viewer[.reposted] == false && row.counts[.reposts] == 0)
    #expect(await saved.saved.count == 2)
  }

  /// A repost that went out without an answer fails for a retry instead of locking the button:
  /// the post shows what X last confirmed, and the same idempotent write can be sent again at
  /// once (X answers an already-satisfied state as success).
  @Test(.timeLimit(.minutes(1))) func aRepostWithALostAnswerFailsAndRetriesTheSameWrite()
    async throws
  {
    let (store, binding) = try await detail(reposted: false, reposts: 0)
    let writes = HeldWrites()
    let saved = SavedInteractions()
    let coordinator = PostInteractionCoordinator(
      store: store, performer: writes, interactionPersistence: saved)
    let model = PostInteractionsModel(coordinator: coordinator)
    await model.prepareObservation()
    var row = try await shown(store, binding)
    let target = PostInteractionTarget(owner: owner, post: ownPost, action: .repost)
    model.toggle(.repost, of: row)
    #expect(model.isOn(.repost, of: row) && model.count(.repost, of: row) == 1)
    await sent(writes, count: 1)
    await writes.finish(.lost)
    await settle(model) { model.failure == target }
    #expect(model.states[target] == .failed(true) && !model.isUnknown(.repost, of: row))
    #expect(!model.isOn(.repost, of: row) && model.count(.repost, of: row) == 0)
    // The button is not locked: pressing again sends the same write.
    model.toggle(.repost, of: row)
    await sent(writes, count: 2)
    #expect(await writes.sent.last?.1 == true)
    await writes.finish(.confirm)
    await settle(model) { model.states.isEmpty }
    #expect(await saved.saved.count == 1)
    row = try await shown(store, binding)
    #expect(row.viewer[.reposted] == true && model.isOn(.repost, of: row))
  }

  /// A newer intent that arrives while a write is out is sent once that write's answer is lost:
  /// X may hold either value, and the idempotent write converges on the newest intent.
  @Test(.timeLimit(.minutes(1))) func aLostAnswerSendsTheNewerIntentAfterIt() async throws {
    let writes = HeldWrites()
    let coordinator = PostInteractionCoordinator(store: TimelineStore(), performer: writes)
    let target = PostInteractionTarget(owner: owner, post: ownPost, action: .repost)
    await coordinator.submit(true, target: target, confirmed: false)
    await sent(writes, count: 1)
    await coordinator.submit(false, target: target, confirmed: false)
    #expect(await coordinator.state(for: target) == .pending(false))
    await writes.finish(.lost)
    await sent(writes, count: 2)
    #expect(await writes.sent.last?.1 == false)
    await writes.finish(.confirm)
    while await coordinator.state(for: target) != .idle { await Task.yield() }
    #expect(await writes.sent.count == 2)
  }

}

/// Records the pinned set each change asks for; refuses when told to.
private actor RecordedPins: PinnedTimelinesChanging {
  private(set) var pins: [PinnedTimelineTarget] = []
  private(set) var sets: [[PinnedTimelineTarget]] = []
  var refuse = false
  func setRefuse(_ value: Bool) { refuse = value }
  func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws {
    if refuse { throw URLError(.badServerResponse) }
    pins.append(target)
  }
  func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws {
    if refuse { throw URLError(.badServerResponse) }
    sets.append(targets)
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct PinningModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
  private func item(_ id: String, list: Bool = false) -> PinnedTimelineItem {
    PinnedTimelineItem(
      id: (list ? "list-" : "community-") + id, title: id,
      route: list ? .list(id) : .community(id))
  }
  private func read(_ model: PinningModel, _ items: [PinnedTimelineItem], owner: AccountRef? = nil)
  {
    model.receive(
      items, owner: owner ?? self.owner, receipt: TimelineReadReceipt(startedAt: .now, issues: []))
  }
  private func ready(_ model: PinningModel, _ items: [PinnedTimelineItem]) {
    model.receive(items, owner: owner, receipt: nil)
    model.requestFresh()
    read(model, items)
  }

  @Test func coldEntryKeepsItsRequestThroughTheFirstSnapshotAndCoalescesEntryReads() {
    let model = PinningModel(changer: RecordedPins(), owner: owner)
    let barrier = ContinuousClock.now
    model.requestFresh(now: barrier, coalescing: true)
    model.receive([], owner: owner, receipt: nil)
    model.requestFresh(now: barrier.advanced(by: .seconds(1)), coalescing: true)
    #expect(model.requestedAt == barrier && model.freshRequests == 1)
    model.receive(
      [item("7", list: true)], owner: owner,
      receipt: TimelineReadReceipt(startedAt: barrier, issues: []))
    #expect(model.current && model.canUnpin(.list("7")))
    model.requestFresh(now: barrier.advanced(by: .seconds(2)))
    #expect(!model.current && model.freshRequests == 2)
    model.receive(model.items, owner: owner, receipt: nil, failure: .transport)
    model.requestFresh(now: barrier.advanced(by: .seconds(3)), coalescing: true)
    #expect(model.freshRequests == 3 && model.readFailure == nil)
  }

  @Test func inactiveOwnersCannotInstallOldPinSnapshots() {
    let model = PinningModel(changer: RecordedPins(), owner: owner)
    ready(model, [item("1")])
    let other = AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1)
    let otherModel = PinningModel(changer: RecordedPins(), owner: other)
    read(otherModel, [item("2")], owner: owner)
    #expect(otherModel.owner == other && otherModel.items.isEmpty && !otherModel.current)
    otherModel.invalidate()
    read(otherModel, [item("3")], owner: other)
    #expect(otherModel.isInvalidated && otherModel.items.isEmpty)
  }

  @Test func managerRequiresAFreshIssueFreeDirectoryReadForAdditions() {
    let model = PinningModel(changer: RecordedPins(), owner: owner)
    let follows = ListFollowModel(changer: nil, owner: owner)
    ready(model, [])
    let requestedAt = ContinuousClock.now
    let reads: [(TimelineReadReceipt?, Bool)] = [
      (TimelineReadReceipt(startedAt: requestedAt, issues: []), true),
      (TimelineReadReceipt(startedAt: requestedAt.advanced(by: .seconds(-1)), issues: []), false),
      (
        TimelineReadReceipt(
          startedAt: requestedAt,
          issues: [DecodeIssue(path: ["pinnable_timelines"], reason: .unknownType)]), false
      ),
      (nil, false),
    ]
    for target: PinnedTimelineTarget in [.list("7"), .community("1")] {
      for (receipt, allowed) in reads {
        #expect(
          model.canChangeInManager(
            target, pinned: false, owner: owner, directoryRead: receipt,
            requestedAt: requestedAt, listFollows: follows) == allowed)
      }
    }
  }

  @Test(arguments: [true, false])
  func pendingListFollowChangesPreventBothManagerPinAndUnpin(_ desired: Bool) async throws {
    let model = PinningModel(changer: RecordedPins(), owner: owner)
    let changes = HeldListFollows()
    let follows = ListFollowModel(changer: changes, owner: owner)
    ready(model, [])
    let requestedAt = ContinuousClock.now
    let receipt = TimelineReadReceipt(startedAt: requestedAt, issues: [])
    let list = ListSummary(id: "7", name: "Synthetic list", following: !desired, ownerID: "other")
    let pending = Task {
      await follows.setFollowing(desired, list: list, owner: owner, readStartedAt: requestedAt)
    }
    _ = try await changes.entered.next(where: { $0 == 1 })
    #expect(follows.isPending("7", owner: owner))
    #expect(
      !model.canChangeInManager(
        .list("7"), pinned: false, owner: owner, directoryRead: receipt,
        requestedAt: requestedAt, listFollows: follows))
    read(model, [item("7", list: true)])
    #expect(
      !model.canChangeInManager(
        .list("7"), pinned: true, owner: owner, directoryRead: receipt,
        requestedAt: requestedAt, listFollows: follows))
    await changes.finish(1, succeeds: true)
    #expect(await pending.value)
    #expect(
      model.canChangeInManager(
        .list("7"), pinned: true, owner: owner, directoryRead: receipt,
        requestedAt: requestedAt, listFollows: follows))
  }

  @Test func pinsAndUnpinsListsAndCommunities() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let items = [item("1"), item("7", list: true), item("3")]
    ready(model, items)
    #expect(model.isPinned(.community("1")) && model.isPinned(.list("7")))
    // A confirmed change updates the pinned set at once; the next change needs no new read.
    await model.pin(.list("9"), owner: owner, title: "Nine")
    #expect(model.revision == 1 && model.canUnpin(.community("1")) && model.isPinned(.list("9")))
    read(model, items)
    await model.unpin(.community("1"), owner: owner)
    #expect(model.revision == 2 && model.canUnpin(.list("7")) && !model.isPinned(.community("1")))
    await model.unpin(.list("7"), owner: owner)
    #expect(await pins.sets == [[.list("7"), .community("3")], [.community("3")]])
    read(model, [item("3")])
    await pins.setRefuse(true)
    await model.unpin(.community("3"), owner: owner)
    #expect(model.failed && model.revision == 3 && !model.current)
    #expect(!PinningModel(changer: nil).available)
  }

  @Test func addingAndRemovingATopicPreservesOtherPinsAndTheirOrder() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let topic = PinnedTimelineItem(
      id: "topic-opaque", title: "Artificial Intelligence", route: .topic("opaque"))
    let others = [item("1"), item("7", list: true)]
    ready(model, others)
    await model.pin(.tag("opaque"), owner: owner)
    #expect(await pins.pins.isEmpty)
    #expect(await pins.sets == [[.community("1"), .list("7"), .tag("opaque")]])
    #expect(model.current)
    read(model, others + [topic])
    await model.unpin(.tag("opaque"), owner: owner)
    #expect(await pins.sets.last == [.community("1"), .list("7")])
  }

  @Test func cachedOrAlreadyStartedReadsCannotReplaceTheSet() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let items = [item("1")]
    model.receive(items, owner: owner, receipt: nil)
    model.requestFresh()
    await model.unpin(.community("1"), owner: owner)
    await model.pin(.list("9"), owner: owner)
    #expect(await pins.pins.isEmpty)
    let old = ContinuousClock.now
    model.requestFresh(now: old.advanced(by: .seconds(1)))
    model.receive(items, owner: owner, receipt: TimelineReadReceipt(startedAt: old, issues: []))
    await model.unpin(.community("1"), owner: owner)
    #expect(await pins.sets.isEmpty)
    model.receive(
      items, owner: owner,
      receipt: TimelineReadReceipt(startedAt: old.advanced(by: .seconds(2)), issues: []))
    #expect(model.canUnpin(.community("1")) && !model.canUnpin(.list("7")))
  }

  @Test func unknownOrDuplicateItemsPreventWholeSetChanges() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let items = [item("1"), item("7", list: true)]
    ready(model, items)
    model.receive(
      items, owner: owner,
      receipt: TimelineReadReceipt(
        startedAt: .now,
        issues: [DecodeIssue(path: ["pinned"], reason: .unknownType)]))
    await model.unpin(.community("1"), owner: owner)
    #expect(!model.canReorder([.list("7"), .community("1")], basedOn: model.targets, owner: owner))
    read(model, items + [items[0]])
    await model.unpin(.community("1"), owner: owner)
    #expect(!model.complete)
    #expect(await pins.sets.isEmpty)
    // Only this read's issues matter; a later complete read recovers editing.
    read(model, items)
    #expect(model.canUnpin(.community("1")))
  }

  @Test func draftCancelMoveFailureAndConfirmedRefresh() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let items = [item("1"), item("7", list: true), item("3")]
    ready(model, items)
    let cancelled = PinnedOrderDraft(owner: owner)
    cancelled.load(model)
    #expect(!cancelled.hasChanges)
    cancelled.move(from: [0, 2], to: 3)
    #expect(cancelled.hasChanges)
    #expect(cancelled.targets == [.list("7"), .community("1"), .community("3")])
    let draft = PinnedOrderDraft(owner: owner)
    draft.load(model)
    #expect(draft.targets == model.targets && !draft.canSave(model))
    #expect(await pins.sets.isEmpty)
    draft.move(from: [0], to: 3)
    let desired = draft.targets
    await pins.setRefuse(true)
    await draft.save(model)
    #expect(draft.failed && draft.targets == desired && draft.confirmed == nil)
    #expect(!model.current && model.revision == 0 && model.freshRequests == 2)
    read(model, items)
    await pins.setRefuse(false)
    await draft.save(model)
    #expect(!draft.hasChanges)
    // The acknowledged order is the pinned set; no read has to confirm it.
    #expect(draft.confirmed == desired && !draft.canSave(model) && model.current)
    #expect(model.targets == desired)
    #expect(await pins.sets == [desired])
  }

  @Test func concurrentMembershipOrOrderChangesRequireExplicitReload() async {
    let pins = RecordedPins()
    let model = PinningModel(changer: pins, owner: owner)
    let items = [item("1"), item("7", list: true)]
    ready(model, items)
    let draft = PinnedOrderDraft(owner: owner)
    draft.load(model)
    draft.move(from: [0], to: 2)
    read(model, items + [item("3")])
    await draft.save(model)
    #expect(!draft.canSave(model))
    #expect(await pins.sets.isEmpty)
    draft.load(model)
    #expect(draft.items.count == 3 && draft.targets == model.targets)
    #expect(
      !model.canReorder(
        [.community("1"), .community("1"), .community("3")], basedOn: model.targets, owner: owner))
  }

  @Test func lateAccountCompletionCannotChangeTheNewAccount() async throws {
    let pins = HeldPins()
    let model = PinningModel(changer: pins, owner: owner)
    ready(model, [item("1"), item("7", list: true)])
    let base = model.targets
    let pending = Task { await model.reorder(base.reversed(), basedOn: base, owner: owner) }
    _ = try await pins.entered.next()
    #expect(model.busy)
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    model.invalidate()
    let nextModel = PinningModel(changer: pins, owner: next)
    read(nextModel, [item("9")], owner: next)
    await pins.finish()
    #expect(!(await pending.value))
    #expect(
      nextModel.owner == next && !nextModel.busy && !nextModel.failed && nextModel.revision == 0)
    #expect(nextModel.targets == [.community("9")])
    await nextModel.pin(.list("7"), owner: owner)
    #expect(await pins.calls == 1)
  }
}

private actor HeldPins: PinnedTimelinesChanging {
  nonisolated let entered = TestEvents<Void>()
  private var continuation: CheckedContinuation<Void, Never>?
  private(set) var calls = 0
  var pending: Bool { continuation != nil }
  func pin(_ target: PinnedTimelineTarget, owner: AccountRef) async throws { calls += 1 }
  func setPinned(_ targets: [PinnedTimelineTarget], owner: AccountRef) async throws {
    calls += 1
    await withCheckedContinuation {
      continuation = $0
      entered.send(())
    }
  }
  func finish() {
    continuation?.resume()
    continuation = nil
  }
}

private actor RecordedListFollows: ListFollowChanging {
  private(set) var changes: [(Bool, String)] = []
  var refuse = false
  func setRefuse(_ value: Bool) { refuse = value }
  func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws {
    if refuse { throw URLError(.badServerResponse) }
    changes.append((desired, list))
  }
}

private actor HeldListFollows: ListFollowChanging {
  nonisolated let entered = TestEvents<Int>()
  private var waiting: [Int: CheckedContinuation<Bool, Never>] = [:]
  private(set) var calls = 0
  func setFollowing(_ desired: Bool, list: String, owner: AccountRef) async throws {
    calls += 1
    let slot = calls
    let succeeds = await withCheckedContinuation {
      waiting[slot] = $0
      entered.send(slot)
    }
    if !succeeds { throw URLError(.badServerResponse) }
  }
  func finish(_ slot: Int, succeeds: Bool) {
    waiting.removeValue(forKey: slot)?.resume(returning: succeeds)
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct ListFollowModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
  private func list(_ following: Bool?, ownedBy: String? = "other") -> ListSummary {
    ListSummary(id: "7", name: "Swift", following: following, ownerID: ownedBy)
  }

  @Test func eligibilityRequiresKnownOwnershipOrConfirmedFollowingAndARemoteRead() async {
    let changes = RecordedListFollows()
    let model = ListFollowModel(changer: changes, owner: owner)
    let read = ContinuousClock.now
    #expect(!model.canPin(list(false), owner: owner, readStartedAt: read))
    #expect(model.canPin(list(true), owner: owner, readStartedAt: read))
    #expect(model.canPin(list(nil, ownedBy: owner.id.userID), owner: owner, readStartedAt: read))
    #expect(
      !model.canChange(list(false, ownedBy: owner.id.userID), owner: owner, readStartedAt: read))
    #expect(!model.canChange(list(nil), owner: owner, readStartedAt: read))
    #expect(!model.canChange(list(false, ownedBy: nil), owner: owner, readStartedAt: read))
    #expect(!model.canPin(list(nil, ownedBy: nil), owner: owner, readStartedAt: read))
    // A cached list header acts directly; only an ambiguous earlier attempt waits for a read.
    #expect(model.canPin(list(true), owner: owner, readStartedAt: nil))
    #expect(model.canChange(list(true), owner: owner, readStartedAt: nil))
    let own = await model.setFollowing(
      true, list: list(false, ownedBy: owner.id.userID), owner: owner, readStartedAt: read)
    let same = await model.setFollowing(true, list: list(true), owner: owner, readStartedAt: read)
    #expect(!own && !same)
    #expect(await changes.changes.isEmpty)
    #expect(!ListFollowModel(changer: nil).available)
  }

  @Test func aFailedChangeRequiresAFreshReadBeforeRetryAndDoesNotClaimSuccess() async {
    let changes = RecordedListFollows()
    let model = ListFollowModel(changer: changes, owner: owner)
    let read = ContinuousClock.now
    #expect(model.isFollowing(list(true), owner: owner, readStartedAt: read) == true)
    #expect(await model.setFollowing(false, list: list(true), owner: owner, readStartedAt: read))
    #expect(model.revision == 1 && !model.isPending("7", owner: owner))
    #expect(model.isFollowing(list(true), owner: owner, readStartedAt: read) == false)
    // A subsequent remote read may legitimately report a change made in another client.
    let nextRead = ContinuousClock.now
    #expect(model.isFollowing(list(true), owner: owner, readStartedAt: nextRead) == true)
    await changes.setRefuse(true)
    #expect(
      !(await model.setFollowing(false, list: list(true), owner: owner, readStartedAt: nextRead)))
    #expect(model.failed && model.revision == 2)
    #expect(!model.canChange(list(true), owner: owner, readStartedAt: nextRead))
    #expect(!model.canPin(list(true), owner: owner, readStartedAt: nextRead))
    let recovery = ContinuousClock.now
    #expect(model.canChange(list(true), owner: owner, readStartedAt: recovery))
    #expect(model.canPin(list(true), owner: owner, readStartedAt: recovery))
    #expect(await changes.changes.map(\.0) == [false])
  }

  @Test(.timeLimit(.minutes(1)))
  func pendingFollowCannotAuthorizePinAndOlderReadCannotUndoConfirmation() async throws {
    let changes = HeldListFollows()
    let model = ListFollowModel(changer: changes, owner: owner)
    let read = ContinuousClock.now
    let request = Task {
      await model.setFollowing(true, list: list(false), owner: owner, readStartedAt: read)
    }
    _ = try await changes.entered.next(where: { $0 == 1 })
    #expect(model.isFollowing(list(false), owner: owner, readStartedAt: read) == true)
    #expect(!model.canPin(list(false), owner: owner, readStartedAt: read))
    #expect(!model.canChange(list(false), owner: owner, readStartedAt: read))
    let inflightRead = ContinuousClock.now
    await changes.finish(1, succeeds: true)
    #expect(await request.value)
    #expect(model.canPin(list(false), owner: owner, readStartedAt: inflightRead))
    #expect(model.isFollowing(list(false), owner: owner, readStartedAt: inflightRead) == true)
    let laterRead = ContinuousClock.now
    #expect(model.isFollowing(list(false), owner: owner, readStartedAt: laterRead) == false)
    #expect(!model.canPin(list(false), owner: owner, readStartedAt: laterRead))
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func oldSessionCompletionCannotChangeOrClearTheNewSessionsPendingAction(_ succeeds: Bool)
    async throws
  {
    let changes = HeldListFollows()
    let model = ListFollowModel(changer: changes, owner: owner)
    let read = ContinuousClock.now
    let old = Task {
      await model.setFollowing(true, list: list(false), owner: owner, readStartedAt: read)
    }
    _ = try await changes.entered.next(where: { $0 == 1 })
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    model.invalidate()
    let nextModel = ListFollowModel(changer: changes, owner: next)
    #expect(nextModel.isFollowing(list(false), owner: next, readStartedAt: read) == false)
    #expect(nextModel.isFollowing(list(false), owner: owner, readStartedAt: read) == nil)
    let current = Task {
      await nextModel.setFollowing(true, list: list(false), owner: next, readStartedAt: read)
    }
    _ = try await changes.entered.next(where: { $0 == 2 })
    await changes.finish(1, succeeds: succeeds)
    #expect(!(await old.value))
    #expect(nextModel.isPending("7", owner: next) && !nextModel.failed && nextModel.revision == 0)
    await changes.finish(2, succeeds: true)
    #expect(await current.value)
    #expect(!nextModel.isPending("7", owner: next) && nextModel.revision == 1 && !nextModel.failed)
    let restored = ListFollowModel(changer: changes, owner: owner)
    #expect(restored.isFollowing(list(false), owner: owner, readStartedAt: read) == false)
  }
}

private actor RecordedMemberships: CommunityMembershipChanging {
  nonisolated let requestsAvailable = true
  private(set) var changes: [(Bool, String)] = []
  private(set) var requests: [(String, String)] = []
  var refuse = false
  func setRefuse(_ value: Bool) { refuse = value }
  func setMember(_ desired: Bool, community: String, owner: AccountRef) async throws {
    if refuse { throw URLError(.badServerResponse) }
    changes.append((desired, community))
  }
  func requestToJoin(answer: String, community: String, owner: AccountRef) async throws {
    requests.append((answer, community))
    if refuse { throw URLError(.badServerResponse) }
  }
}

private actor HeldCommunityRequests: CommunityMembershipChanging {
  nonisolated let requestsAvailable = true
  private var continuation: CheckedContinuation<Void, any Error>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func setMember(_ desired: Bool, community: String, owner: AccountRef) {}
  func requestToJoin(answer: String, community: String, owner: AccountRef) async throws {
    try await withCheckedThrowingContinuation { continuation in
      self.continuation = continuation
      for arrival in arrivals { arrival.resume() }
      arrivals = []
    }
  }
  func entered() async {
    if continuation == nil { await withCheckedContinuation { arrivals.append($0) } }
  }
  func finish(fail: Bool) {
    if fail {
      continuation?.resume(throwing: URLError(.badServerResponse))
    } else {
      continuation?.resume()
    }
    continuation = nil
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CommunityMembershipModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)
  private func restricted(reason: String = "ViewerRequestRequired") -> CommunitySummary {
    CommunitySummary(
      id: "6", name: "Swift", role: "NonMember",
      joinPolicy: "RestrictedJoinRequestsRequireModeratorApproval",
      joinActionType: "CommunityJoinActionUnavailable", joinActionReason: reason)
  }

  @Test func approvalConfirmationSurvivesOlderReadAndDoesNotAuthorizeJoiningOrRetry() async {
    let changes = RecordedMemberships()
    let model = CommunityMembershipModel(changer: changes, owner: owner)
    let before = ContinuousClock.now
    let community = restricted()
    #expect(model.status(community, owner: owner, readStartedAt: before) == .requestRequired)
    #expect(
      await model.requestToJoin(
        answer: "", community: community, owner: owner, readStartedAt: before))
    #expect(model.status(community, owner: owner, readStartedAt: before) == .requestPending)
    #expect(!model.canChange(community, owner: owner, readStartedAt: before))
    #expect(
      await !model.requestToJoin(
        answer: "", community: community, owner: owner, readStartedAt: before))
    #expect(await !model.setMember(true, community: community, owner: owner, readStartedAt: before))
    #expect(await changes.requests.count == 1)
    #expect(await changes.changes.isEmpty)
    let fresh = ContinuousClock.now
    #expect(
      model.status(restricted(reason: "ViewerRequestPending"), owner: owner, readStartedAt: fresh)
        == .requestPending)
    #expect(
      model.status(
        CommunitySummary(id: "6", name: "Swift", role: "Member"), owner: owner, readStartedAt: fresh
      ) == .member)
  }

  @Test func failedRequestNeedsAReadStartedAfterFailureBeforeRetrying() async {
    let changes = RecordedMemberships()
    let model = CommunityMembershipModel(changer: changes, owner: owner)
    let before = ContinuousClock.now
    await changes.setRefuse(true)
    #expect(
      await !model.requestToJoin(
        answer: "", community: restricted(), owner: owner, readStartedAt: before))
    #expect(model.failed && model.revision == 1)
    #expect(!model.canChange(restricted(), owner: owner, readStartedAt: before))
    #expect(!model.canChange(restricted(), owner: owner, readStartedAt: nil))
    await changes.setRefuse(false)
    #expect(model.canChange(restricted(), owner: owner, readStartedAt: .now))
    #expect(
      await model.requestToJoin(
        answer: "An optional answer", community: restricted(), owner: owner, readStartedAt: .now))
    #expect(await changes.requests.last?.0 == "An optional answer")
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
  func switchingAccountOrSessionDropsLateSuccessAndFailure(fail: Bool, otherAccount: Bool) async {
    let changes = HeldCommunityRequests()
    let model = CommunityMembershipModel(changer: changes, owner: owner)
    let task = Task {
      await model.requestToJoin(
        answer: "", community: restricted(), owner: owner, readStartedAt: .now)
    }
    await changes.entered()
    #expect(model.isPending("6", owner: owner))
    #expect(!model.canChange(restricted(), owner: owner, readStartedAt: .now))
    let replacement = AccountRef(
      id: otherAccount ? AccountID(userID: "other") : owner.id, sessionGeneration: 2)
    model.invalidate()
    await changes.finish(fail: fail)
    #expect(await !task.value)
    #expect(!model.failed && model.revision == 0 && !model.isPending("6", owner: replacement))
    let replacementModel = CommunityMembershipModel(changer: changes, owner: replacement)
    #expect(
      replacementModel.status(restricted(), owner: replacement, readStartedAt: .now)
        == .requestRequired)
    let other = AccountRef(id: AccountID(userID: "other-account"), sessionGeneration: 1)
    let otherModel = CommunityMembershipModel(changer: changes, owner: other)
    #expect(otherModel.status(restricted(), owner: replacement, readStartedAt: .now) == nil)
    #expect(!otherModel.canChange(restricted(), owner: replacement, readStartedAt: .now))
  }

  @Test func openJoinLeaveAndCachedUnknownApprovalRemainConservative() async {
    let changes = RecordedMemberships()
    let model = CommunityMembershipModel(changer: changes, owner: owner)
    let before = ContinuousClock.now
    let open = CommunitySummary(id: "6", name: "Swift", role: "NonMember", joinPolicy: "Open")
    #expect(await model.setMember(true, community: open, owner: owner, readStartedAt: before))
    #expect(model.status(open, owner: owner, readStartedAt: before) == .member)
    let member = CommunitySummary(id: "6", name: "Swift", role: "Member", joinPolicy: "Open")
    #expect(await model.setMember(false, community: member, owner: owner, readStartedAt: .now))
    #expect(await changes.changes.map(\.0) == [true, false])
    let unknown = CommunitySummary(
      id: "7", name: "Approval", role: "NonMember",
      joinPolicy: "RestrictedJoinRequestsRequireModeratorApproval")
    #expect(model.status(unknown, owner: owner, readStartedAt: .now) == nil)
    #expect(!model.canChange(unknown, owner: owner, readStartedAt: .now))
    // A cached community header acts directly.
    #expect(model.canChange(open, owner: owner, readStartedAt: nil))
    #expect(!CommunityMembershipModel(changer: nil).requestsAvailable)
  }
}

@Suite(.timeLimit(.minutes(1))) struct UploadCategoryTests {
  /// Reviewed post media get their own category; unsupported media and message uploads stay drafts.
  @Test func reviewedPostMediaUseTheirOwnCategories() {
    func attachment(_ type: String?) -> DraftAttachment {
      DraftAttachment(relativePath: "a", contentType: type, byteCount: 1)
    }
    #expect(
      PostUploadAvailability.reviewed.category(attachment("image/png"), .post) == "tweet_image")
    #expect(
      PostUploadAvailability.reviewed.category(attachment("image/jpeg"), .post) == "tweet_image")
    #expect(
      PostUploadAvailability.reviewed.category(attachment("image/heic"), .post) == "tweet_image")
    #expect(
      PostUploadAvailability.reviewed.category(attachment("image/heif"), .post) == "tweet_image")
    #expect(PostUploadAvailability.reviewed.category(attachment("image/gif"), .post) == "tweet_gif")
    #expect(
      PostUploadAvailability.reviewed.category(attachment("video/mp4"), .post) == "amplify_video")
    #expect(
      PostUploadAvailability.reviewed.category(attachment("video/quicktime"), .post)
        == "amplify_video")
    #expect(PostUploadAvailability.reviewed.category(attachment("video/webm"), .post) == nil)
    #expect(PostUploadAvailability.reviewed.category(attachment(nil), .post) == nil)
    #expect(
      PostUploadAvailability.reviewed.category(
        attachment("image/png"), .message(conversationID: "c"))
        == nil)
    #expect(
      PostUploadAvailability.reviewed.category(
        attachment("video/mp4"), .message(conversationID: "c"))
        == nil)
  }
}

private struct ImmediateFollowPerformer: FollowPerforming {
  let fail: Bool
  func setFollowing(_ desired: Bool, user: UserIdentity, owner: AccountRef) async throws
    -> MutationOutcome
  {
    if fail { throw URLError(.badServerResponse) }
    return .applied
  }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct FollowModelTests {
  private let owner = AccountRef(id: AccountID(userID: "fixture-account"), sessionGeneration: 1)

  private func user(followed: Bool) -> UserRowModel {
    UserRowModel(
      id: UserIdentity(userID: "SYNTHETIC-follow-target"), name: "Synthetic user",
      username: "synthetic_user", avatar: nil, bio: nil, followers: 10, following: 5,
      available: true, followed: followed)
  }

  @Test func immediateToggleRightAfterInitPublishesFailureAndClearsPending() async throws {
    let model = FollowModel(
      coordinator: FollowCoordinator(
        store: TimelineStore(), performer: ImmediateFollowPerformer(fail: true)))
    let target = user(followed: false)
    model.toggle(target, owner: owner)
    #expect(model.isPending(target, owner: owner))
    try await waitForObservation { model.failure?.user == target.id }
    #expect(!model.isPending(target, owner: owner))
    #expect(model.isFollowing(target, owner: owner) == false)
  }

  @Test func immediateToggleRightAfterInitPublishesCompletionAndClearsPending() async throws {
    var changedTargets: [FollowTarget] = []
    let model = FollowModel(
      coordinator: FollowCoordinator(
        store: TimelineStore(), performer: ImmediateFollowPerformer(fail: false))
    ) { target in
      changedTargets.append(target)
    }
    let target = user(followed: false)
    model.toggle(target, owner: owner)
    #expect(model.isPending(target, owner: owner))
    try await waitForObservation { !model.isPending(target, owner: owner) }
    #expect(model.failure == nil)
    #expect(changedTargets == [FollowTarget(owner: owner, user: target.id)])
  }
}

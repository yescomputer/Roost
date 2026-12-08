import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

private actor VoteJournal: PollVoteJournaling {
  var values: [PollVoteTarget: PollVoteReceipt] = [:]
  func receipt(for target: PollVoteTarget) -> PollVoteReceipt? { values[target] }
  func claim(_ choice: PollChoiceID, for target: PollVoteTarget) throws {
    guard values[target] == nil else { throw PollVoteError.uncertain }
    values[target] = PollVoteReceipt(choice: choice, confirmed: false)
  }
  func confirm(_ choice: PollChoiceID, for target: PollVoteTarget) {
    values[target] = PollVoteReceipt(choice: choice, confirmed: true)
  }
  func releaseUnsent(_ choice: PollChoiceID, for target: PollVoteTarget) { values[target] = nil }
}
private actor RecordingVotes: PollVotePerforming {
  private(set) var calls = 0
  let error: (any Error)?
  init(error: (any Error)? = nil) { self.error = error }
  func vote(_ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity, owner: AccountRef)
    async throws -> PostPoll
  {
    calls += 1
    if let error { throw error }
    return PostPoll(
      id: poll.id,
      choices: poll.choices.map {
        .init(id: $0.id, label: $0.label, votes: $0.id == "choice1" ? 12 : 8, image: $0.image)
      }, endsAt: poll.endsAt,
      countsAreFinal: false, name: poll.name, api: poll.api,
      selectedChoiceID: choice.rawValue, selectionIsValid: true)
  }
}

struct PollTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let post = PostIdentity(postID: "synthetic-post")
  private let author = UserIdentity(userID: "100002")
  private let now = Date(timeIntervalSince1970: 1_000)
  private var poll: PostPoll {
    PostPoll(
      id: "card://synthetic",
      choices: [
        .init(id: "choice1", label: "First", votes: 4),
        .init(id: "choice2", label: "Second"),
      ], endsAt: now.addingTimeInterval(3600),
      countsAreFinal: false, name: "poll2choice_text_only", api: "capi://passthrough/1",
      selectionIsValid: true)
  }
  private func seed(
    _ store: TimelineStore, account: AccountRef, timeline: TimelineKind = .home,
    value: PostPoll? = nil
  ) async throws -> TimelineBinding {
    let query = QueryIdentity(account: account.id, timeline: timeline)
    let binding = try await store.bind(slotID: UUID(), query: query, account: account)
    let ticket = try await store.begin(.refresh, binding: binding)
    var patch = PostPatch(id: post)
    patch.card = .value(
      PostCard(
        kind: .poll, url: URL(string: "https://example.invalid/poll")!,
        poll: value ?? poll))
    var delta = EntityDelta()
    delta.posts = [patch]
    let entry = TimelineEntry(
      id: .init(query: query, entryID: "one"), sortIndex: "1",
      content: .item(.post(.present(post), repost: nil)))
    try await store.commit(
      .init(
        entities: delta,
        patch: .init(query: query, direction: .refresh, instructions: [.add([entry])]), issues: []),
      ticket: ticket,
      lease: RequestLease(
        credential: CredentialRef(
          account: account,
          audience: .xWeb, mode: .cookie, revision: 1), queryGeneration: ticket.generation))
    return binding
  }

  private func imagePoll(
    count: Int, selectionValidity: Bool? = true, unsafe: Bool = false, width: Int? = 160
  )
    -> PostPoll
  {
    PostPoll(
      id: "card://images",
      choices: (1...count).reversed().map {
        .init(
          id: "choice\($0)", label: "Option \($0)", votes: 0,
          image: .init(
            url: URL(
              string: unsafe
                ? "http://example.invalid/\($0).png" : "https://example.invalid/\($0).png")!,
            width: width, height: 160, alt: nil))
      }, endsAt: now.addingTimeInterval(3600), countsAreFinal: false,
      name: "1906814671912599552:poll_choice_images", api: "capi://passthrough/1",
      selectionIsValid: selectionValidity)
  }

  @Test func completeImageBindingsVoteByIdentityAndRejectOldOrUnsafeSnapshots() throws {
    for count in 2...4 {
      let value = imagePoll(count: count)
      #expect(PollProtocol.canVote(in: value, author: author, owner: owner, now: now))
      #expect(
        try PollProtocol.selectedChoice(for: .init("choice\(count)"), in: value) == String(count))
      #expect(
        !PollProtocol.canVote(
          in: imagePoll(count: count, selectionValidity: nil), author: author, owner: owner,
          now: now))
      #expect(
        !PollProtocol.canVote(
          in: imagePoll(count: count, unsafe: true), author: author, owner: owner, now: now))
      #expect(
        !PollProtocol.canVote(
          in: value.selecting("choice1"), author: author, owner: owner, now: now))
      for width: Int? in [nil, 0, 32769] {
        #expect(
          !PollProtocol.canVote(
            in: imagePoll(count: count, width: width), author: author, owner: owner, now: now))
      }
    }
  }

  @Test func test_ACTION_07_mapsStableChoiceAndCommitsOnlyServerCountsAcrossPages() async throws {
    #expect(try PollProtocol.selectedChoice(for: .init("choice2"), in: poll) == "2")
    #expect(throws: PollVoteError.unknownChoice) {
      try PollProtocol.selectedChoice(for: .init("bogus"), in: poll)
    }
    let store = TimelineStore()
    let home = try await seed(store, account: owner)
    let detail = try await seed(store, account: owner, timeline: .post)
    let other = AccountRef(id: AccountID(userID: "100003"), sessionGeneration: 1)
    let otherPage = try await seed(store, account: other)
    let sender = RecordingVotes()
    let coordinator = PollVoteCoordinator(performer: sender, journal: VoteJournal(), store: store)
    let result = try await coordinator.vote(
      .init("choice2"), in: poll, post: post,
      author: author, owner: owner, now: now)
    #expect(result.choices.map(\.votes) == [12, 8])
    for page in [home, detail] {
      #expect(try await store.snapshot(page).posts[post]?.post.card?.poll == result)
    }
    #expect(
      try await store.snapshot(otherPage).posts[post]?.post.card?.poll?.selectedChoiceID == nil)
    await #expect(throws: (any Error).self) {
      try await coordinator.vote(
        .init("choice1"), in: poll, post: post, author: author,
        owner: owner, now: now)
    }
    #expect(await sender.calls == 1)
    // A later partial response cannot erase an irreversible confirmation on the same card.
    _ = try await seed(store, account: owner, timeline: .search)
    #expect(
      try await store.snapshot(home).posts[post]?.post.card?.poll?.selectedChoiceID == "choice2")
  }

  @Test func imageConfirmationSurvivesRefreshAcrossPagesAndSeparatesOwners() async throws {
    let value = imagePoll(count: 4)
    let store = TimelineStore()
    let home = try await seed(store, account: owner, value: value)
    let detail = try await seed(store, account: owner, timeline: .post, value: value)
    let other = AccountRef(id: AccountID(userID: "100003"), sessionGeneration: 1)
    let otherPage = try await seed(store, account: other, value: value)
    let sender = RecordingVotes()
    let journal = VoteJournal()
    let coordinator = PollVoteCoordinator(performer: sender, journal: journal, store: store)
    let result = try await coordinator.vote(
      .init("choice4"), in: value, post: post,
      author: author, owner: owner, now: now)
    #expect(result.choices.allSatisfy { $0.image != nil })
    for page in [home, detail] {
      #expect(try await store.snapshot(page).posts[post]?.post.card?.poll == result)
    }
    _ = try await seed(store, account: owner, timeline: .search, value: value)
    #expect(
      try await store.snapshot(home).posts[post]?.post.card?.poll?.selectedChoiceID == "choice4")
    #expect(
      try await store.snapshot(otherPage).posts[post]?.post.card?.poll?.selectedChoiceID == nil)
    let reopened = PollVoteCoordinator(performer: sender, journal: journal, store: store)
    await #expect(throws: (any Error).self) {
      try await reopened.vote(
        .init("choice1"), in: value, post: post,
        author: author, owner: owner, now: now)
    }
    #expect(await sender.calls == 1)
  }

  @Test func timeoutBlocksReplayAcrossCoordinatorRecreationWithoutInventingASelection() async throws
  {
    let store = TimelineStore()
    let page = try await seed(store, account: owner)
    let journal = VoteJournal()
    let sender = RecordingVotes(error: URLError(.timedOut))
    for _ in 0..<2 {
      let coordinator = PollVoteCoordinator(performer: sender, journal: journal, store: store)
      await #expect(throws: (any Error).self) {
        try await coordinator.vote(
          .init("choice2"), in: poll, post: post,
          author: author, owner: owner, now: now)
      }
    }
    #expect(await sender.calls == 1)
    #expect(try await store.snapshot(page).posts[post]?.post.card?.poll == poll)
    let receipt = await journal.receipt(for: .init(owner: owner, post: post, cardURI: poll.id))
    #expect(receipt?.confirmed == false)
  }

  @Test func ownClosedAndAlreadyVotedPollsNeverReachSender() async throws {
    let sender = RecordingVotes()
    let coordinator = PollVoteCoordinator(
      performer: sender, journal: VoteJournal(), store: TimelineStore())
    await #expect(throws: PollVoteError.unavailable) {
      try await coordinator.vote(
        .init("choice1"), in: poll, post: post,
        author: .init(userID: owner.id.userID), owner: owner, now: now)
    }
    await #expect(throws: PollVoteError.closed) {
      try await coordinator.vote(
        .init("choice1"), in: poll, post: post,
        author: author, owner: owner, now: now.addingTimeInterval(3601))
    }
    await #expect(throws: PollVoteError.alreadyVoted) {
      try await coordinator.vote(
        .init("choice1"), in: poll.selecting("choice2"), post: post,
        author: author, owner: owner, now: now)
    }
    #expect(await sender.calls == 0)
  }

  @Test func confirmedResponseFromSupersededSessionCannotModifyCurrentPages() async throws {
    let store = TimelineStore()
    let current = AccountRef(id: owner.id, sessionGeneration: 2)
    let page = try await seed(store, account: current)
    await #expect(throws: OwnershipError.superseded) {
      try await store.applyPollVote(poll.selecting("choice1"), post: post, account: owner)
    }
    #expect(try await store.snapshot(page).posts[post]?.post.card?.poll?.selectedChoiceID == nil)
  }

  @Test func uncertainVoteReceiptReconcilesFromReadOnlyServerPollWithoutResending() async throws {
    let store = TimelineStore()
    let page = try await seed(store, account: owner)
    let journal = VoteJournal()
    let sender = RecordingVotes(error: URLError(.timedOut))
    let coordinator = PollVoteCoordinator(performer: sender, journal: journal, store: store)
    let target = PollVoteTarget(owner: owner, post: post, cardURI: poll.id)
    await #expect(throws: (any Error).self) {
      try await coordinator.vote(
        .init("choice2"), in: poll, post: post, author: author, owner: owner, now: now)
    }
    #expect(await sender.calls == 1)
    #expect(await journal.receipt(for: target)?.confirmed == false)

    // Server had not recorded the vote yet: receipt stays uncertain and no write is re-sent.
    #expect(try await coordinator.reconcile(poll: poll, for: target)?.confirmed == false)
    #expect(await journal.receipt(for: target)?.confirmed == false)
    #expect(await sender.calls == 1)

    // Fresh read-only server poll confirms choice2: receipt upgrades to confirmed and updates store.
    let serverConfirmed = PostPoll(
      id: poll.id,
      choices: [
        .init(id: "choice1", label: "First", votes: 4),
        .init(id: "choice2", label: "Second", votes: 1),
      ],
      endsAt: poll.endsAt, countsAreFinal: false, name: poll.name, api: poll.api,
      selectedChoiceID: "choice2", selectionIsValid: true)
    let reconciled = try await coordinator.reconcile(poll: serverConfirmed, for: target)
    #expect(reconciled == PollVoteReceipt(choice: .init("choice2"), confirmed: true))
    #expect(await journal.receipt(for: target)?.confirmed == true)
    #expect(await sender.calls == 1)
    #expect(
      try await store.snapshot(page).posts[post]?.post.card?.poll?.selectedChoiceID == "choice2")
  }
}

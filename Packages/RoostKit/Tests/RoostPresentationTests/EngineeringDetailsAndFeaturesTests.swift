import AVFoundation
import Foundation
import Observation
import RoostApplication
import RoostCredentials
import RoostDiagnostics
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import RoostSynthetic
import Synchronization
import Testing

@testable import RoostUI

private actor RecordingPreheatImages: ImageLoading {
  private(set) var loadCalls = 0
  func validateAccess(_ access: ImageAccess) throws {}
  func preview(_ request: ImageRequest) -> LoadedImage? { nil }
  func load(_ request: ImageRequest) throws -> LoadedImage {
    loadCalls += 1
    throw ImageLoadError.unavailable
  }
}

private actor UncertainPollJournal: PollVoteJournaling {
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

private actor CountingVotePerformer: PollVotePerforming {
  private(set) var calls = 0
  func vote(_ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity, owner: AccountRef)
    throws -> PostPoll
  {
    calls += 1
    throw URLError(.timedOut)
  }
}

private actor UnsentVotePerformer: PollVotePerforming {
  private(set) var calls = 0
  func vote(_ choice: PollChoiceID, in poll: PostPoll, post: PostIdentity, owner: AccountRef)
    throws -> PostPoll
  {
    calls += 1
    throw PollVoteError.unavailable
  }
}

@MainActor private final class SpacePlaybackFixture: InlinePlaybackSession {
  var player: AVPlayer? { nil }
  var onEnd: (@MainActor @Sendable () -> Void)?
  var onFailure: (@MainActor @Sendable () -> Void)?
  var onControl: (@MainActor @Sendable (PlaybackControl) -> Void)?
  var played = 0
  var stopped = 0
  func play() {
    played += 1
    onControl?(.playing)
  }
  func stop() {
    stopped += 1
    onEnd = nil
    onFailure = nil
    onControl = nil
  }
}

@MainActor private final class ImmediateAudioLease: GalleryAudioLease {
  func release() {}
}

@MainActor struct EngineeringDetailsAndFeaturesTests {
  private let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
  private let second = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
  private let mediaEnv = MediaEnvironment(
    isExpensive: false, isConstrained: false, isLowPower: false)

  @Test func mediaLayoutModelLocksDecodedAspectRatioWarmsFromDiskAndClearsMemory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = MediaLayoutLockStore(root: root)
    _ = try await store.record(
      width: 1200, height: 800, for: "https://pbs.twimg.com/media/warm.jpg", owner: owner)

    let model = MediaLayoutModel(store: store)
    model.synchronize([owner, second])
    await model.warm(account: owner.id)
    #expect(
      model.aspectRatio(for: "https://pbs.twimg.com/media/warm.jpg", account: owner.id) == 1.5)
    #expect(
      model.aspectRatio(for: "https://pbs.twimg.com/media/warm.jpg", account: second.id) == nil)

    model.record(
      width: 900, height: 1200, for: "https://pbs.twimg.com/media/live.jpg", owner: owner)
    #expect(
      model.aspectRatio(for: "https://pbs.twimg.com/media/live.jpg", account: owner.id) == 0.75)

    model.clearMemory()
    #expect(
      model.aspectRatio(for: "https://pbs.twimg.com/media/live.jpg", account: owner.id) == nil)
  }

  @Test func mediaLayoutModelInvalidatesOnlyReadersOfTheRecordedKey() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = MediaLayoutModel(store: MediaLayoutLockStore(root: root))
    model.synchronize([owner])
    let watched = "https://pbs.twimg.com/media/watched.jpg"
    let changed = Mutex(0)
    func observe() {
      withObservationTracking {
        _ = model.aspectRatio(for: watched, account: owner.id)
      } onChange: {
        changed.withLock { $0 += 1 }
      }
    }
    observe()
    model.record(width: 4, height: 3, for: "https://pbs.twimg.com/media/other.jpg", owner: owner)
    #expect(changed.withLock { $0 } == 0)
    model.record(width: 4, height: 3, for: watched, owner: owner)
    #expect(changed.withLock { $0 } == 1)
    observe()
    model.clearMemory()
    #expect(changed.withLock { $0 } == 2)
    #expect(model.aspectRatio(for: watched, account: owner.id) == nil)
  }

  @Test func postDetailPreheatRetainsSnapshotExpiresByTTLAndClearsOnLockOrAccountChange()
    async throws
  {
    let clock = Mutex(Date(timeIntervalSince1970: 1_760_000_000))
    let coordinator = PostDetailPreheatCoordinator(capacity: 2, ttl: 30) {
      clock.withLock { $0 }
    }
    let images = RecordingPreheatImages()
    let avatarURL = try #require(
      URL(string: "https://pbs.twimg.com/profile_images/1/avatar_normal.jpg"))
    let mediaURL = try #require(URL(string: "https://pbs.twimg.com/media/sample_photo.jpg"))

    func makeRow(_ id: String) -> PostRowModel {
      PostRowModel(
        id: PostIdentity(postID: id),
        owner: owner,
        revision: 1,
        author: UserRowModel(
          id: UserIdentity(userID: "900001"), name: "Author", username: "author",
          avatar: avatarURL, bio: nil, followers: nil, following: nil, available: true),
        text: AttributedString("Body \(id)"),
        createdAt: Date(timeIntervalSince1970: 1_760_000_000),
        counts: [:],
        media: [
          Media(
            id: .remote("m-\(id)"), kind: .image, previewURL: mediaURL, alt: nil,
            width: 1200, height: 800, durationMilliseconds: nil, variants: [])
        ],
        quote: nil,
        repostedBy: nil,
        article: nil,
        available: true)
    }

    let first = makeRow("post-1")
    coordinator.preheat(first, images: images, environment: mediaEnv)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-1"), owner: owner) == first)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-1"), owner: second) == nil)

    // Capacity 2 evicts post-1 when post-2 and post-3 are preheated.
    coordinator.preheat(makeRow("post-2"), images: images, environment: mediaEnv)
    coordinator.preheat(makeRow("post-3"), images: images, environment: mediaEnv)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-1"), owner: owner) == nil)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-3"), owner: owner) != nil)

    // Advancing past TTL invalidates remaining snapshots without mutating observed storage during read.
    clock.withLock { $0 = $0.addingTimeInterval(31) }
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-3"), owner: owner) == nil)

    coordinator.preheat(makeRow("post-4"), images: images, environment: mediaEnv)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-4"), owner: owner) != nil)
    coordinator.retain([second])
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-4"), owner: owner) == nil)

    coordinator.preheat(makeRow("post-5"), images: images, environment: mediaEnv)
    coordinator.clear()
    #expect(coordinator.snapshot(for: PostIdentity(postID: "post-5"), owner: owner) == nil)
  }

  @Test func postDetailPreheatDisplayPreservesRecoverableFailureAndFollowsAuthoritativeResults() {
    let post = PostRowModel(
      id: PostIdentity(postID: "reply-1"), owner: owner, revision: 1,
      author: nil, text: AttributedString("Preheated focal reply"), createdAt: nil,
      counts: [:], media: [], quote: nil, repostedBy: nil, article: nil, available: true)

    // Opening / loading keeps preheated focal post readable.
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
        detailDeletedByYou: false, pagePhase: .opening, cacheState: .missing,
        isRefreshing: true, refreshFailure: nil, hasFreshRefresh: false, preheated: post)
        == .loading(post))

    // Recoverable network failures retain same-account/same-session focal post.
    for failure: TimelineFailure in [
      .transport, .offline, .localThrottle, .rateLimited, .decoding, .verification,
    ] {
      #expect(
        PostDetailPreheatDisplay.resolve(
          isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
          detailDeletedByYou: false, pagePhase: .ready, cacheState: .missing,
          isRefreshing: false, refreshFailure: failure, hasFreshRefresh: false, preheated: post)
          == .recoverableFailure(post, failure))
      #expect(
        !PostDetailPreheatDisplay.shouldSuppressEntityOnlyRows(
          isPostDetail: true, cacheState: .entityOnly, pagePhase: .ready, refreshFailure: failure))
    }

    // Authoritative failures, deletion, fresh empty response, and mismatched session/account do not keep preheated copy.
    for terminal: TimelineFailure in [.accountAccess, .unavailable, .superseded] {
      #expect(
        PostDetailPreheatDisplay.resolve(
          isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
          detailDeletedByYou: false, pagePhase: .ready, cacheState: .missing,
          isRefreshing: false, refreshFailure: terminal, hasFreshRefresh: false, preheated: post)
          == .none)
      #expect(
        PostDetailPreheatDisplay.shouldSuppressEntityOnlyRows(
          isPostDetail: true, cacheState: .entityOnly, pagePhase: .ready, refreshFailure: terminal))
    }
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
        detailDeletedByYou: true, pagePhase: .ready, cacheState: .missing,
        isRefreshing: false, refreshFailure: nil, hasFreshRefresh: false, preheated: post)
        == .none)
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
        detailDeletedByYou: false, pagePhase: .failed, cacheState: .missing,
        isRefreshing: false, refreshFailure: nil, hasFreshRefresh: false, preheated: post)
        == .none)
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: owner, hasRows: false,
        detailDeletedByYou: false, pagePhase: .ready, cacheState: .fresh,
        isRefreshing: false, refreshFailure: nil, hasFreshRefresh: true, preheated: post)
        == .none)
    let nextSession = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: nextSession, hasRows: false,
        detailDeletedByYou: false, pagePhase: .opening, cacheState: .missing,
        isRefreshing: true, refreshFailure: nil, hasFreshRefresh: false, preheated: post)
        == .none)
    #expect(
      PostDetailPreheatDisplay.resolve(
        isPostDetail: true, focalPostID: "reply-1", account: second, hasRows: false,
        detailDeletedByYou: false, pagePhase: .opening, cacheState: .missing,
        isRefreshing: true, refreshFailure: nil, hasFreshRefresh: false, preheated: post)
        == .none)

    let coordinator = PostDetailPreheatCoordinator()
    let images = RecordingPreheatImages()
    coordinator.preheat(post, images: images, environment: mediaEnv)
    let beforeRevision = coordinator.invalidationRevision
    coordinator.invalidate(post: PostIdentity(postID: "reply-1"), owner: owner)
    #expect(coordinator.invalidationRevision != beforeRevision)
    #expect(coordinator.snapshot(for: PostIdentity(postID: "reply-1"), owner: owner) == nil)
  }

  /// A vote refused before it was sent leaves no receipt: the poll returns to ready with a
  /// notice, and the vote can be sent again.
  @Test func anUnsentVoteReturnsThePollToReadyInsteadOfLockingIt() async throws {
    let performer = UnsentVotePerformer()
    let coordinator = PollVoteCoordinator(
      performer: performer, journal: UncertainPollJournal(), store: TimelineStore())
    let model = PollVotingModel(coordinator: coordinator)
    await model.synchronize([owner], journalAvailable: true)
    let poll = PostPoll(
      id: "card://poll-unsent",
      choices: [.init(id: "choice1", label: "Yes", votes: 1), .init(id: "choice2", label: "No")],
      endsAt: Date().addingTimeInterval(3600), countsAreFinal: false,
      name: "poll2choice_text_only", api: "capi://passthrough/1", selectionIsValid: true)
    let target = PollVoteTarget(
      owner: owner, post: PostIdentity(postID: "poll-post-unsent"), cardURI: poll.id)
    await model.load(target)
    #expect(model.states[target] == PollVotingModel.State.ready)
    let author = UserIdentity(userID: "poll-author")
    model.submit("choice1", poll: poll, target: target, author: author)
    await expectObservation { model.unsent.contains(target) }
    #expect(model.states[target] == PollVotingModel.State.ready)
    // The returned-to-ready vote plays the error feedback, like a refused one.
    #expect(
      PostPollView.voteFeedback(from: .submitting, to: .ready)
        == PostPollView.voteFeedback(from: .submitting, to: .unavailable))
    #expect(PostPollView.voteFeedback(from: .submitting, to: .ready) != nil)
    model.submit("choice2", poll: poll, target: target, author: author)
    #expect(model.states[target] == PollVotingModel.State.submitting)
    #expect(!model.unsent.contains(target))
    await expectObservation { model.unsent.contains(target) }
    #expect(await performer.calls == 2)
  }

  @Test func pollVotingCheckResultConfirmsUncertainReceiptWithoutResendingWrite() async throws {
    let journal = UncertainPollJournal()
    let performer = CountingVotePerformer()
    let store = TimelineStore()
    let coordinator = PollVoteCoordinator(performer: performer, journal: journal, store: store)
    let model = PollVotingModel(coordinator: coordinator)
    await model.synchronize([owner], journalAvailable: true)

    let postID = PostIdentity(postID: "poll-post-1")
    let poll = PostPoll(
      id: "card://poll-1",
      choices: [
        .init(id: "choice1", label: "Yes", votes: 3),
        .init(id: "choice2", label: "No", votes: 2),
      ],
      endsAt: Date().addingTimeInterval(3600),
      countsAreFinal: false,
      name: "poll2choice_text_only",
      api: "capi://passthrough/1",
      selectionIsValid: true)
    let target = PollVoteTarget(owner: owner, post: postID, cardURI: poll.id)

    try await journal.claim(.init("choice2"), for: target)
    await model.load(target)
    #expect(model.states[target] == PollVotingModel.State.uncertain)

    let confirmedPoll = PostPoll(
      id: poll.id,
      choices: [
        .init(id: "choice1", label: "Yes", votes: 3),
        .init(id: "choice2", label: "No", votes: 3),
      ],
      endsAt: poll.endsAt,
      countsAreFinal: false,
      name: poll.name,
      api: poll.api,
      selectedChoiceID: "choice2",
      selectionIsValid: true)
    model.checkResult(target) { confirmedPoll }
    await expectObservation { model.states[target] == PollVotingModel.State.confirmed("choice2") }
    #expect(await performer.calls == 0)
  }

  @Test func chatModelUnlocksWithPINClearsInvalidSavedPINAndTearsDownMemoryOnSwitchOrLock()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let synthetic = SyntheticChat()
    let outbox = ChatOutboxJournal(root: try! ApplicationSupportRoot.temporaryForTesting(root))
    let coordinator = ChatCoordinator(
      source: synthetic, crypto: synthetic, tokens: synthetic, outbox: outbox)
    try await coordinator.synchronize([owner, second])
    let pinStore = ChatPINStore(store: SyntheticChatSecretStore())
    let model = ChatModel(coordinator: coordinator, pinStore: pinStore, owner: owner)

    // Invalid PIN fails and removes any previously stored PIN.
    try await pinStore.save("999999", for: owner.id)
    await model.loadInbox()
    #expect(model.keyringState == .locked)
    #expect(try await pinStore.read(owner.id) == nil)

    // Valid synthetic PIN ("2468") unlocks, loads conversations & requests, and saves to device store.
    let unlocked = await model.submitPIN(SyntheticChat.defaultPIN, rememberOnDevice: true)
    #expect(unlocked)
    #expect(!model.conversations.isEmpty)
    #expect(try await pinStore.read(owner.id) == SyntheticChat.defaultPIN)

    let convID = try #require(model.conversations.first?.id)
    await model.loadConversation(convID)
    #expect(model.messagesByConversation[convID]?.isEmpty == false)

    // Locking the account's memory immediately wipes decrypted conversations and messages.
    model.lockAccountMemory()
    #expect(model.keyringState == .locked)
    #expect(model.conversations.isEmpty && model.messagesByConversation.isEmpty)

    // Re-unlocking via saved PIN and then switching accounts wipes previous account memory too.
    await model.loadInbox()
    #expect(!model.conversations.isEmpty)
    model.invalidate()
    #expect(model.keyringState == .locked && model.conversations.isEmpty)
    let secondModel = ChatModel(coordinator: coordinator, pinStore: pinStore, owner: second)
    #expect(secondModel.keyringState == .locked && secondModel.conversations.isEmpty)
  }

  @Test func chatModelQueuesMultipleSharedMessagesAndAcknowledgesOnlyOnConsumption() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }

    let synthetic = SyntheticChat()
    let outbox = ChatOutboxJournal(root: try! ApplicationSupportRoot.temporaryForTesting(root))
    let coordinator = ChatCoordinator(
      source: synthetic, crypto: synthetic, tokens: synthetic, outbox: outbox)
    try await coordinator.synchronize([owner])
    let pinStore = ChatPINStore(store: SyntheticChatSecretStore())
    var acknowledged: [UUID] = []
    let model = ChatModel(
      coordinator: coordinator, pinStore: pinStore,
      acknowledgeSharedMessage: { acknowledged.append($0) }, owner: owner)

    let first = PendingSharedMessage(id: UUID(), conversationID: "conv-1", text: "One")
    let second = PendingSharedMessage(id: UUID(), conversationID: "conv-1", text: "Two")
    let general = PendingSharedMessage(id: UUID(), conversationID: nil, text: "General")

    #expect(model.stageSharedMessage(first, owner: owner))
    #expect(!model.stageSharedMessage(first, owner: owner))
    #expect(model.stageSharedMessage(second, owner: owner))
    #expect(model.stageSharedMessage(general, owner: owner))
    #expect(model.pendingSharedTextByConversation["conv-1"] == "One")
    #expect(model.pendingSharedMessageText == "General")

    // Locking memory clears in-memory staging without acknowledging/deleting durable inbox items.
    model.lockAccountMemory()
    #expect(model.pendingSharedTextByConversation.isEmpty)
    #expect(model.pendingSharedMessageText == nil)
    #expect(acknowledged.isEmpty)

    // Re-staging afterwards restores both items in FIFO order and acknowledges on consume.
    #expect(model.stageSharedMessage(first, owner: owner))
    #expect(model.stageSharedMessage(second, owner: owner))
    #expect(model.stageSharedMessage(general, owner: owner))
    #expect(model.consumePendingSharedText(for: "conv-1") == "One")
    #expect(acknowledged == [first.id])
    #expect(model.pendingSharedTextByConversation["conv-1"] == "Two")
    #expect(model.consumePendingSharedText(for: "conv-1") == "Two")
    #expect(acknowledged == [first.id, second.id])
    model.dismissPendingSharedMessage()
    #expect(acknowledged == [first.id, second.id, general.id])
  }

  @Test func videoTrimBoundsNeverInvertSliderRangesAcrossQuantizationAndReopen() {
    let durations = [0.05, 0.1, 0.2, 1.001, 1.2, 1.3, 1.7, 5.2, 10.001, 10.3, 140.001, 600.0]
    for duration in durations {
      let startRange = VideoTrimBounds.startRange(duration: duration)
      #expect(startRange.lowerBound <= startRange.upperBound)
      let maxStart = startRange.upperBound
      let endRangeAtMax = VideoTrimBounds.endRange(start: maxStart, duration: duration)
      #expect(endRangeAtMax.lowerBound <= endRangeAtMax.upperBound)
      let trim = VideoTrimBounds.quantize(
        start: maxStart, end: endRangeAtMax.upperBound, duration: duration)
      #expect(trim.start.seconds <= startRange.upperBound + 0.000_001)
      #expect(trim.end.seconds <= duration + 0.000_001)
      let reopenedStart = VideoTrimBounds.clampStart(trim.start.seconds, duration: duration)
      let reopenedEndRange = VideoTrimBounds.endRange(start: reopenedStart, duration: duration)
      #expect(reopenedEndRange.lowerBound <= reopenedEndRange.upperBound)
      #expect(reopenedEndRange.upperBound <= duration)
    }
  }

  @Test func revealedForViewingAllowsGalleryViewingWithoutAuthorizingExport() {
    let warning = PostMediaWarning(title: "Sensitive", text: "Warning")
    let photo = Media(
      id: .remote("m-1"), kind: .image,
      previewURL: URL(string: "https://pbs.twimg.com/media/example.jpg"), alt: nil, width: 100,
      height: 100, durationMilliseconds: nil, variants: [])
    let restricted = MediaAccess(
      warning: warning, isRevealed: false, available: true,
      downloads: [photo.id: .allowed], requiresMembership: true)
    #expect(restricted.isMasked)
    #expect(!restricted.canView(photo))
    #expect(!restricted.canRequestDownload(photo))

    let revealed = restricted.revealedForViewing()
    #expect(revealed.isAllowed)
    #expect(revealed.canView(photo))
    #expect(!revealed.canExport)
    #expect(!revealed.canRequestDownload(photo))
  }

  @Test func filterNonWordEscapeDoesNotMatchASCIIKOrSUnderCaseInsensitiveMatching() throws {
    let rule = try FilterPattern(FilterExpression(kind: .pattern, source: #"\Wale\W"#))
    #expect(rule.matches(" ale "))
    #expect(!rule.matches("sales"))
    #expect(!rule.matches("kalek"))
    #expect(!rule.matches("SALES"))
    #expect(!rule.matches("KALEK"))

    let bracketed = try FilterPattern(FilterExpression(kind: .pattern, source: #"[\W]ale[\W]"#))
    #expect(bracketed.matches(" ale "))
    #expect(!bracketed.matches("sales"))
    #expect(!bracketed.matches("kalek"))
  }

  @Test func spacePlayerClaimsInlinePoolTransitionsToPlayingAndReleasesOnStop() async throws {
    let syntheticSpaces = SyntheticAudioSpaces()
    let coordinator = AudioStreamCoordinator(source: syntheticSpaces)
    await coordinator.synchronizeAccount(owner)

    let session = SpacePlaybackFixture()
    let model = SpacePlayerModel(
      makeSession: { _ in session },
      acquireAudio: { ImmediateAudioLease() })
    let pool = InlinePlaybackPool()
    var competingStopped = 0
    pool.claim(UUID()) { competingStopped += 1 }

    await model.load(
      .space("1vOGwMNP"), owner: owner, coordinator: coordinator, pool: pool,
      environment: mediaEnv)
    #expect(competingStopped == 1)
    #expect(session.played == 1)
    #expect(model.phase == .playing)
    #expect(model.space?.id == "1vOGwMNP")

    model.stop()
    #expect(session.stopped == 1)
    #expect(model.phase == .idle)
  }
}

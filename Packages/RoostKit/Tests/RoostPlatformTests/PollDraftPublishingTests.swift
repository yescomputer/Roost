import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor PollDraftPause {
  private var continuation: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    await withCheckedContinuation { continuation in
      self.continuation = continuation
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }
  func entered() async {
    if continuation == nil { await withCheckedContinuation { arrivals.append($0) } }
  }
  func release() {
    continuation?.resume()
    continuation = nil
  }
}

private actor PollDraftFlow: PollCardCreating, PostCreating, MediaUploadCommands {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .poll] }
  enum Mode: Sendable {
    case success, preflightFailure, cardFailure, wrongOwner, wrongInput, postFailure
  }
  private var mode: Mode
  private var cardHook: (@Sendable () async throws -> Void)?
  private var postHook: (@Sendable () async throws -> Void)?
  private(set) var events: [String] = []
  private(set) var cards: [CreatedPollCard] = []
  init(_ mode: Mode = .success) { self.mode = mode }
  func setMode(_ mode: Mode) { self.mode = mode }
  func onCard(_ hook: @escaping @Sendable () async throws -> Void) { cardHook = hook }
  func onPost(_ hook: @escaping @Sendable () async throws -> Void) { postHook = hook }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) throws {
    guard case .poll = validation else { throw PublishingError.unavailable }
    events.append("preflight")
    if mode == .preflightFailure { throw PublishingError.unavailable }
  }
  func createCard(
    _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
  ) async throws -> CreatedPollCard {
    events.append("card")
    try await cardHook?()
    onDispatched()
    if mode == .cardFailure { throw URLError(.timedOut) }
    let card = CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object([
          "status": .string("OK"), "card_uri": .string("card://synthetic-\(cards.count)"),
        ]), httpStatus: 200),
      input: mode == .wrongInput
        ? PollCardInput(labels: ["Other", "Labels"], durationMinutes: 5) : input,
      owner: mode == .wrongOwner
        ? AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1) : owner)
    cards.append(card)
    return card
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    try await beforeSend()
    switch request {
    case .poll(_, let card):
      events.append("poll")
      #expect(card == cards.last && card.owner == owner)
      try await postHook?()
      onDispatched()
      if mode == .postFailure { throw URLError(.timedOut) }
      return PostIdentity(postID: "confirmed-poll")
    case .standard:
      events.append("plain")
      onDispatched()
      return PostIdentity(postID: "plain-post")
    default:
      throw PublishingError.unavailable
    }
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) throws
    -> String
  {
    events.append("upload")
    throw PublishingError.unavailable
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    throw PublishingError.unavailable
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) throws -> ProcessingState {
    throw PublishingError.unavailable
  }
  func status(mediaID: String, owner: AccountRef) throws -> ProcessingState {
    throw PublishingError.unavailable
  }
}

private struct PlainOnlyPublisher: PostCreating {
  let flow: PollDraftFlow
  var capabilities: PostCreationCapabilities { [.standard] }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard = request else { throw PublishingError.unavailable }
    return try await flow.create(
      request, owner: owner, beforeSend: beforeSend, onDispatched: onDispatched)
  }
}

@MainActor struct PollDraftPublishingTests {
  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let saved: Draft
    let root: URL
    var databaseURL: URL { root.appendingPathComponent("drafts.store") }
    func coordinator(
      _ flow: PollDraftFlow, drafts: DraftStore? = nil, hasCreator: Bool = true,
      plainOnly: Bool = false, registerPoll: Bool = true
    ) throws -> PublishCoordinator {
      PublishCoordinator(
        drafts: drafts ?? self.drafts, attachments: AttachmentStore(root: root),
        uploader: MediaUploader(
          commands: flow, policy: try ProcessingWaitPolicy(),
          scratch: root.appendingPathComponent("scratch")),
        publisher: plainOnly
          ? PlainOnlyPublisher(flow: flow)
          : PublishingPostDecorator(
            base: flow, capabilities: registerPoll ? [.standard, .poll] : [.standard]),
        category: { _, _ in "tweet_image" },
        pollCards: hasCreator ? .init(creator: PublishingCardDecorator(base: flow)) : nil)
    }
  }

  private func setup(choices: Int = 2, durationMinutes: Int = 5) async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    let owner = AccountRef(id: AccountID(userID: "synthetic-poll-owner"), sessionGeneration: 1)
    let login = UUID()
    try await database.beginLogin(account: owner.id, contextID: login)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: login),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: login)
    try await database.finishLoginCleanup(contextID: login)
    let drafts = DraftStore(persistence: database)
    let saved = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Synthetic question?",
        poll: DraftPoll(
          choices: (1...choices).map { .init(label: "Option \($0)") },
          durationMinutes: durationMinutes)),
      owner: owner)
    return Fixture(owner: owner, drafts: drafts, saved: saved, root: root)
  }

  private func final(_ coordinator: PublishCoordinator, fixture: Fixture) async throws
    -> PublishTaskSnapshot
  {
    for await snapshots in await coordinator.updates(owner: fixture.owner) {
      if let snapshot = snapshots.first(where: { $0.id == fixture.saved.id }),
        !snapshot.phase.isRunning
      {
        return snapshot
      }
    }
    throw CancellationError()
  }

  @Test func unregisteredPollCapabilityCannotCreateAnUnusedCardOrOrdinaryPost() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow()
    let coordinator = try f.coordinator(flow, registerPoll: false)
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.saved)) {
      try await coordinator.publish(f.saved, owner: f.owner)
    }
    #expect(await flow.events.isEmpty)
    #expect(await flow.cards.isEmpty)
    #expect(try await f.drafts.publication(for: f.saved.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.saved])
  }

  @Test(arguments: [2, 3, 4], [5, 61, 1440, 10080])
  func pollCreationIsPreflightedAndPublicationJournalPrecedesThePost(choices: Int, minutes: Int)
    async throws
  {
    let f = try await setup(choices: choices, durationMinutes: minutes)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow()
    await flow.onCard { () async throws -> Void in
      #expect(try await f.drafts.publication(for: f.saved.id, owner: f.owner) == nil)
    }
    await flow.onPost { () async throws -> Void in
      let receipt = try #require(try await f.drafts.publication(for: f.saved.id, owner: f.owner))
      #expect(receipt.post == nil && receipt.revision == f.saved.revision)
      #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.saved])
    }
    let coordinator = try f.coordinator(flow)
    #expect(
      try await coordinator.publish(f.saved, owner: f.owner)
        == PostIdentity(postID: "confirmed-poll"))
    #expect(await flow.events == ["preflight", "card", "poll"])
    #expect(await flow.cards.first?.input.durationMinutes == minutes)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
  }

  @Test(arguments: [PollDraftFlow.Mode.preflightFailure, .cardFailure, .wrongOwner, .wrongInput])
  fileprivate func failureBeforePublicationKeepsPollAndNeverCreatesATextPost(
    mode: PollDraftFlow.Mode
  ) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow(mode)
    let coordinator = try f.coordinator(flow)
    let cause: FailureCategory = mode == .cardFailure ? .timeout : .unavailable
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.saved, cause: cause)) {
      try await coordinator.publish(f.saved, owner: f.owner)
    }
    #expect(
      await flow.events == (mode == .preflightFailure ? ["preflight"] : ["preflight", "card"]))
    #expect(try await f.drafts.publication(for: f.saved.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.saved])
  }

  @Test(arguments: [
    "reply", "quote", "media", "five", "duration", "emptyLabel", "emptyQuestion",
    "longQuestion", "unsaved",
  ])
  func unsupportedOrUnsavedIntentStopsBeforeAnyRemoteStep(kind: String) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var draft = f.saved
    switch kind {
    case "reply": draft.target = .reply(PostIdentity(postID: "other"))
    case "quote": draft.target = .quote(PostIdentity(postID: "other"))
    case "media":
      draft.attachments = [
        .init(relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 1)
      ]
    case "five":
      draft.poll?.choices += [.init(label: "Third"), .init(label: "Fourth"), .init(label: "Fifth")]
    case "duration": draft.poll?.durationMinutes = 10081
    case "emptyLabel": draft.poll?.choices[0].label = " "
    case "emptyQuestion": draft.text = " "
    case "longQuestion": draft.text = String(repeating: "x", count: 281)
    default: draft.poll?.choices[0].label = "Unsaved edit"
    }
    if kind != "unsaved" {
      draft = try await f.drafts.save(draft, owner: f.owner)
    }
    let flow = PollDraftFlow()
    let coordinator = try f.coordinator(flow)
    let submitted = draft
    let cause: FailureCategory = kind == "unsaved" ? .changed : .invalidState
    await #expect(throws: PublishFailure(stage: .preparing, draft: draft, cause: cause)) {
      try await coordinator.publish(submitted, owner: f.owner)
    }
    #expect(await flow.events.isEmpty)
    #expect(try await f.drafts.publication(for: draft.id, owner: f.owner) == nil)
  }

  @Test(arguments: [false, true])
  func missingPollCapabilityNeverUsesOrdinaryPublisher(missingCreator: Bool) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow()
    let coordinator = try f.coordinator(
      flow, hasCreator: !missingCreator, plainOnly: !missingCreator)
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.saved)) {
      try await coordinator.publish(f.saved, owner: f.owner)
    }
    #expect(await flow.events.isEmpty)
  }

  @Test func absentPollUsesTheExistingPlainPostRoute() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var plain = f.saved
    plain.poll = nil
    plain = try await f.drafts.save(plain, owner: f.owner)
    let flow = PollDraftFlow()
    let coordinator = try f.coordinator(flow, hasCreator: false, plainOnly: true)
    #expect(
      try await coordinator.publish(plain, owner: f.owner) == PostIdentity(postID: "plain-post"))
    #expect(await flow.events == ["plain"])
  }

  @Test func uncertainPollSurvivesRestartAndExplicitRetryCreatesAFreshCard() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow(.postFailure)
    let coordinator = try f.coordinator(flow)
    // A write-stage timeout is an unknown outcome: the request may have been sent.
    await #expect(
      throws: PublishFailure(
        stage: .publishing, draft: f.saved, cause: .timeout, dispatched: true)
    ) {
      try await coordinator.publish(f.saved, owner: f.owner)
    }
    let reopenedStore = DraftStore(persistence: try await PersistenceActor.open(url: f.databaseURL))
    let reopened = try f.coordinator(flow, drafts: reopenedStore)
    let saved = try #require(try await reopenedStore.drafts(owner: f.owner).drafts.first)
    let receipt = try #require(try await reopenedStore.publication(for: saved.id, owner: f.owner))
    #expect(saved.poll == f.saved.poll)
    #expect(try await reopened.start(saved, owner: f.owner).phase == .failed(.publishing))
    await #expect(throws: PublishFailure(stage: .publishing, draft: saved)) {
      try await reopened.publish(saved, owner: f.owner)
    }
    #expect(await flow.events == ["preflight", "card", "poll"])
    let acknowledged = try #require(
      try await reopened.acknowledgeUncertainPost(
        saved.id, owner: f.owner, attempt: receipt.attempt))
    await flow.setMode(.success)
    #expect(
      try await reopened.publish(acknowledged, owner: f.owner)
        == PostIdentity(postID: "confirmed-poll"))
    let cards = await flow.cards
    #expect(cards.count == 2 && cards[0].cardURI != cards[1].cardURI)
    #expect(cards[0].input == cards[1].input)
    #expect(await flow.events == ["preflight", "card", "poll", "preflight", "card", "poll"])
    #expect(try await reopenedStore.drafts(owner: f.owner).drafts.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func cancellingCardPreparationNeverCreatesAPostOrPublicationJournal() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let pause = PollDraftPause()
    let flow = PollDraftFlow()
    await flow.onCard { await pause.wait() }
    let coordinator = try f.coordinator(flow)
    let first = try await coordinator.start(f.saved, owner: f.owner)
    await pause.entered()
    #expect(try await coordinator.start(f.saved, owner: f.owner).attempt == first.attempt)
    #expect(await coordinator.cancel(f.saved.id, owner: f.owner))
    await pause.release()
    #expect(try await final(coordinator, fixture: f).phase == .cancelled)
    #expect(await flow.events == ["preflight", "card"])
    #expect(try await f.drafts.publication(for: f.saved.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.saved])
  }

  @Test(arguments: [false, true])
  func editOrSessionChangeWhileMakingCardCannotPublishOldIntent(changeOwner: Bool) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow()
    await flow.onCard { () async throws -> Void in
      if changeOwner {
        await f.drafts.synchronize(AccountRef(id: f.owner.id, sessionGeneration: 2))
      } else {
        var edit = f.saved
        edit.poll?.choices[0].label = "Changed during card request"
        _ = try await f.drafts.save(edit, owner: f.owner)
      }
    }
    let coordinator = try f.coordinator(flow)
    await #expect(
      throws: PublishFailure(
        stage: .preparing, draft: f.saved, cause: changeOwner ? .superseded : .changed)
    ) {
      try await coordinator.publish(f.saved, owner: f.owner)
    }
    #expect(await flow.events == ["preflight", "card"])
    let owner = changeOwner ? AccountRef(id: f.owner.id, sessionGeneration: 2) : f.owner
    #expect(try await f.drafts.publication(for: f.saved.id, owner: owner) == nil)
  }

  @Test func confirmedPollCannotEraseAnEditOrRepeatEitherRemoteStep() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = PollDraftFlow()
    await flow.onPost { () async throws -> Void in
      var edit = f.saved
      edit.poll?.choices[1].label = "Keep this edit"
      _ = try await f.drafts.save(edit, owner: f.owner)
    }
    let coordinator = try f.coordinator(flow)
    let post = try await coordinator.publish(f.saved, owner: f.owner)
    let saved = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
    #expect(saved.poll?.choices[1].label == "Keep this edit")
    let reopened = try f.coordinator(flow)
    #expect(try await reopened.restore(saved, owner: f.owner)?.phase == .confirmedEarlier(post))
    #expect(try await reopened.publish(saved, owner: f.owner) == post)
    #expect(await flow.events == ["preflight", "card", "poll"])
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [saved])
  }
}

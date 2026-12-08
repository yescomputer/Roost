import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostProtocol
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

private actor ChoiceImageFlow: ChoiceImagePollCardCreating, PostCreating, MediaUploadCommands {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .choiceImagePoll] }
  var events: [String] = []
  var cardInputs: [PollCardInput] = []
  var failCard = false
  var failPost = false
  var cardHook: (@Sendable () async throws -> Void)?
  var finalHook: (@Sendable () async throws -> Void)?
  func configure(card: Bool = false, post: Bool = false) {
    failCard = card
    failPost = post
  }
  func onCard(_ hook: @escaping @Sendable () async throws -> Void) { cardHook = hook }
  func onFinalize(_ hook: @escaping @Sendable () async throws -> Void) { finalHook = hook }
  func validateChoiceImageCard(labels: [String], durationMinutes: Int, owner: AccountRef) {
    events.append("card-preflight")
  }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) throws {
    guard case .choiceImagePoll = validation else { throw PublishingError.unavailable }
    events.append("post-preflight")
  }
  func createCard(_ input: PollCardInput, owner: AccountRef) async throws -> CreatedPollCard {
    try await createCard(input, owner: owner, onDispatched: {})
  }
  func createCard(
    _ input: PollCardInput, owner: AccountRef, onDispatched: @escaping @Sendable () -> Void
  ) async throws -> CreatedPollCard {
    events.append("card")
    cardInputs.append(input)
    try await cardHook?()
    onDispatched()
    if failCard { throw URLError(.timedOut) }
    #expect(input.choiceImageMediaIDs?.count == input.labels.count)
    return CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object([
          "status": .string("OK"), "card_uri": .string("card://offline-choice-images"),
        ]), httpStatus: 200), input: input, owner: owner)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .choiceImagePoll:
      try await beforeSend()
      events.append("post")
      onDispatched()
      if failPost { throw URLError(.timedOut) }
      return PostIdentity(postID: "offline-image-poll")
    default:
      events.append("ordinary")
      throw PublishingError.unavailable
    }
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    events.append("INIT")
    #expect(mediaType == "image/png" && category == "card_image")
    return "offline-media-\(events.count)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    events.append("APPEND")
    #expect(segmentIndex == 0)
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    events.append("FINALIZE")
    try await finalHook?()
    return .succeeded
  }
  func status(mediaID: String, owner: AccountRef) throws -> ProcessingState {
    events.append("STATUS")
    throw PublishingError.unavailable
  }
}

@MainActor struct ChoiceImageDraftPublishingTests {
  private struct Fixture {
    let root: URL
    let owner: AccountRef
    let drafts: DraftStore
    let attachments: AttachmentStore
    let draft: Draft
    func coordinator(
      _ flow: ChoiceImageFlow, registerPost: Bool = true, registerImages: Bool = true,
      drafts: DraftStore? = nil
    ) throws -> PublishCoordinator {
      let uploader = MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("scratch"))
      return PublishCoordinator(
        drafts: drafts ?? self.drafts, attachments: attachments, uploader: uploader,
        publisher: PublishingPostDecorator(
          base: flow, capabilities: registerPost ? [.standard, .choiceImagePoll] : [.standard]),
        category: { _, _ in "tweet_image" }, choiceImageUploader: uploader,
        pollCards: .init(
          creator: PublishingCardDecorator(base: flow), choiceImages: registerImages ? flow : nil))
    }
  }
  private func setup() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let db = try await PersistenceActor.open(url: root.appendingPathComponent("drafts.store"))
    let owner = AccountRef(id: AccountID(userID: "offline-choice-owner"), sessionGeneration: 1)
    let login = UUID()
    try await db.beginLogin(account: owner.id, contextID: login)
    try await db.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: login),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await db.commitLogin(contextID: login)
    try await db.finishLoginCleanup(contextID: login)
    let store = AttachmentStore(root: root)
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 32, height: 16, bitsPerComponent: 8,
        bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let source = root.appendingPathComponent("source.png")
    let destination = try #require(
      CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    let first = try store.importFile(from: source, owner: owner.id, contentType: "image/png")
    let second = try store.importFile(from: source, owner: owner.id, contentType: "image/png")
    let drafts = DraftStore(persistence: db)
    let draft = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "An offline image question?",
        poll: DraftPoll(
          choices: [.init(label: "First", image: first), .init(label: "Second", image: second)],
          durationMinutes: 1440, imageIntent: true)), owner: owner)
    return Fixture(root: root, owner: owner, drafts: drafts, attachments: store, draft: draft)
  }

  @Test(arguments: [false, true])
  func missingImageCardOrPostRegistrationStopsBeforeAnyUpload(missingCard: Bool) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(
      flow, registerPost: missingCard, registerImages: !missingCard)
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.draft)) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(await flow.events.isEmpty)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.draft])
  }

  @Test(arguments: ["missing", "corruptSecond", "legacyReceipt", "wrongCategory"])
  func slotsAndPreparedReceiptsAreCheckedBeforeSending(kind: String) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var draft = f.draft
    if kind == "missing" { draft.poll?.choices[1].image = nil }
    if kind == "corruptSecond" {
      let second = try #require(draft.poll?.choices[1].image)
      try Data("not an image".utf8).write(to: f.attachments.url(for: second, owner: f.owner.id))
    }
    if kind == "legacyReceipt" || kind == "wrongCategory" {
      for index in 0..<2 {
        let attachment = try #require(draft.poll?.choices[index].image)
        let prepared = try ChoiceImageUploadPreparation.prepare(
          f.attachments.url(for: attachment, owner: f.owner.id), mediaType: attachment.contentType,
          directory: f.root.appendingPathComponent("comparison"))
        draft.poll?.choices[index].image?.upload = UploadedMedia(
          mediaID: "stale-ordinary", byteCount: prepared.byteCount,
          sha256: prepared.sha256, uploadedAt: Date(),
          category: kind == "wrongCategory" ? "tweet_image" : nil)
      }
    }
    draft = try await f.drafts.save(draft, owner: f.owner)
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    if kind == "missing" || kind == "corruptSecond" {
      let submitted = draft
      await #expect(throws: PublishFailure.self) {
        try await coordinator.publish(submitted, owner: f.owner)
      }
      let events = await flow.events
      #expect(!events.contains("INIT") && !events.contains("card") && !events.contains("ordinary"))
    } else {
      _ = try await coordinator.publish(draft, owner: f.owner)
      let events = await flow.events
      #expect(events.filter { $0 == "INIT" }.count == 2)
    }
  }

  @Test(arguments: [false, true])
  func uncertainCardOrPostSurvivesRestartWithoutRepeatingWrites(failPost: Bool) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    await flow.configure(card: !failPost, post: failPost)
    await flow.onCard {
      let journal = try await f.drafts.publication(for: f.draft.id, owner: f.owner)
      #expect(journal != nil && journal?.post == nil)
    }
    let coordinator = try f.coordinator(flow)
    let failure = try await #require(
      throws: PublishFailure.self, "Expected PublishFailure after dispatched card/post failure"
    ) {
      _ = try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(failure.dispatched)
    #expect(failure.stage == .publishing)
    let reopened = DraftStore(
      persistence: try await PersistenceActor.open(
        url: f.root.appendingPathComponent("drafts.store")))
    let batch = try await reopened.drafts(owner: f.owner)
    let saved = try #require(batch.drafts.first)
    #expect(saved.allAttachments.allSatisfy { $0.upload?.category == "card_image" })
    #expect(try await reopened.publication(for: saved.id, owner: f.owner) != nil)
    let previous = await flow.events
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(saved, owner: f.owner)
    }
    #expect(await flow.events == previous)
  }

  /// Guards F6: failing before either card or post transport dispatch (e.g. progress throwing on
  /// `publicationAttempt`) must report `dispatched == false` and release the publication claim so
  /// a later retry succeeds without hitting an uncertain barrier.
  @Test func preDispatchProgressFailureReleasesChoiceImagePollClaimAndAllowsRetry() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    struct ProgressAbort: Error {}

    let failure = try await #require(
      throws: PublishFailure.self,
      "Expected PublishFailure when progress throws before card creation"
    ) {
      _ = try await coordinator.publish(f.draft, owner: f.owner) { update in
        if update.publicationAttempt != nil {
          throw ProgressAbort()
        }
      }
    }
    #expect(!failure.dispatched)
    #expect(failure.stage == .preparing)

    let eventsAfterAbort = await flow.events
    #expect(!eventsAfterAbort.contains("card") && !eventsAfterAbort.contains("post"))
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)

    // Subsequent retry succeeds cleanly because the unsent claim was released.
    let saved = try #require((try await f.drafts.drafts(owner: f.owner)).drafts.first)
    let posted = try await coordinator.publish(saved, owner: f.owner)
    #expect(posted == PostIdentity(postID: "offline-image-poll"))
  }

  @Test func confirmedImagePublicationClearsDraftAndReclaimsUnreferencedCopies() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let files = try f.draft.allAttachments.map {
      try f.attachments.url(for: $0, owner: f.owner.id)
    }
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    #expect(
      try await coordinator.publish(f.draft, owner: f.owner)
        == PostIdentity(postID: "offline-image-poll"))
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
    for file in files {
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    #expect(
      await flow.events == [
        "post-preflight", "card-preflight", "INIT", "APPEND", "FINALIZE", "INIT", "APPEND",
        "FINALIZE", "card", "post",
      ])
  }

  private func uploaded(_ f: Fixture, ids: [String]) async throws -> Draft {
    var draft = f.draft
    for index in ids.indices {
      let attachment = try #require(draft.poll?.choices[index].image)
      let prepared = try ChoiceImageUploadPreparation.prepare(
        f.attachments.url(for: attachment, owner: f.owner.id), mediaType: attachment.contentType,
        directory: f.root.appendingPathComponent("prepared"))
      draft.poll?.choices[index].image?.upload = UploadedMedia(
        mediaID: ids[index], byteCount: prepared.byteCount, sha256: prepared.sha256,
        uploadedAt: Date(), category: ChoiceImageUploadPreparation.category)
    }
    return draft
  }

  @Test(arguments: ["", "SYNTHETIC has-space", String(repeating: "x", count: 257)])
  func malformedRecoveredMediaIDsStayEditableWithoutClaimingOrSendingACard(id: String)
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let draft = try await f.drafts.save(
      uploaded(f, ids: ["SYNTHETIC-first", id]), owner: f.owner)
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    await #expect(throws: PublishFailure(stage: .preparing, draft: draft, cause: .invalidInput)) {
      try await coordinator.publish(draft, owner: f.owner)
    }
    #expect(await flow.events == ["post-preflight", "card-preflight"])
    #expect(try await f.drafts.publication(for: draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [draft])
  }

  @Test func reorderedChoicesKeepTheirOwnUploadedImagesAfterColdRecovery() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var draft = try await uploaded(f, ids: ["SYNTHETIC-first", "SYNTHETIC-second"])
    draft.poll?.choices.swapAt(0, 1)
    let saved = try await f.drafts.save(draft, owner: f.owner)
    let recovered = DraftStore(
      persistence: try await PersistenceActor.open(
        url: f.root.appendingPathComponent("drafts.store")))
    let reopened = try #require(try await recovered.drafts(owner: f.owner).drafts.first)
    #expect(reopened == saved)
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow, drafts: recovered)
    _ = try await coordinator.publish(reopened, owner: f.owner)
    let input = try #require(await flow.cardInputs.first)
    #expect(input.labels == ["Second", "First"])
    #expect(input.choiceImageMediaIDs == ["SYNTHETIC-second", "SYNTHETIC-first"])
    #expect(await flow.events == ["post-preflight", "card-preflight", "card", "post"])
  }

  @Test(arguments: [false, true])
  func lateOwnerOrCancellationPreservesProgressAndStopsNextWrite(cancel: Bool) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    await flow.onFinalize {
      if cancel { throw CancellationError() }
      await f.drafts.synchronize(AccountRef(id: f.owner.id, sessionGeneration: 2))
    }
    let coordinator = try f.coordinator(flow)
    if cancel {
      await #expect(throws: CancellationError.self) {
        try await coordinator.publish(f.draft, owner: f.owner)
      }
    } else {
      await #expect(throws: PublishFailure.self) {
        try await coordinator.publish(f.draft, owner: f.owner)
      }
    }
    let events = await flow.events
    #expect(events.filter { $0 == "INIT" }.count == 1)
    #expect(!events.contains("card") && !events.contains("post"))
  }
  @Test func cancellationAfterSavingAnUploadKeepsTheDurableReceipt() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    let failure = try await #require(
      throws: PublishFailure.self, "Expected cancellation after durable progress"
    ) {
      _ = try await coordinator.publish(f.draft, owner: f.owner) { progress in
        if progress.stage == .uploading,
          progress.draft.allAttachments.contains(where: { $0.upload != nil })
        {
          throw CancellationError()
        }
      }
    }
    #expect(failure.stage == .uploading)
    #expect(failure.draft.allAttachments.filter { $0.upload != nil }.count == 1)
    let batch = try await f.drafts.drafts(owner: f.owner)
    #expect(batch.drafts == [failure.draft])
    let events = await flow.events
    #expect(events.filter { $0 == "INIT" }.count == 1)
    #expect(!events.contains("card") && !events.contains("post"))
  }

  #if DEBUG
    @Test func syntheticPublishedImagePollSurvivesRestartAndNormalizesOnlyForItsAccount()
      async throws
    {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let otherRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: otherRoot)
      }
      let owner = AccountRef(id: AccountID(userID: "synthetic-poll-owner"), sessionGeneration: 1)
      let input = PollCardInput(
        labels: ["By the water", "With a book"], durationMinutes: 1440,
        choiceImageMediaIDs: ["synthetic-media-blue", "synthetic-media-pink"])
      let card = try await SyntheticPollCardCreator().createCard(input, owner: owner)
      let publisher = SyntheticPostPublisher(writes: SyntheticWrites(directory: root))
      let identity = try await publisher.createChoiceImagePoll(
        text: "A quiet afternoon", card: card, owner: owner)
      let restarted = SyntheticWrites(directory: root)
      let query = QueryIdentity(account: owner.id, timeline: .post, owner: identity.postID)
      let page = try #require(restarted.choiceImagePage(for: query))
      let batch = try await page.shape.normalize(
        page.payload, profile: SyntheticTimelines.profile,
        context: NormalizationContext(
          query: query, direction: .refresh, responseRevision: "restarted"))
      #expect(batch.entities.posts.count == 1)
      guard case .value(let normalizedCard) = batch.entities.posts.first?.card else {
        Issue.record("Published synthetic card must survive the actual detail normalizer")
        return
      }
      let poll = try #require(normalizedCard.poll)
      #expect(poll.isChoiceImagePoll && poll.choices.count == 2)
      #expect(poll.choices.map(\.label) == input.labels)
      #expect(poll.choices.allSatisfy { $0.image != nil })
      let other = QueryIdentity(
        account: AccountID(userID: "synthetic-poll-other"), timeline: .post, owner: identity.postID
      )
      #expect(restarted.choiceImagePage(for: other) == nil)
      #expect(SyntheticWrites(directory: otherRoot).choiceImagePage(for: query) == nil)
    }

    /// Guards R6: SyntheticPollCardCreator must not invoke `onDispatched` if cancelled before
    /// its simulated send delay completes.
    @Test func syntheticPollCardCreatorCancelledBeforeDelayDoesNotMarkDispatched() async throws {
      let owner = AccountRef(id: AccountID(userID: "synthetic-poll-cancel"), sessionGeneration: 1)
      let input = PollCardInput(
        labels: ["One", "Two"], durationMinutes: 60,
        choiceImageMediaIDs: ["m1", "m2"])
      let claim = PublicationClaim()
      let task = Task {
        try await SyntheticPollCardCreator().createCard(
          input, owner: owner, onDispatched: { claim.dispatched() })
      }
      task.cancel()
      await #expect(throws: CancellationError.self) {
        _ = try await task.value
      }
      #expect(!claim.wasDispatched)
    }
  #endif

  /// Guards R6: once card creation returns a confirmed unpublished card, a pre-post failure
  /// (such as the draft text changing before `CreateTweet` dispatches) must release the
  /// publication claim, report `dispatched == false`, and persist the confirmed card URI so
  /// retrying (even after cold reopening `DraftStore`) reuses that card with exactly 1 card
  /// creation and 1 post creation.
  @Test func confirmedCardFollowedByPrePostDraftEditReleasesClaimAndAllowsRetry() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ChoiceImageFlow()
    let coordinator = try f.coordinator(flow)
    await flow.onCard {
      var edited = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
      edited.text = "Edited after card confirmation"
      _ = try await f.drafts.save(edited, owner: f.owner)
    }
    let failure = try await #require(
      throws: PublishFailure.self,
      "Expected PublishFailure when draft changed after confirmed card creation"
    ) {
      _ = try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(!failure.dispatched)
    #expect(failure.stage == .preparing)
    let events = await flow.events
    #expect(events.filter { $0 == "card" }.count == 1)
    #expect(!events.contains("post"))
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.preparedPollCard(for: f.draft.id, owner: f.owner) != nil)

    // Cold reopen DraftStore and retry the text-edited draft: must reuse the persisted card URI
    // without calling `createCard` a second time (1 card total, 1 post total).
    await flow.onCard {}
    let reopenedDrafts = DraftStore(
      persistence: try await PersistenceActor.open(
        url: f.root.appendingPathComponent("drafts.store")))
    await reopenedDrafts.synchronize(f.owner)
    let reopenedCoordinator = try f.coordinator(flow, drafts: reopenedDrafts)
    let editedDraft = try #require(try await reopenedDrafts.drafts(owner: f.owner).drafts.first)
    let posted = try await reopenedCoordinator.publish(editedDraft, owner: f.owner)
    #expect(posted == PostIdentity(postID: "offline-image-poll"))
    let finalEvents = await flow.events
    #expect(finalEvents.filter { $0 == "card" }.count == 1)
    #expect(finalEvents.filter { $0 == "post" }.count == 1)
  }

  /// Guards R6 P2: cancelling right as `createCard` confirms MUST still persist the reusable
  /// prepared card URI, release the publication claim without dispatching `CreateTweet`, and
  /// reuse that card on retry (1 card total, 1 post total). Removing the poll while `createCard`
  /// is in flight MUST NOT attach an orphaned prepared poll card to the plain-text draft.
  @Test func confirmTimeCancellationPreservesReusableCardAndPollRemovalRejectsOrphanedCard()
    async throws
  {
    // 1. Confirm-time cancellation persists reusable card & releases claim cleanly.
    do {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      let flow = ChoiceImageFlow()
      let coordinator = try f.coordinator(flow)
      let taskBox = Mutex<Task<PostIdentity, any Error>?>(nil)
      await flow.onCard {
        taskBox.withLock { $0?.cancel() }
      }
      let task = Task<PostIdentity, any Error> {
        try await coordinator.publish(f.draft, owner: f.owner)
      }
      taskBox.withLock { $0 = task }
      do {
        _ = try await task.value
        Issue.record("Expected cancellation after card confirmation")
      } catch let failure as PublishFailure {
        #expect(!failure.dispatched)
      } catch is CancellationError {
        // Acceptable cancellation propagation when CreateTweet was never dispatched.
      }
      let events = await flow.events
      #expect(events.filter { $0 == "card" }.count == 1)
      #expect(!events.contains("post"))
      #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
      #expect(try await f.drafts.preparedPollCard(for: f.draft.id, owner: f.owner) != nil)

      // Retry reuses the persisted card URI (1 card total, 1 post total).
      await flow.onCard {}
      let current = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
      let posted = try await coordinator.publish(current, owner: f.owner)
      #expect(posted == PostIdentity(postID: "offline-image-poll"))
      let finalEvents = await flow.events
      #expect(finalEvents.filter { $0 == "card" }.count == 1)
      #expect(finalEvents.filter { $0 == "post" }.count == 1)
    }

    // 2. Removing the poll while createCard is in flight must never persist an orphaned card.
    do {
      let f = try await setup()
      defer { try? FileManager.default.removeItem(at: f.root) }
      let flow = ChoiceImageFlow()
      let coordinator = try f.coordinator(flow)
      await flow.onCard {
        var edited = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
        edited.poll = nil
        _ = try await f.drafts.save(edited, owner: f.owner)
      }
      let failure = try await #require(
        throws: PublishFailure.self,
        "Expected PublishFailure when poll was removed during card creation"
      ) {
        _ = try await coordinator.publish(f.draft, owner: f.owner)
      }
      #expect(!failure.dispatched)
      #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
      #expect(try await f.drafts.preparedPollCard(for: f.draft.id, owner: f.owner) == nil)
    }
  }

}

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

private actor ThreadTestFlow: PostCreating, ThreadPostVerifying,
  MediaUploadCommands, PhotoMetadataWriting
{
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .threadItem] }
  private(set) var attempts: [(String, DraftTarget)] = []
  private(set) var ordinaryCreates = 0
  private(set) var reads: [String] = []
  private(set) var uploadEvents: [String] = []
  private(set) var postedMedia: [[String]] = []
  private var uploads = 0
  private var details: [String: JSONValue] = [:]
  private var failCreateAt: Int?
  private var cancelCreateAt: Int?
  private var failedReads: Set<String> = []
  private var wrongField: String?
  private var pauseDetail = false
  private var pausedDetail: CheckedContinuation<Void, Never>?
  private let detailRequests = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
  func loseResponse(at index: Int?) { failCreateAt = index }
  func cancelAfterDispatch(at index: Int?) { cancelCreateAt = index }
  func failReads(for ids: Set<String>) { failedReads = ids }
  func replaceField(_ key: String?) { wrongField = key }
  func pauseNextDetail() { pauseDetail = true }
  func waitForPausedDetail() async { for await _ in detailRequests.stream { return } }
  func resumeDetail() {
    pausedDetail?.resume()
    pausedDetail = nil
  }

  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    uploads += 1
    uploadEvents.append("upload")
    return "synthetic-media-thread-\(uploads)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState { .succeeded }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) {
    uploadEvents.append("alt:\(mediaID):\(text)")
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard:
      ordinaryCreates += 1
      throw PublishingError.unavailable
    case .threadItem(let text, let target, let mediaIDs, _):
      try await beforeSend()
      let post = try createItem(
        text: text, target: target, mediaIDs: mediaIDs, owner: owner, onDispatched: onDispatched)
      // A paused create holds the part between its dispatch and its answer.
      if pauseDetail {
        pauseDetail = false
        await withCheckedContinuation { continuation in
          pausedDetail = continuation
          detailRequests.continuation.yield(())
        }
      }
      return post
    default:
      throw PublishingError.unavailable
    }
  }
  /// A lost response follows a real hand-off, so the stub must report it like the live sender.
  private func createItem(
    text: String, target: DraftTarget, mediaIDs: [String], owner: AccountRef,
    onDispatched: (@Sendable () -> Void)?
  ) throws -> PostIdentity {
    attempts.append((text, target))
    postedMedia.append(mediaIDs)
    let id = "synthetic-thread-\(attempts.count)"
    let parent: String?
    switch target {
    case .newPost: parent = nil
    case .reply(let post): parent = post.postID
    default: throw PublishingError.unavailable
    }
    let root =
      parent.flatMap { details[$0]?.at(["legacy", "conversation_id_str"])?.stringValue } ?? id
    var legacy: [String: JSONValue] = [
      "id_str": .string(id), "user_id_str": .string(owner.id.userID),
      "conversation_id_str": .string(root), "full_text": .string(text),
      "is_quote_status": .bool(false),
      "entities": .object(["urls": .array([]), "media": .array([])]),
      "extended_entities": .object([
        "media": .array(mediaIDs.map { .object(["id_str": .string($0)]) })
      ]),
    ]
    if let parent {
      legacy["in_reply_to_status_id_str"] = .string(parent)
      legacy["in_reply_to_user_id_str"] = .string(owner.id.userID)
    }
    details[id] = .object([
      "__typename": .string("Tweet"), "rest_id": .string(id),
      "legacy": .object(legacy),
      "core": .object([
        "user_results": .object([
          "result": .object(["rest_id": .string(owner.id.userID)])
        ])
      ]),
    ])
    onDispatched?()
    if cancelCreateAt == attempts.count { unsafe withUnsafeCurrentTask { unsafe $0?.cancel() } }
    if failCreateAt == attempts.count { throw URLError(.timedOut) }
    return PostIdentity(postID: id)
  }
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    reads.append(post.postID)
    if pauseDetail {
      pauseDetail = false
      await withCheckedContinuation { continuation in
        pausedDetail = continuation
        detailRequests.continuation.yield(())
      }
    }
    guard !failedReads.contains(post.postID), var tweet = details[post.postID]?.objectValue else {
      throw ThreadDetailError.unconfirmed
    }
    if let wrongField, var legacy = tweet["legacy"]?.objectValue {
      switch wrongField {
      case "quote":
        legacy["is_quote_status"] = .bool(true)
        legacy["quoted_status_id_str"] = .string("synthetic-other-target")
      case "unknown-quote": legacy.removeValue(forKey: "is_quote_status")
      case "media":
        legacy["extended_entities"] = .object([
          "media": .array([.object(["id_str": .string("synthetic-other-media")])])
        ])
      default: legacy[wrongField] = .string("synthetic-other")
      }
      tweet["legacy"] = .object(legacy)
    }
    return try ThreadPostDetail.decode(
      .object([
        "threaded_conversation_with_injections_v2":
          .object([
            "instructions": .array([
              .object([
                "type": .string("TimelineAddEntries"),
                "entries": .array([
                  .object([
                    "content": .object([
                      "itemContent": .object([
                        "tweet_results": .object(["result": .object(tweet)])
                      ])
                    ])
                  ])
                ]),
              ])
            ])
          ])
      ]),
      timelinePath: ["threaded_conversation_with_injections_v2"], post: post)
  }
}

@MainActor struct ThreadPublishingTests {
  private struct Fixture {
    let database: PersistenceActor
    let owner: AccountRef
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let root: URL
    func coordinator(
      _ flow: ThreadTestFlow, publisher: (any PostCreating)? = nil
    ) throws -> ThreadPublishCoordinator {
      let publisher = PublishCoordinator(
        drafts: drafts, attachments: AttachmentStore(root: root),
        uploader: MediaUploader(
          commands: flow, policy: try ProcessingWaitPolicy(),
          scratch: root.appendingPathComponent("segments")),
        publisher: publisher
          ?? PublishingPostDecorator(base: flow, capabilities: [.standard, .threadItem]),
        category: { _, _ in "tweet_image" }, metadata: flow, threadDrafts: threads)
      return ThreadPublishCoordinator(
        threads: threads, drafts: drafts, publishing: publisher, verifier: flow)
    }
    func group() -> ThreadDraft {
      ThreadDraft(
        owner: owner.id,
        items: ["First", "Second", "第三条"].map {
          Draft(owner: owner.id, target: .newPost, text: $0)
        })
    }
  }
  private func setup() async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "offline-thread"), sessionGeneration: 1)
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return Fixture(
      database: database, owner: owner, drafts: DraftStore(persistence: database),
      threads: ThreadDraftStore(persistence: database),
      root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
  }
  private func finished(
    _ coordinator: ThreadPublishCoordinator, group: ThreadDraft, owner: AccountRef
  )
    async throws -> ThreadPublishSnapshot
  {
    _ = try await coordinator.start(group, owner: owner)
    for await values in await coordinator.updates(owner: owner) {
      if let snapshot = values.first(where: { $0.id == group.id }), !snapshot.phase.isRunning {
        return snapshot
      }
    }
    throw ThreadDraftError.invalid
  }

  @Test func unregisteredThreadCapabilityStopsTheGroupWithoutOrdinaryFallback() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = ThreadTestFlow()
    let saved = try await f.threads.save(f.group(), owner: f.owner)
    let coordinator = try f.coordinator(
      flow, publisher: PublishingPostDecorator(base: flow, capabilities: [.standard]))
    let result = try await finished(coordinator, group: saved, owner: f.owner)
    #expect(result.phase == .failed(.preparing) && result.group.confirmed.isEmpty)
    #expect(await flow.attempts.isEmpty)
    #expect(await flow.reads.isEmpty)
    #expect(await flow.ordinaryCreates == 0)
    #expect(try await f.drafts.publication(for: saved.items[0].id, owner: f.owner) == nil)
  }

  @Test func creationOptionsOnALaterPartBlockTheWholeGroupBeforeAnyWrite() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let options = DraftPostOptions(reply: .network, madeWithAI: true, paidPartnership: true)
    let root = Draft(owner: f.owner.id, target: .newPost, text: "Synthetic root")
    let later = Draft(
      owner: f.owner.id, target: .newPost, text: "Synthetic later", options: options)
    let blocked = ThreadDraft(owner: f.owner.id, items: [root, later])
    #expect(ThreadPublishCoordinator.unsupportedItem(in: blocked) == later.id)
    #expect(
      ThreadPublishCoordinator.unsupportedItem(
        in: ThreadDraft(
          owner: f.owner.id,
          items: [
            Draft(owner: f.owner.id, target: .newPost, text: "Synthetic root", options: options),
            Draft(owner: f.owner.id, target: .newPost, text: "Synthetic later"),
          ])) == nil)
    let saved = try await f.threads.save(blocked, owner: f.owner)
    let flow = ThreadTestFlow()
    let coordinator = try f.coordinator(flow)
    await #expect(throws: (any Error).self) {
      _ = try await self.finished(coordinator, group: saved, owner: f.owner)
    }
    #expect(await flow.attempts.isEmpty)
    #expect(await flow.reads.isEmpty)
    #expect(try await f.drafts.publication(for: saved.items[0].id, owner: f.owner) == nil)
  }

  @Test func serialOrdinaryCreatesUseDurableParentsAndReopeningDoesNotWrite() async throws {
    let fixture = try await setup()
    let flow = ThreadTestFlow()
    let coordinator = try fixture.coordinator(flow)
    let saved = try await fixture.threads.save(fixture.group(), owner: fixture.owner)
    let result = try await finished(coordinator, group: saved, owner: fixture.owner)
    #expect(result.phase == .completed && result.group.confirmed.count == 3)
    let calls = await flow.attempts
    #expect(calls.map(\.0) == ["First", "Second", "第三条"])
    #expect(
      calls.map(\.1) == [
        .newPost, .reply(PostIdentity(postID: "synthetic-thread-1")),
        .reply(PostIdentity(postID: "synthetic-thread-2")),
      ])
    #expect(await flow.ordinaryCreates == 0)
    // Each part chains from the post its create returned; no detail is read.
    #expect(await flow.reads.isEmpty)
    #expect(try await fixture.drafts.drafts(owner: fixture.owner).threads == [result.group])
    let recreated = try fixture.coordinator(flow)
    let restored = try await recreated.restore(result.group, owner: fixture.owner)
    #expect(restored.phase == .completed)
    _ = try await recreated.start(restored.group, owner: fixture.owner)
    #expect(await flow.attempts.count == 3)
    #expect(await flow.reads.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  func publicStopFinishesTheCurrentConfirmationAndResumeCreatesOnlyTheSuffix() async throws {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = ThreadTestFlow()
    await flow.pauseNextDetail()
    let coordinator = try fixture.coordinator(flow)
    let saved = try await fixture.threads.save(fixture.group(), owner: fixture.owner)
    let running = Task { try await finished(coordinator, group: saved, owner: fixture.owner) }
    await flow.waitForPausedDetail()
    await coordinator.stop(saved.id, owner: fixture.owner)
    await flow.resumeDetail()
    let stopped = try await running.value
    #expect(stopped.phase == .stopped)
    #expect(stopped.group.confirmed.count == 1)
    #expect(await flow.attempts.count == 1)
    let recreated = try fixture.coordinator(flow)
    let restored = try await recreated.restore(saved, owner: fixture.owner)
    #expect(restored.group == stopped.group)
    let resumed = try await finished(recreated, group: restored.group, owner: fixture.owner)
    #expect(resumed.phase == .completed)
    #expect(await flow.attempts.count == 3)
    #expect(resumed.group.confirmed.first == stopped.group.confirmed.first)
  }

  @Test(arguments: [false, true])
  func cancellationAfterDispatchPublishesTheSameDurableOutcomeAsColdRestore(lost: Bool)
    async throws
  {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = ThreadTestFlow()
    await flow.cancelAfterDispatch(at: 2)
    if lost { await flow.loseResponse(at: 2) }
    let coordinator = try fixture.coordinator(flow)
    let saved = try await fixture.threads.save(fixture.group(), owner: fixture.owner)
    let result = try await finished(coordinator, group: saved, owner: fixture.owner)
    let persisted = try await fixture.threads.read(saved.id, owner: fixture.owner)
    let receipt = try #require(
      try await fixture.drafts.publication(for: saved.items[1].id, owner: fixture.owner))
    let expected =
      receipt.post.map { ThreadPublishPhase.needsVerification($0) }
      ?? .uncertain(receipt.attempt)
    #expect(result.phase == expected)
    #expect(result.group == persisted)
    #expect(persisted.confirmed.count == 1)
    #expect(await flow.attempts.count == 2)
    let recreated = try fixture.coordinator(flow)
    let restored = try await recreated.restore(saved, owner: fixture.owner)
    #expect(restored.phase == expected)
    #expect(restored.group == persisted)
    await flow.cancelAfterDispatch(at: nil)
    await flow.loseResponse(at: nil)
    let resumed = try await finished(recreated, group: restored.group, owner: fixture.owner)
    #expect(await flow.attempts.count == (lost ? 2 : 3))
    #expect(resumed.phase == (lost ? expected : .completed))
  }

  @Test func secondResponseLostStopsThirdAndExplicitCandidateRecoveryNeverResendsPrefix()
    async throws
  {
    let fixture = try await setup()
    let flow = ThreadTestFlow()
    await flow.loseResponse(at: 2)
    let coordinator = try fixture.coordinator(flow)
    let saved = try await fixture.threads.save(fixture.group(), owner: fixture.owner)
    let partial = try await finished(coordinator, group: saved, owner: fixture.owner)
    guard case .uncertain(let attempt) = partial.phase else {
      Issue.record("Expected uncertain")
      return
    }
    #expect(partial.group.confirmed.count == 1)
    #expect(await flow.attempts.count == 2)
    let recreated = try fixture.coordinator(flow)
    let restored = try await recreated.restore(partial.group, owner: fixture.owner)
    #expect(restored.phase == .uncertain(attempt))
    _ = try await finished(recreated, group: restored.group, owner: fixture.owner)
    #expect(await flow.attempts.count == 2)
    let recovered = try await recreated.recover(
      restored.group,
      candidate: PostIdentity(postID: "synthetic-thread-2"), attempt: attempt, owner: fixture.owner)
    #expect(recovered.group.confirmed.count == 2)
    let final = try await finished(recreated, group: recovered.group, owner: fixture.owner)
    #expect(final.phase == .completed)
    #expect(await flow.attempts.count == 3)
    #expect(
      final.group.confirmed.map(\.post.postID) == [
        "synthetic-thread-1", "synthetic-thread-2", "synthetic-thread-3",
      ])
  }

  @Test func freshConfirmationUsesTheUploadedChildBeforeAdvancingItsPrefix() async throws {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    let source = fixture.root.appendingPathComponent("source.png")
    try SyntheticPhotoFixture.write(to: source)
    let attachments = AttachmentStore(root: fixture.root)
    let photo = try attachments.importFile(
      from: source, owner: fixture.owner.id, contentType: "image/png")
    var input = fixture.group()
    input.items[0].attachments = [photo]
    let saved = try await fixture.threads.save(input, owner: fixture.owner)
    let flow = ThreadTestFlow()
    let final = try await finished(
      try fixture.coordinator(flow), group: saved, owner: fixture.owner)
    #expect(final.phase == .completed && final.group.confirmed.count == 3)
    #expect(final.group.items[0].attachments.first?.upload?.mediaID == "synthetic-media-thread-1")
    #expect(await flow.postedMedia == [["synthetic-media-thread-1"], [], []])
    #expect(await flow.uploadEvents == ["upload"])
  }

  @Test func missingSecondAttachmentStopsBeforeCreateAndAllowsSuffixEditingAndResuming()
    async throws
  {
    let fixture = try await setup()
    let flow = ThreadTestFlow()
    var input = fixture.group()
    input.items[1].attachments = [
      DraftAttachment(relativePath: "missing.png", contentType: "image/png", byteCount: 12)
    ]
    let saved = try await fixture.threads.save(input, owner: fixture.owner)
    let coordinator = try fixture.coordinator(flow)
    let partial = try await finished(coordinator, group: saved, owner: fixture.owner)
    #expect(partial.phase == .failed(.preparing))
    #expect(partial.group.confirmed.count == 1)
    #expect(await flow.attempts.count == 1)
    #expect(try await coordinator.restore(partial.group, owner: fixture.owner) == partial)
    #expect(await flow.attempts.count == 1)
    var edited = partial.group
    edited.items[1].attachments = []
    edited.items[1].text = "Edited unsent second"
    edited = try await fixture.threads.save(edited, owner: fixture.owner)
    let final = try await finished(
      try fixture.coordinator(flow), group: edited, owner: fixture.owner)
    #expect(final.phase == .completed)
    #expect(await flow.attempts.map(\.0) == ["First", "Edited unsent second", "第三条"])
  }

  @Test func invalidLaterTextPreventsAllWritesAndUnknownCandidateCannotRecoverRootAsSecond()
    async throws
  {
    let fixture = try await setup()
    let flow = ThreadTestFlow()
    var input = fixture.group()
    input.items[2].text = String(repeating: "x", count: 281)
    let invalid = try await fixture.threads.save(input, owner: fixture.owner)
    await #expect(throws: ThreadDraftError.invalid) {
      try await fixture.coordinator(flow).start(invalid, owner: fixture.owner)
    }
    #expect(await flow.attempts.isEmpty)
    input = invalid
    input.items[2].text = "Last"
    let saved = try await fixture.threads.save(input, owner: fixture.owner)
    await flow.loseResponse(at: 2)
    let coordinator = try fixture.coordinator(flow)
    let partial = try await finished(coordinator, group: saved, owner: fixture.owner)
    guard case .uncertain(let attempt) = partial.phase else {
      Issue.record("Expected uncertain")
      return
    }
    await #expect(throws: ThreadDetailError.unconfirmed) {
      try await coordinator.recover(
        partial.group, candidate: PostIdentity(postID: "synthetic-thread-1"),
        attempt: attempt, owner: fixture.owner)
    }
    #expect(try await fixture.threads.read(saved.id, owner: fixture.owner).confirmed.count == 1)
    #expect(await flow.attempts.count == 2)
  }

  @Test func unknownPhotoPartRetainsItsUploadsDescriptionsAndFilesForExplicitRecovery()
    async throws
  {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    let source = fixture.root.appendingPathComponent("source.png")
    try SyntheticPhotoFixture.write(to: source)
    let bytes = try Data(contentsOf: source)
    let attachments = AttachmentStore(root: fixture.root)
    var photo = try attachments.importFile(
      from: source, owner: fixture.owner.id, contentType: "image/png")
    photo.altText = "A bridge."
    var input = fixture.group()
    input.items[1].attachments = [photo]
    let saved = try await fixture.threads.save(input, owner: fixture.owner)
    let flow = ThreadTestFlow()
    await flow.loseResponse(at: 2)
    let partial = try await finished(
      try fixture.coordinator(flow), group: saved, owner: fixture.owner)
    guard case .uncertain(let attempt) = partial.phase else {
      Issue.record("Expected uncertain photo part")
      return
    }
    #expect(partial.group.confirmed.count == 1)
    #expect(await flow.attempts.count == 2)
    let uploaded = try #require(partial.group.items[1].attachments.first?.upload)
    #expect(uploaded.mediaID == "synthetic-media-thread-1")
    #expect(uploaded.altText == .confirmed("A bridge."))
    #expect(try Data(contentsOf: attachments.url(for: photo, owner: fixture.owner.id)) == bytes)
    #expect(try Data(contentsOf: source) == bytes)
    let recreated = try fixture.coordinator(flow)
    let restored = try await recreated.restore(partial.group, owner: fixture.owner)
    let recovered = try await recreated.recover(
      restored.group, candidate: PostIdentity(postID: "synthetic-thread-2"),
      attempt: attempt, owner: fixture.owner)
    let final = try await finished(recreated, group: recovered.group, owner: fixture.owner)
    #expect(final.phase == .completed && final.group.confirmed.count == 3)
    #expect(await flow.postedMedia == [[], ["synthetic-media-thread-1"], []])
    #expect(await flow.uploadEvents == ["upload", "alt:synthetic-media-thread-1:A bridge."])
    #expect(final.group.items[1].attachments.first?.id == photo.id)
    #expect(final.group.items[1].attachments.first?.upload == uploaded)
    #expect(try await fixture.drafts.drafts(owner: fixture.owner).drafts.isEmpty)
  }
}

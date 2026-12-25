import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private func installOfflineLogin(_ owner: AccountRef, in database: PersistenceActor) async throws {
  let login = UUID()
  try await database.beginLogin(account: owner.id, contextID: login)
  try await database.installLogin(
    AccountMetadata(
      registration: AccountRegistration(id: owner.id, loginContextID: login),
      credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
      vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
  try await database.commitLogin(contextID: login)
  try await database.finishLoginCleanup(contextID: login)
}

private actor PublicationPause {
  private var waiting: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  func pause() async {
    await withCheckedContinuation { continuation in
      waiting = continuation
      for arrival in arrivals { arrival.resume() }
      arrivals.removeAll()
    }
  }
  func entered() async {
    if waiting == nil { await withCheckedContinuation { arrivals.append($0) } }
  }
  func release() {
    waiting?.resume()
    waiting = nil
  }
}

private actor PublicationHost: BackgroundExecutionHost {
  let refuses: Bool
  private var expirations: [@Sendable () -> Void] = []
  private(set) var ended = 0
  init(refuses: Bool = false) { self.refuses = refuses }
  func begin(named name: String, expired: @escaping @Sendable () -> Void)
    -> (any BackgroundAssertion)?
  {
    expirations.append(expired)
    return refuses ? nil : PublicationAssertion(host: self)
  }
  func expire() { expirations.last?() }
  func end() { ended += 1 }
}

private struct PublicationAssertion: BackgroundAssertion {
  let host: PublicationHost
  func end() async { await host.end() }
}

private actor PublicationFlow: MediaUploadCommands, PostCreating, PhotoMetadataWriting {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  enum Stop: Sendable {
    case append(Int)
    case metadata, create, none
  }
  let pause: PublicationPause
  let stop: Stop
  private var rejects = false
  private var createHook: (@Sendable () async throws -> Void)?
  private(set) var initialized = 0
  private(set) var appended = 0
  private(set) var created = 0
  init(stop: Stop = .append(1), pause: PublicationPause) {
    self.stop = stop
    self.pause = pause
  }
  func rejectCreate(_ value: Bool) { rejects = value }
  func onCreate(_ work: @escaping @Sendable () async throws -> Void) { createHook = work }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    -> String
  {
    initialized += 1
    return "synthetic-media-\(initialized)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) async {
    appended += 1
    if case .append(let number) = stop, appended == number { await pause.pause() }
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) throws -> ProcessingState {
    throw URLError(.unsupportedURL)
  }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) async {
    if case .metadata = stop { await pause.pause() }
  }
  /// The write is reported as dispatched before its outcome is decided.
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard = request else { throw PublishingError.unavailable }
    try await beforeSend()
    created += 1
    if case .create = stop { await pause.pause() }
    try await createHook?()
    onDispatched()
    if rejects { throw URLError(.timedOut) }
    return PostIdentity(postID: "synthetic-confirmed-post")
  }
}

@MainActor struct PublishTaskIntegrationTests {
  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let attachments: AttachmentStore
    let draft: Draft
    let root: URL
    func coordinator(_ flow: PublicationFlow, host: PublicationHost) throws -> PublishCoordinator {
      PublishCoordinator(
        drafts: drafts, attachments: attachments,
        uploader: MediaUploader(
          commands: flow, policy: try ProcessingWaitPolicy(),
          scratch: root.appendingPathComponent("segments")),
        publisher: flow, category: { _, _ in "tweet_image" },
        photoPreparationDirectory: root.appendingPathComponent("prepared"), metadata: flow,
        mediaTasks: MediaTaskCenter(host: host))
    }
  }

  private func setup(count: Int = 1, description: String? = nil) async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "synthetic-publication"), sessionGeneration: 1)
    try await installOfflineLogin(owner, in: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let attachments = AttachmentStore(root: root)
    var photos: [DraftAttachment] = []
    for index in 0..<count {
      let source = root.appendingPathComponent("picked-\(index).png")
      try SyntheticPhotoFixture.write(to: source, seed: index + 1)
      var photo = try attachments.importFile(
        from: source, owner: owner.id, contentType: "image/png")
      photo.altText = description
      photos.append(photo)
    }
    let drafts = DraftStore(persistence: database)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Synthetic local post", attachments: photos),
      owner: owner)
    return Fixture(owner: owner, drafts: drafts, attachments: attachments, draft: draft, root: root)
  }

  private func final(_ coordinator: PublishCoordinator, _ fixture: Fixture) async throws
    -> PublishTaskSnapshot
  {
    for await values in await coordinator.updates(owner: fixture.owner) {
      if let value = values.first(where: { $0.id == fixture.draft.id }), !value.phase.isRunning {
        return value
      }
    }
    throw CancellationError()
  }

  @Test(.timeLimit(.minutes(1)))
  func closingObservationAndReopeningDoesNotCancelOrDuplicateTheJob() async throws {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(pause: pause)
    let host = PublicationHost()
    let coordinator = try fixture.coordinator(flow, host: host)
    let started = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    let observation = Task {
      for await _ in await coordinator.updates(owner: fixture.owner) {
        if Task.isCancelled { return }
      }
    }
    observation.cancel()
    await observation.value
    let reopened = try await coordinator.start(fixture.draft, owner: fixture.owner)
    #expect(reopened.attempt == started.attempt)
    #expect(reopened.phase.isRunning)
    #expect(await flow.initialized == 1)
    await pause.release()
    let finished = try await final(coordinator, fixture)
    #expect(finished.phase == .completed(PostIdentity(postID: "synthetic-confirmed-post")))
    #expect(await flow.created == 1)
    #expect(await host.ended == 1)
    let repeated = try await coordinator.start(fixture.draft, owner: fixture.owner)
    #expect(repeated.phase == finished.phase)
    await coordinator.dismissCompletedActivity(owner: fixture.owner)
    #expect(await coordinator.tasks(owner: fixture.owner).isEmpty)
    #expect(await coordinator.task(fixture.draft.id, owner: fixture.owner)?.phase == finished.phase)
    #expect(
      try await coordinator.start(fixture.draft, owner: fixture.owner).phase == finished.phase)
    #expect(await flow.created == 1)
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func stoppingBeforeCreateKeepsDraftAndNeverPosts(duringMetadata: Bool) async throws {
    let fixture = try await setup(description: duringMetadata ? "Synthetic photo" : nil)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(stop: duringMetadata ? .metadata : .append(1), pause: pause)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    await coordinator.dismissCompletedActivity(owner: fixture.owner)
    #expect(await coordinator.tasks(owner: fixture.owner).count == 1)
    #expect(await coordinator.cancel(fixture.draft.id, owner: fixture.owner))
    #expect(await coordinator.task(fixture.draft.id, owner: fixture.owner)?.stopping == true)
    await pause.release()
    #expect(try await final(coordinator, fixture).phase == .cancelled)
    #expect(await flow.created == 0)
    #expect(try await fixture.drafts.drafts(owner: fixture.owner).drafts.count == 1)
    #expect(
      try await fixture.drafts.publication(for: fixture.draft.id, owner: fixture.owner) == nil)
  }

  @Test(.timeLimit(.minutes(1))) func assertionExpiryNeverCreatesAndAllowsAnExplicitNewAttempt()
    async throws
  {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(pause: pause)
    let host = PublicationHost()
    let coordinator = try fixture.coordinator(flow, host: host)
    let first = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    await host.expire()
    await pause.release()
    #expect(try await final(coordinator, fixture).phase == .interrupted(.backgroundExpired))
    #expect(await flow.created == 0)
    let saved = try #require(try await fixture.drafts.drafts(owner: fixture.owner).drafts.first)
    let retry = try await coordinator.start(saved, owner: fixture.owner)
    #expect(retry.attempt != first.attempt)
    #expect(
      try await final(coordinator, fixture).phase
        == .completed(PostIdentity(postID: "synthetic-confirmed-post")))
    #expect(await flow.created == 1)
  }

  /// Background time is best effort: a refused assertion still publishes in the foreground.
  @Test(.timeLimit(.minutes(1))) func refusedAssertionStillPublishes() async throws {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = PublicationFlow(stop: .none, pause: PublicationPause())
    let coordinator = try fixture.coordinator(flow, host: PublicationHost(refuses: true))
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    #expect(
      try await final(coordinator, fixture).phase
        == .completed(PostIdentity(postID: "synthetic-confirmed-post")))
    #expect(await flow.created == 1)
  }

  @Test(.timeLimit(.minutes(1))) func accountSnapshotsAndCancelAreBoundToTheCapturedSession()
    async throws
  {
    let fixture = try await setup()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(pause: pause)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    let other = AccountRef(id: AccountID(userID: "synthetic-other"), sessionGeneration: 1)
    let newer = AccountRef(id: fixture.owner.id, sessionGeneration: 2)
    for owner in [other, newer] {
      #expect(await coordinator.tasks(owner: owner).isEmpty)
      #expect(await coordinator.task(fixture.draft.id, owner: owner) == nil)
      #expect(await !coordinator.cancel(fixture.draft.id, owner: owner))
    }
    await coordinator.cancelSuperseded(keeping: [newer])
    await pause.release()
    #expect(try await final(coordinator, fixture).phase == .cancelled)
    #expect(await flow.created == 0)
  }

  @Test(.timeLimit(.minutes(1))) func aggregateProgressCarriesConfirmedEarlierAttachments()
    async throws
  {
    let fixture = try await setup(count: 2)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(stop: .append(2), pause: pause)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    let progress = try #require(await coordinator.task(fixture.draft.id, owner: fixture.owner))
    #expect(progress.totalAttachments == 2 && progress.completedAttachments == 1)
    #expect(try #require(progress.attachmentFraction) >= 0.5)
    let kept = try #require(try await fixture.drafts.drafts(owner: fixture.owner).drafts.first)
    #expect(kept.attachments[0].upload != nil)
    await pause.release()
    let completed = try await final(coordinator, fixture)
    #expect(completed.completedAttachments == 2 && completed.attachmentFraction == 1)
    // The editor may still hold a checkpoint this upload produced. Its older revision is not
    // a user edit and must not turn a confirmed completion into "an earlier version posted".
    #expect(try await coordinator.restore(kept, owner: fixture.owner)?.phase == completed.phase)
    #expect(await flow.created == 1)
  }

  @Test(.timeLimit(.minutes(1))) func createBoundaryCannotBeCancelledOrBlindlyResubmitted()
    async throws
  {
    let fixture = try await setup(count: 0)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let pause = PublicationPause()
    let flow = PublicationFlow(stop: .create, pause: pause)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    await pause.entered()
    #expect(await coordinator.task(fixture.draft.id, owner: fixture.owner)?.phase == .publishing)
    #expect(await !coordinator.cancel(fixture.draft.id, owner: fixture.owner))
    let pending = try #require(
      try await fixture.drafts.publication(for: fixture.draft.id, owner: fixture.owner))
    #expect(pending.post == nil)
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    #expect(await flow.created == 1)
    await pause.release()
    #expect(
      try await final(coordinator, fixture).phase
        == .completed(PostIdentity(postID: "synthetic-confirmed-post")))
  }

  @Test(.timeLimit(.minutes(1)))
  func uncertainCreateSurvivesNewCoordinatorAndEditsUntilAcknowledged()
    async throws
  {
    let fixture = try await setup(count: 0)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = PublicationFlow(stop: .none, pause: PublicationPause())
    await flow.rejectCreate(true)
    let first = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await first.start(fixture.draft, owner: fixture.owner)
    let failed = try await final(first, fixture)
    #expect(failed.phase == .failed(.publishing))
    #expect(failed.failureCause == .timeout)
    await first.dismissCompletedActivity(owner: fixture.owner)
    #expect(await first.tasks(owner: fixture.owner).first?.phase == .failed(.publishing))
    var saved = try #require(try await fixture.drafts.drafts(owner: fixture.owner).drafts.first)
    saved.text = "An edited intent must retain uncertainty"
    saved = try await fixture.drafts.save(saved, owner: fixture.owner)
    let reopened = try fixture.coordinator(flow, host: PublicationHost())
    #expect(try await reopened.restore(saved, owner: fixture.owner)?.phase == .failed(.publishing))
    #expect(try await reopened.start(saved, owner: fixture.owner).phase == .failed(.publishing))
    await #expect(throws: PublishFailure.self) {
      try await reopened.publish(saved, owner: fixture.owner)
    }
    #expect(await flow.created == 1)
    let receipt = try #require(
      try await fixture.drafts.publication(for: saved.id, owner: fixture.owner))
    let acknowledged = try #require(
      try await reopened.acknowledgeUncertainPost(
        saved.id, owner: fixture.owner, attempt: receipt.attempt))
    #expect(acknowledged.text == saved.text && acknowledged.revision != saved.revision)
    await flow.rejectCreate(false)
    _ = try await reopened.start(acknowledged, owner: fixture.owner)
    #expect(
      try await final(reopened, fixture).phase
        == .completed(PostIdentity(postID: "synthetic-confirmed-post")))
    #expect(await flow.created == 2)
  }

  @Test(arguments: [false, true])
  func authorFindsReplyWithoutCreatingAnotherPost(edited: Bool) async throws {
    let fixture = try await setup(count: 0)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let owner = fixture.owner
    let flow = PublicationFlow(stop: .none, pause: PublicationPause())
    var reply = fixture.draft
    reply.target = .reply(PostIdentity(postID: "parent"))
    reply = try await fixture.drafts.save(reply, owner: owner)
    let receipt = try await fixture.drafts.beginPublication(reply, owner: owner)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.restore(reply, owner: owner)
    let oldRevision = try #require(reply.revision)
    await #expect(throws: DraftError.changed) {
      try await coordinator.finishReviewedReply(
        receipt.draftID, owner: owner, revision: oldRevision, attempt: UUID())
    }
    if edited {
      reply.text = "Keep this newer version"
      reply = try await fixture.drafts.save(reply, owner: owner)
      await #expect(throws: DraftError.changed) {
        try await coordinator.finishReviewedReply(
          receipt.draftID, owner: owner, revision: oldRevision, attempt: receipt.attempt)
      }
    }
    try await coordinator.finishReviewedReply(
      reply.id, owner: owner, revision: try #require(reply.revision), attempt: receipt.attempt)
    let current = try await fixture.drafts.draft(reply.id, owner: owner)
    #expect(current?.text == (edited ? reply.text : nil))
    #expect(try await fixture.drafts.publication(for: reply.id, owner: owner) == nil)
    #expect(await coordinator.tasks(owner: owner).isEmpty)
    #expect(await flow.created == 0)
  }

  @Test func confirmedReceiptPreventsCreateWhenConcurrentEditDefeatsDraftCleanup() async throws {
    let fixture = try await setup(count: 0)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = PublicationFlow(stop: .none, pause: PublicationPause())
    let store = fixture.drafts
    let owner = fixture.owner
    await flow.onCreate {
      var edited = try #require(try await store.drafts(owner: owner).drafts.first)
      edited.text = "Keep this concurrently edited text"
      _ = try await store.save(edited, owner: owner)
    }
    let first = try fixture.coordinator(flow, host: PublicationHost())
    let post = try await first.publish(fixture.draft, owner: owner)
    let saved = try #require(try await store.drafts(owner: owner).drafts.first)
    #expect(saved.text == "Keep this concurrently edited text")
    #expect(try await store.publication(for: saved.id, owner: owner)?.post == post)
    #expect(try await first.restore(saved, owner: owner)?.phase == .confirmedEarlier(post))
    await first.dismissCompletedActivity(owner: owner)
    #expect(await first.tasks(owner: owner).first?.phase == .confirmedEarlier(post))
    let reopened = try fixture.coordinator(flow, host: PublicationHost())
    #expect(
      try await reopened.restore(saved, owner: owner)?.phase == .confirmedEarlier(post))
    #expect(try await reopened.start(saved, owner: owner).phase == .confirmedEarlier(post))
    #expect(try await reopened.publish(saved, owner: owner) == post)
    #expect(await flow.created == 1)
    #expect(try await store.drafts(owner: owner).drafts == [saved])
  }

  @Test(.timeLimit(.minutes(1))) func staleAcknowledgementCannotUnlockANewerUncertainAttempt()
    async throws
  {
    let fixture = try await setup(count: 0)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let flow = PublicationFlow(stop: .none, pause: PublicationPause())
    await flow.rejectCreate(true)
    let coordinator = try fixture.coordinator(flow, host: PublicationHost())
    _ = try await coordinator.start(fixture.draft, owner: fixture.owner)
    let first = try await final(coordinator, fixture)
    let oldAttempt = try #require(first.publicationAttempt)
    let retry = try #require(
      try await coordinator.acknowledgeUncertainPost(
        fixture.draft.id, owner: fixture.owner, attempt: oldAttempt))
    _ = try await coordinator.start(retry, owner: fixture.owner)
    let second = try await final(coordinator, fixture)
    #expect(second.publicationAttempt != oldAttempt)
    await #expect(throws: DraftError.changed) {
      try await coordinator.acknowledgeUncertainPost(
        fixture.draft.id, owner: fixture.owner, attempt: oldAttempt)
    }
    #expect(
      try await fixture.drafts.publication(
        for: fixture.draft.id, owner: fixture.owner)?.attempt == second.publicationAttempt)
    #expect(await flow.created == 2)
  }

}

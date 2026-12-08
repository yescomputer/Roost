import CryptoKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private struct FailingReceiptCleanup: UploadManifestStoring {
  let base: UploadManifestStore
  func manifest(task: UUID, owner: AccountRef) async throws -> UploadManifest? {
    try await base.manifest(task: task, owner: owner)
  }
  func save(_ manifest: UploadManifest) async throws { try await base.save(manifest) }
  func remove(task: UUID, owner: AccountRef) async throws {
    try await base.remove(task: task, owner: owner)
  }
  func manifests(owner: AccountRef) async throws -> [UploadManifest] {
    try await base.manifests(owner: owner)
  }
  func acknowledge(_ result: UploadResult) throws { throw CocoaError(.fileWriteUnknown) }
}

private actor ReceiptPublishingFlow: MediaUploadCommands, PostCreating, PhotoMetadataWriting {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private var finalizeHook: (@Sendable () async throws -> Void)?
  private var failInitializeAt: Int?
  private var refusesPost = false
  private var processing = false
  private(set) var initialized = 0
  private(set) var posts: [[String]] = []
  private(set) var descriptions: [String] = []
  private(set) var statusCalls = 0
  private(set) var videoSources: [MediaUploadSource] = []

  func beforeFinalize(_ work: @escaping @Sendable () async throws -> Void) { finalizeHook = work }
  func failInitialize(onAttempt attempt: Int?) { failInitializeAt = attempt }
  func refusePost(_ value: Bool) { refusesPost = value }
  func requireProcessing() { processing = true }
  func initialize(source: MediaUploadSource, owner: AccountRef) async throws -> String {
    if source.mediaType == "video/mp4" { videoSources.append(source) }
    return try await initialize(
      totalBytes: source.totalBytes, mediaType: source.mediaType,
      category: source.category, owner: owner)
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, source: MediaUploadSource,
    owner: AccountRef, progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    if source.mediaType == "video/mp4" {
      let bytes = try Data(contentsOf: segment)
      let md5 = Insecure.MD5.hash(data: bytes).lowercaseHex
      #expect(source.originalMD5 == md5 && source.totalBytes == bytes.count)
      #expect(source.segmentBytes == bytes.count && segmentIndex == 0)
    }
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    initialized += 1
    if failInitializeAt == initialized {
      failInitializeAt = nil
      throw URLError(.networkConnectionLost)
    }
    return "media-\(initialized)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    let hook = finalizeHook
    finalizeHook = nil
    try await hook?()
    return processing ? .pending(checkAfterSeconds: 1) : .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState {
    statusCalls += 1
    return .succeeded
  }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) {
    descriptions.append("\(mediaID):\(text)")
  }
  /// The write is reported as dispatched before its outcome is decided.
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else {
      throw PublishingError.unavailable
    }
    try await beforeSend()
    onDispatched()
    posts.append(mediaIDs)
    if refusesPost { throw URLError(.cannotConnectToHost) }
    return PostIdentity(postID: "synthetic-post")
  }
}

private actor PublicationClock: RequestClock {
  private var elapsed: Duration = .zero
  func now() -> Duration { elapsed }
  func sleep(for duration: Duration) throws {
    try Task.checkCancellation()
    elapsed += duration
  }
}

@MainActor struct UploadReceiptPublishingTests {
  private func setup(gif: Bool = false, video: Bool = false) async throws
    -> (AccountRef, DraftStore, AttachmentStore, UploadManifestStore, Draft, URL)
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let source = root.appendingPathComponent(video ? "video.mp4" : "photo.png")
    if video {
      let fixture = try #require(
        Bundle.module.url(
          forResource: "video", withExtension: "mp4",
          subdirectory: "Fixtures/MediaUpload"))
      try FileManager.default.copyItem(at: fixture, to: source)
    } else if gif {
      let fixture = try #require(
        Bundle.module.url(
          forResource: "animated", withExtension: "gif", subdirectory: "Fixtures/MediaUpload"))
      try FileManager.default.copyItem(at: fixture, to: source)
    } else {
      try SyntheticPhotoFixture.write(to: source)
    }
    let attachments = AttachmentStore(root: root)
    let photo = try attachments.importFile(
      from: source, owner: owner.id,
      contentType: video ? "video/mp4" : gif ? "image/gif" : "image/png")
    let drafts = DraftStore(persistence: database)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Saved", attachments: [photo]), owner: owner)
    return (owner, drafts, attachments, UploadManifestStore(persistence: database), draft, root)
  }

  @Test func videoPreparationFeedsMeasuredFactsToItsOwnUploaderAndKeepsTheOriginal() async throws {
    let (owner, drafts, attachments, store, draft, root) = try await setup(video: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let flow = ReceiptPublishingFlow()
    let photos = ReceiptPublishingFlow()
    await flow.requireProcessing()
    await flow.beforeFinalize {
      let original = try attachments.url(for: draft.attachments[0], owner: owner.id)
      #expect(FileManager.default.fileExists(atPath: original.path))
    }
    let publisher = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(commands: photos, policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: flow, category: { _, _ in "amplify_video" },
      photoPreparationDirectory: root.appendingPathComponent("prepared"),
      videoUploader: MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("video"), clock: PublicationClock(), manifests: store,
        recovery: .confirmedResultsWithPolling))
    _ = try await publisher.publish(draft, owner: owner)
    #expect(await photos.initialized == 0)
    let source = try #require(await flow.videoSources.first)
    #expect(source.mediaType == "video/mp4" && source.category == "amplify_video")
    #expect((source.durationMilliseconds ?? 0) > 0 && source.totalBytes <= 8_000_000)
    #expect(await flow.statusCalls == 1)
    #expect(await flow.posts == [["media-1"]])
    #expect(try await store.manifests(owner: owner).isEmpty)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("prepared").path
      ).isEmpty)
  }

  @Test func gifUsesItsOwnUploaderAndCleansItsReceiptOnlyAfterSaving() async throws {
    let (owner, drafts, attachments, store, draft, root) = try await setup(gif: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let flow = ReceiptPublishingFlow()
    let photos = ReceiptPublishingFlow()
    await flow.requireProcessing()
    await flow.beforeFinalize {
      // Preparation uses a copy; the draft's original remains available before confirmation.
      let original = try attachments.url(for: draft.attachments[0], owner: owner.id)
      let receipts = try await store.manifests(owner: owner)
      #expect(FileManager.default.fileExists(atPath: original.path))
      #expect(receipts.count == 1)
    }
    let publisher = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: photos, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("photos")),
      publisher: flow, category: { _, _ in "tweet_gif" },
      photoPreparationDirectory: root.appendingPathComponent("prepared"),
      animatedUploader: MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("gif"),
        clock: PublicationClock(), manifests: store, recovery: .confirmedResultsWithPolling))
    _ = try await publisher.publish(draft, owner: owner)
    #expect(await photos.initialized == 0)
    #expect(await flow.initialized == 1)
    #expect(await flow.statusCalls == 1)
    #expect(await flow.posts == [["media-1"]])
    #expect(try await store.manifests(owner: owner).isEmpty)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
    #expect(
      try FileManager.default.contentsOfDirectory(
        atPath: root.appendingPathComponent("prepared").path
      ).isEmpty)
  }

  private func coordinator(
    drafts: DraftStore, attachments: AttachmentStore, store: any UploadManifestStoring,
    flow: ReceiptPublishingFlow, root: URL
  ) throws -> PublishCoordinator {
    PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"), manifests: store,
        recovery: .confirmedResultsOnly),
      publisher: flow, category: { _, _ in "tweet_image" }, metadata: flow)
  }

  @Test func aDraftSaveConflictRetainsTheReceiptAndRetryReusesTheConfirmedMedia() async throws {
    let (owner, drafts, attachments, store, draft, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let flow = ReceiptPublishingFlow()
    // A concurrent editor advances the draft revision after upload, before its result is saved.
    await flow.beforeFinalize {
      var edited = draft
      edited.text = "New revision"
      _ = try await drafts.save(edited, owner: owner)
    }
    let first = try coordinator(
      drafts: drafts, attachments: attachments, store: store, flow: flow, root: root)
    do {
      _ = try await first.publish(draft, owner: owner)
      Issue.record("The stale draft save must fail")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .uploading)
      #expect(failure.draft.attachments.first?.upload == nil)
    }
    #expect(await flow.posts.isEmpty)
    let task = try #require(draft.attachments.first?.id)
    #expect(
      try await store.manifest(task: task, owner: owner)?.confirmedProcessingState == .succeeded)
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(saved.text == "New revision" && saved.attachments.first?.upload == nil)
    // A new coordinator, like a reopened editor, only needs the saved draft and receipt.
    let retry = try coordinator(
      drafts: drafts, attachments: attachments, store: store, flow: flow, root: root)
    _ = try await retry.publish(saved, owner: owner)
    #expect(await flow.initialized == 1)
    #expect(await flow.statusCalls == 0)
    #expect(await flow.posts == [["media-1"]])
    #expect(try await store.manifests(owner: owner).isEmpty)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test(arguments: [false, true])
  func cleanupFailureKeepsSavedUploadsAndAnEditedDescriptionRequiresFreshMedia(editALT: Bool)
    async throws
  {
    let (owner, drafts, attachments, store, draft, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let flow = ReceiptPublishingFlow()
    await flow.refusePost(true)
    let publisher = try coordinator(
      drafts: drafts, attachments: attachments, store: FailingReceiptCleanup(base: store),
      flow: flow, root: root)
    await #expect(throws: PublishFailure.self) { try await publisher.publish(draft, owner: owner) }
    var saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(saved.attachments.first?.upload?.mediaID == "media-1")
    #expect(try await store.manifests(owner: owner).count == 1)
    if editALT {
      saved.attachments[0].altText = "A synthetic shape."
      saved = try await drafts.save(saved, owner: owner)
    }
    await flow.refusePost(false)
    let receipt = try #require(try await drafts.publication(for: saved.id, owner: owner))
    saved = try #require(
      try await publisher.acknowledgeUncertainPost(saved.id, owner: owner, attempt: receipt.attempt)
    )
    _ = try await publisher.publish(saved, owner: owner)
    #expect(await flow.initialized == (editALT ? 2 : 1))
    #expect(await flow.posts.last == [editALT ? "media-2" : "media-1"])
    #expect(await flow.descriptions == (editALT ? ["media-2:A synthetic shape."] : []))
    #expect(await flow.statusCalls == 0)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
    // A failed acknowledgment is collected with the successfully published draft.
    #expect(try await store.manifests(owner: owner).isEmpty)
  }

  @Test func multiAttachmentFailureAttributesExactAttachmentAndRetryReusesConfirmedReceipt()
    async throws
  {
    let (owner, drafts, attachments, store, initialDraft, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let secondSource = root.appendingPathComponent("photo-2.png")
    let thirdSource = root.appendingPathComponent("photo-3.png")
    try SyntheticPhotoFixture.write(to: secondSource)
    try SyntheticPhotoFixture.write(to: thirdSource)
    let secondPhoto = try attachments.importFile(
      from: secondSource, owner: owner.id, contentType: "image/png")
    let thirdPhoto = try attachments.importFile(
      from: thirdSource, owner: owner.id, contentType: "image/png")
    var multi = initialDraft
    multi.attachments = [initialDraft.attachments[0], secondPhoto, thirdPhoto]
    let savedDraft = try await drafts.save(multi, owner: owner)
    let firstID = savedDraft.attachments[0].id
    let secondID = savedDraft.attachments[1].id
    let thirdID = savedDraft.attachments[2].id

    let flow = ReceiptPublishingFlow()
    // Fail the second attachment's upload initialization; first succeeds and third is untouched.
    await flow.failInitialize(onAttempt: 2)
    let publisher = try coordinator(
      drafts: drafts, attachments: attachments, store: store, flow: flow, root: root)

    _ = try await publisher.start(savedDraft, owner: owner)
    var failedSnapshot: PublishTaskSnapshot?
    for await snapshots in await publisher.updates(owner: owner) {
      if let snap = snapshots.first(where: { $0.id == savedDraft.id }), !snap.phase.isRunning {
        failedSnapshot = snap
        break
      }
    }
    let failed = try #require(failedSnapshot)
    #expect(failed.phase == .failed(.uploading))
    #expect(failed.failedAttachmentID == secondID)
    #expect(failed.activeAttachmentID == nil)
    #expect(failed.draft.attachments[0].upload?.mediaID == "media-1")
    #expect(failed.draft.attachments[1].upload == nil)
    #expect(failed.draft.attachments[2].upload == nil)
    #expect(await flow.initialized == 2)

    // Retry reuses attachment 0's confirmed receipt (media-1) and only uploads attachments 1 and 2.
    _ = try await publisher.start(failed.draft, owner: owner)
    var completedSnapshot: PublishTaskSnapshot?
    for await snapshots in await publisher.updates(owner: owner) {
      if let snap = snapshots.first(where: { $0.id == savedDraft.id }), !snap.phase.isRunning {
        completedSnapshot = snap
        break
      }
    }
    let completed = try #require(completedSnapshot)
    guard case .completed = completed.phase else {
      Issue.record("Expected completed phase on retry, got \(completed.phase)")
      return
    }
    #expect(completed.failedAttachmentID == nil)
    // Total initialize calls = 4 (att1 ok, att2 fail, att2 retry ok, att3 ok) — att1 was NOT re-uploaded.
    #expect(await flow.initialized == 4)
    #expect(await flow.posts == [["media-1", "media-3", "media-4"]])
    #expect(firstID != secondID && secondID != thirdID)
  }
}

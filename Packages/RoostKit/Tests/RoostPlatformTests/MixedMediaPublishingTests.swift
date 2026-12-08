import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostProtocol
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform
@testable import RoostSynthetic

private actor MixedTestFlow: PostCreating, MediaUploadCommands, PhotoMetadataWriting {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .mixedMedia] }
  let ledger: SyntheticThreadPosts
  private(set) var uploads: [String] = []
  private(set) var creates = 0
  private(set) var reads = 0
  private(set) var metadataIDs: [String] = []
  private(set) var submitted: [PostMediaEvidence] = []
  private(set) var preflightCounts: [Int] = []
  private var failVideo = false
  private var failRead = false
  private var loseResponse = false
  private var failPreflight = false
  private var failBeforeSend = false
  init(root: URL) throws { ledger = try SyntheticThreadPosts(root: root) }
  func configure(
    video: Bool = false, read: Bool = false, lost: Bool = false, preflight: Bool = false,
    beforeSend: Bool = false
  ) {
    failVideo = video
    failRead = read
    loseResponse = lost
    failPreflight = preflight
    failBeforeSend = beforeSend
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) throws
    -> String
  {
    uploads.append(mediaType)
    if failVideo && mediaType == "video/mp4" { throw URLError(.timedOut) }
    return "synthetic-media-\(uploads.count)"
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
    metadataIDs.append(mediaID)
  }
  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    guard case .mixedMedia(let target, let mediaCount) = validation else {
      throw PublishingError.unavailable
    }
    try await validatePhotoVideoPublishing(target: target, mediaCount: mediaCount, owner: owner)
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard:
      Issue.record("A mixed draft must never use the ordinary publisher")
      throw PublishingError.unavailable
    case .mixedMedia(let text, let target, let media):
      return try await createPhotoVideo(
        text: text, target: target, media: media, owner: owner, beforeSend: beforeSend,
        onDispatched: onDispatched)
    default:
      throw PublishingError.unavailable
    }
  }

  func validatePhotoVideoPublishing(owner: AccountRef) throws {
    if failPreflight { throw PublishingError.unavailable }
  }
  func validatePhotoVideoPublishing(mediaCount: Int, owner: AccountRef) throws {
    preflightCounts.append(mediaCount)
    guard (2...4).contains(mediaCount) else { throw PublishingError.unavailable }
    try validatePhotoVideoPublishing(owner: owner)
  }
  func createPhotoVideo(text: String, media: [PostMediaEvidence], owner: AccountRef) async throws
    -> PostIdentity
  {
    creates += 1
    submitted = media
    let post = try await ledger.createPhotoVideo(text: text, media: media, owner: owner)
    if loseResponse { throw URLError(.timedOut) }
    return post
  }
  func validatePhotoVideoPublishing(target: DraftTarget, mediaCount: Int, owner: AccountRef)
    async throws
  {
    preflightCounts.append(mediaCount)
    guard (2...4).contains(mediaCount), !failPreflight else { throw PublishingError.unavailable }
    if case .reply(let post) = target { _ = try await ledger.detail(post, owner: owner) }
    if case .quote(let post) = target { _ = try await ledger.detail(post, owner: owner) }
  }
  func createPhotoVideo(
    text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void
  ) async throws -> PostIdentity {
    try await createPhotoVideo(
      text: text, target: target, media: media, owner: owner, beforeSend: beforeSend,
      onDispatched: nil)
  }

  func createPhotoVideo(
    text: String, target: DraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    if failBeforeSend { throw PublishingError.unavailable }
    try await beforeSend()
    onDispatched?()
    creates += 1
    submitted = media
    let post = try await ledger.createPhotoVideo(
      text: text, target: target, media: media, owner: owner)
    if loseResponse { throw URLError(.timedOut) }
    return post
  }
  func verifyPhotoVideo(
    _ post: PostIdentity, target: DraftTarget, text: String,
    media: [PostMediaEvidence], owner: AccountRef
  ) async throws {
    reads += 1
    if failRead { throw URLError(.timedOut) }
    let parent: ThreadPostDetail?
    if case .reply(let post) = target {
      parent = try await ledger.detail(post, owner: owner)
    } else {
      parent = nil
    }
    let detail = try await ledger.detail(post, owner: owner)
    guard
      MixedMediaIntent.matches(
        detail, post: post, target: target, text: text, media: media,
        author: UserIdentity(userID: owner.id.userID), parent: parent)
    else { throw PublishingError.rejected }
  }
  func verifyPhotoVideo(
    _ post: PostIdentity, text: String, media: [PostMediaEvidence], owner: AccountRef
  ) async throws {
    reads += 1
    if failRead { throw URLError(.timedOut) }
    let detail = try await ledger.detail(post, owner: owner)
    guard
      MixedMediaIntent.matches(
        detail, post: post, text: text, media: media,
        author: UserIdentity(userID: owner.id.userID))
    else { throw PublishingError.rejected }
  }
}

@MainActor struct MixedMediaPublishingTests {
  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let attachments: AttachmentStore
    let draft: Draft
    let root: URL
    func coordinator(
      _ flow: MixedTestFlow, policy: PostMediaPolicy = .photoVideo,
      publisher: (any PostCreating)? = nil
    ) throws
      -> PublishCoordinator
    {
      let uploader = MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"))
      return PublishCoordinator(
        drafts: drafts, attachments: attachments, uploader: uploader,
        publisher: publisher
          ?? PublishingPostDecorator(base: flow, capabilities: [.standard, .mixedMedia]),
        category: { attachment, _ in
          attachment.contentType == "video/mp4" ? "amplify_video" : "tweet_image"
        }, metadata: flow, videoUploader: uploader, mediaPolicy: policy)
    }
  }
  private func setup(
    preuploaded: Bool = true, reverse: Bool = false, target: DraftTarget = .newPost,
    additionalPhotos: Int = 0, text: String = "A view 🐦"
  ) async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "synthetic-mixed-owner"), sessionGeneration: 1)
    let login = UUID()
    try await database.beginLogin(account: owner.id, contextID: login)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: login),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: login)
    try await database.finishLoginCleanup(contextID: login)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let attachments = AttachmentStore(root: root)
    let photoFile = root.appendingPathComponent("source.png")
    try SyntheticPhotoFixture.write(to: photoFile)
    let videoFile = try #require(
      Bundle.module.url(
        forResource: "video", withExtension: "mp4", subdirectory: "Fixtures/MediaUpload"))
    var photo = try attachments.importFile(
      from: photoFile, owner: owner.id, contentType: "image/png")
    photo.altText = "A blue scene. 🐦"
    var video = try attachments.importFile(
      from: videoFile, owner: owner.id, contentType: "video/mp4")
    if preuploaded {
      photo.upload = UploadedMedia(
        mediaID: "synthetic-media-photo", byteCount: 3,
        sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
        altText: .confirmed("A blue scene. 🐦"), category: "tweet_image")
      video.upload = UploadedMedia(
        mediaID: "synthetic-media-video", byteCount: 10,
        sha256: String(repeating: "b", count: 64), uploadedAt: Date(), category: "amplify_video")
    }
    var ordered = reverse ? [video, photo] : [photo, video]
    for index in 0..<additionalPhotos {
      let file = root.appendingPathComponent("source-\(index).png")
      try SyntheticPhotoFixture.write(to: file, seed: index + 2)
      var extra = try attachments.importFile(from: file, owner: owner.id, contentType: "image/png")
      extra.altText = "An orange scene."
      if preuploaded {
        extra.upload = UploadedMedia(
          mediaID: "synthetic-media-extra-\(index)", byteCount: 3,
          sha256: String(repeating: "c", count: 64), uploadedAt: Date(),
          altText: .confirmed("An orange scene."), category: "tweet_image")
      }
      ordered.append(extra)
    }
    let drafts = DraftStore(persistence: database)
    let draft = try await drafts.save(
      Draft(
        owner: owner.id, target: target, text: text,
        attachments: ordered), owner: owner)
    return Fixture(owner: owner, drafts: drafts, attachments: attachments, draft: draft, root: root)
  }
  private func final(_ coordinator: PublishCoordinator, fixture: Fixture) async throws
    -> PublishTaskSnapshot
  {
    for await values in await coordinator.updates(owner: fixture.owner) {
      if let value = values.first(where: { $0.id == fixture.draft.id }), !value.phase.isRunning {
        return value
      }
    }
    throw CancellationError()
  }
  @Test func unregisteredMixedCapabilityStopsBeforeUploadAndPublicationClaim() async throws {
    let f = try await setup(preuploaded: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedTestFlow(root: f.root)
    // The concrete actor supports mixed media, but the wrapper advertises only standard publishing.
    let coordinator = try f.coordinator(
      flow, publisher: PublishingPostDecorator(base: flow, capabilities: [.standard]))
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.draft, cause: .unavailable)) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(await flow.preflightCounts.isEmpty)
    #expect(await flow.uploads.isEmpty)
    #expect(await flow.creates == 0)
    #expect(await flow.reads == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.draft])
  }

  @Test func communityTextValidationDoesNotRejectOrdinaryMediaOnlyPost() async throws {
    let f = try await setup(text: "")
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedTestFlow(root: f.root)
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    let result = try await final(coordinator, fixture: f)
    guard case .completed = result.phase else {
      Issue.record("Ordinary media-only posts keep their independent publishing rules")
      return
    }
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    #expect(await flow.uploads.isEmpty)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
  }

  @Test(arguments: [1, 2]) func legacyPairPolicyRejectsAdditionalPhotosBeforeAnyUploadOrCreation(
    additionalPhotos: Int
  ) async throws {
    let f = try await setup(preuploaded: false, additionalPhotos: additionalPhotos)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedTestFlow(root: f.root)
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    let result = try await final(coordinator, fixture: f)
    guard case .failed = result.phase else {
      Issue.record("Legacy capability must stay closed")
      return
    }
    #expect(await flow.preflightCounts.isEmpty)
    #expect(await flow.uploads.isEmpty)
    #expect(await flow.creates == 0)
  }

  @Test(arguments: [false, true]) func exactPairPublishesAndChecksDisplayedOrder(reverse: Bool)
    async throws
  {
    let f = try await setup(reverse: reverse)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let files = try f.draft.attachments.map { try f.attachments.url(for: $0, owner: f.owner.id) }
    let flow = try MixedTestFlow(root: f.root)
    let coordinator = try f.coordinator(flow)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    let result = try await final(coordinator, fixture: f)
    guard case .completed = result.phase else {
      Issue.record("Must independently confirm")
      return
    }
    #expect(await flow.submitted == MixedMediaIntent.evidence(f.draft))
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    #expect(await flow.uploads.isEmpty)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
    for file in files {
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
  }
  @Test(arguments: [0, 1, 2])
  func lostCreateResponseNeverReadsReplaysOrAllowsEditingUntilPersonChecked(additionalPhotos: Int)
    async throws
  {
    let f = try await setup(additionalPhotos: additionalPhotos)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedTestFlow(root: f.root)
    await flow.configure(lost: true)
    let coordinator = try f.coordinator(flow, policy: .photosVideo)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    #expect(try await final(coordinator, fixture: f).phase == .failed(.publishing))
    let cold = try f.coordinator(flow, policy: .photosVideo)
    let repeatState = try await cold.start(f.draft, owner: f.owner)
    #expect(repeatState.phase == .failed(.publishing) && repeatState.requiresMediaConfirmation)
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    var edited = f.draft
    edited.attachments.reverse()
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await f.drafts.save(edited, owner: f.owner)
    }
    let attempt = try #require(repeatState.publicationAttempt)
    #expect(
      try await cold.acknowledgeUncertainPost(f.draft.id, owner: f.owner, attempt: attempt) != nil)
    #expect(await flow.creates == 1)
  }
  @Test func defaultPolicyReplyAndMissingPreflightNeverStartUploads() async throws {
    for mode in 0..<3 {
      let f = try await setup(
        preuploaded: false,
        target: mode == 1 ? .reply(PostIdentity(postID: "synthetic-parent")) : .newPost)
      defer { try? FileManager.default.removeItem(at: f.root) }
      let flow = try MixedTestFlow(root: f.root)
      await flow.configure(preflight: mode == 2)
      let coordinator = try f.coordinator(flow, policy: mode == 0 ? .ordinary : .photoVideo)
      await #expect(throws: PublishFailure.self) {
        try await coordinator.publish(f.draft, owner: f.owner)
      }
      #expect(await flow.uploads.isEmpty)
      #expect(await flow.creates == 0)
      #expect(await flow.reads == 0)
      #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    }
  }
  @Test func failedSecondUploadKeepsFirstIdentityAndALTWhenReorderedForRetry() async throws {
    let f = try await setup(preuploaded: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let original = try Data(contentsOf: f.root.appendingPathComponent("source.png"))
    let flow = try MixedTestFlow(root: f.root)
    await flow.configure(video: true)
    let coordinator = try f.coordinator(flow)
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    var saved = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
    let photo = saved.attachments[0]
    #expect(photo.upload?.mediaID == "synthetic-media-1")
    #expect(photo.upload?.altText == .pending(photo.altText!))
    #expect(saved.attachments[1].upload == nil)
    #expect(await flow.creates == 0)
    saved.attachments.reverse()
    saved = try await f.drafts.save(saved, owner: f.owner)
    await flow.configure()
    _ = try await coordinator.publish(saved, owner: f.owner)
    #expect(await flow.uploads == ["image/png", "video/mp4", "video/mp4"])
    #expect(await flow.metadataIDs == ["synthetic-media-1"])
    #expect(await flow.submitted.map(\.kind) == [.video, .photo])
    #expect(await flow.submitted.last?.id == photo.upload?.mediaID)
    #expect(try Data(contentsOf: f.root.appendingPathComponent("source.png")) == original)
  }
  private let targetedPolicy = PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4)
  private func targeting(_ f: Fixture, flow: MixedTestFlow, quote: Bool) async throws -> Fixture {
    let parent = try await flow.ledger.createThreadItem(
      text: "A parent", target: .newPost,
      mediaIDs: [], owner: f.owner)
    var draft = f.draft
    draft.target = quote ? .quote(parent) : .reply(parent)
    let saved = try await f.drafts.save(draft, owner: f.owner)
    return Fixture(
      owner: f.owner, drafts: f.drafts, attachments: f.attachments, draft: saved, root: f.root)
  }
  @Test(arguments: [false, true], [false, true])
  func targetedFailureSeparatesBeforeClaimFromUnknownDelivery(quote: Bool, afterClaim: Bool)
    async throws
  {
    let initial = try await setup(preuploaded: false)
    defer { try? FileManager.default.removeItem(at: initial.root) }
    let flow = try MixedTestFlow(root: initial.root)
    let f = try await targeting(initial, flow: flow, quote: quote)
    await flow.configure(lost: afterClaim, beforeSend: !afterClaim)
    let coordinator = try f.coordinator(flow, policy: targetedPolicy)
    _ = try await coordinator.start(f.draft, owner: f.owner)
    #expect(
      try await final(coordinator, fixture: f).phase
        == .failed(afterClaim ? .publishing : .preparing))
    let saved = try #require(try await f.drafts.drafts(owner: f.owner).drafts.first)
    #expect(saved.attachments.allSatisfy { $0.upload != nil })
    #expect(await flow.creates == (afterClaim ? 1 : 0))
    #expect(await flow.reads == 0)
    if afterClaim {
      let cold = try f.coordinator(flow, policy: targetedPolicy)
      #expect(try await cold.start(saved, owner: f.owner).phase == .failed(.publishing))
      #expect(await flow.creates == 1)
      await #expect(throws: DraftPublicationError.unconfirmed) {
        try await f.drafts.save(saved, owner: f.owner)
      }
    } else {
      #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
      _ = try await f.drafts.save(saved, owner: f.owner)
    }
  }

}

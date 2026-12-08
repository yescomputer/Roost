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
@testable import RoostSynthetic

private actor MixedThreadFlow: PostCreating, ThreadPostVerifying, MediaUploadCommands,
  PhotoMetadataWriting
{
  nonisolated var capabilities: PostCreationCapabilities {
    [.standard, .threadItem, .mixedMediaThreadItem]
  }
  let ledger: SyntheticThreadPosts
  private(set) var attempts: [(DraftTarget, [PostMediaEvidence])] = []
  private(set) var created: [PostIdentity] = []
  private(set) var reads: [PostIdentity] = []
  private(set) var uploads = 0
  private(set) var preflights = 0
  private var failRead = false
  private var loseACK = false
  private var rejectChildBeforeClaim = false
  private var changedField: String?

  init(root: URL) throws { ledger = try SyntheticThreadPosts(root: root) }
  func configure(read: Bool = false, lost: Bool = false, child: Bool = false, field: String? = nil)
  {
    failRead = read
    loseACK = lost
    rejectChildBeforeClaim = child
    changedField = field
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    uploads += 1
    return "synthetic-media-upload-\(uploads)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState { .succeeded }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) {}
  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    guard case .mixedMediaThreadItem(let target, let parent, let mediaCount) = validation else {
      throw PublishingError.unavailable
    }
    try await validatePhotoVideoThreadPublishing(
      target: target, parent: parent, mediaCount: mediaCount, owner: owner)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .mixedMediaThreadItem(let text, let target, let parent, let media):
      return try await createPhotoVideoThreadItem(
        text: text, target: target, parent: parent, media: media, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .threadItem:
      Issue.record("A mixed thread must not use the media-ID-only thread create")
      throw PublishingError.unavailable
    default:
      Issue.record("A mixed thread must not fall back to an independent create")
      throw PublishingError.unavailable
    }
  }
  func validatePhotoVideoThreadPublishing(
    target: DraftTarget, parent: ThreadMediaParent?, mediaCount: Int, owner: AccountRef
  ) async throws {
    preflights += 1
    guard (2...4).contains(mediaCount) else { throw PublishingError.unavailable }
    if let parent {
      guard target == .reply(parent.confirmation.post),
        parent.matches(
          try await ledger.detail(parent.confirmation.post, owner: owner), owner: owner)
      else { throw PublishingError.rejected }
    } else {
      guard target == .newPost else { throw PublishingError.rejected }
    }
  }
  func createPhotoVideoThreadItem(
    text: String, target: DraftTarget, parent: ThreadMediaParent?, media: [PostMediaEvidence],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    try await validatePhotoVideoThreadPublishing(
      target: target, parent: parent, mediaCount: media.count, owner: owner)
    if rejectChildBeforeClaim && parent != nil { throw PublishingError.rejected }
    try await beforeSend()
    onDispatched?()
    attempts.append((target, media))
    var serverMedia = media
    var serverText = text
    switch changedField {
    case "order": serverMedia.reverse()
    case "alt":
      let photo = try #require(serverMedia.firstIndex { $0.kind == .photo })
      serverMedia[photo] = PostMediaEvidence(
        id: serverMedia[photo].id, kind: .photo, altText: "A changed description")
    case "type":
      serverMedia = serverMedia.map {
        PostMediaEvidence(id: $0.id, kind: $0.kind == .video ? .photo : .video, altText: nil)
      }
    case "body": serverText += " changed"
    default: break
    }
    let post = try await ledger.createPhotoVideo(
      text: serverText, target: target, media: serverMedia, owner: owner)
    created.append(post)
    if loseACK { throw URLError(.timedOut) }
    return post
  }
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    reads.append(post)
    if failRead { throw URLError(.timedOut) }
    return try await ledger.detail(post, owner: owner)
  }
}

@MainActor struct MixedMediaThreadPublishingTests {
  private nonisolated static let enabled = PostMediaPolicy(
    newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 0)
  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let root: URL
    let group: ThreadDraft
    func coordinator(
      _ flow: MixedThreadFlow, policy: PostMediaPolicy = MixedMediaThreadPublishingTests.enabled,
      publisher: (any PostCreating)? = nil
    ) throws
      -> ThreadPublishCoordinator
    {
      let uploader = MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"))
      let publishing = PublishCoordinator(
        drafts: drafts, attachments: AttachmentStore(root: root), uploader: uploader,
        publisher: publisher
          ?? PublishingPostDecorator(
            base: flow, capabilities: [.standard, .threadItem, .mixedMediaThreadItem]),
        category: { attachment, _ in
          attachment.contentType == "video/mp4" ? "amplify_video" : "tweet_image"
        }, metadata: flow, videoUploader: uploader, threadDrafts: threads,
        mediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4),
        threadMediaPolicy: policy)
      return ThreadPublishCoordinator(
        threads: threads, drafts: drafts, publishing: publishing, verifier: flow,
        mediaPolicy: policy)
    }
  }
  private func setup(counts: [Int] = [2, 3, 4]) async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(
      id: AccountID(userID: "synthetic-mixed-thread-owner"), sessionGeneration: 1)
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
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let items = counts.enumerated().map { part, count in
      Draft(
        owner: owner.id, target: .newPost, text: "Colour note \(part) 🐦",
        attachments: (0..<count).map { index in
          let video = index == 1
          let alt = video ? nil : "Photo \(part) / \(index) 🐦"
          return DraftAttachment(
            relativePath: "synthetic-\(part)-\(index)",
            contentType: video ? "video/mp4" : "image/png", byteCount: 1,
            upload: UploadedMedia(
              mediaID: "synthetic-media-\(part)-\(index)", byteCount: 1,
              sha256: String(repeating: "a", count: 64), uploadedAt: Date(),
              altText: alt.map { .confirmed($0) },
              category: video ? "amplify_video" : "tweet_image"), altText: alt)
        })
    }
    let group = try await threads.save(ThreadDraft(owner: owner.id, items: items), owner: owner)
    return Fixture(owner: owner, drafts: drafts, threads: threads, root: root, group: group)
  }
  private func finished(
    _ coordinator: ThreadPublishCoordinator, _ group: ThreadDraft, _ owner: AccountRef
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

  @Test func basicThreadRegistrationDoesNotEnableMixedThreadPublishing() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedThreadFlow(root: f.root)
    let saved = try await f.threads.save(f.group, owner: f.owner)
    let coordinator = try f.coordinator(
      flow, publisher: PublishingPostDecorator(base: flow, capabilities: [.standard, .threadItem]))
    let result = try await finished(coordinator, saved, f.owner)
    #expect(result.phase == .failed(.preparing) && result.group.confirmed.isEmpty)
    #expect(await flow.attempts.isEmpty)
    #expect(await flow.reads.isEmpty)
    #expect(await flow.uploads == 0)
    #expect(try await f.drafts.publication(for: saved.items[0].id, owner: f.owner) == nil)
  }

  @Test func serialMixedItemsConfirmExactMediaBeforeAdvancingAndNeverCreateOnReopen() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedThreadFlow(root: f.root)
    let result = try await finished(f.coordinator(flow), f.group, f.owner)
    #expect(result.phase == .completed && result.group.confirmed.count == 3)
    let created = await flow.created
    let attempts = await flow.attempts
    #expect(attempts.map(\.0) == [.newPost, .reply(created[0]), .reply(created[1])])
    #expect(attempts.map { $0.1.count } == [2, 3, 4])
    #expect(attempts.map(\.1) == result.group.items.compactMap { ThreadMediaIntent.evidence($0) })
    // Each part chains from the post its create returned; no detail is read back.
    #expect(await flow.reads.isEmpty)
    #expect(await flow.uploads == 0)
    for item in result.group.items {
      #expect(
        try await f.drafts.publication(for: item.id, owner: f.owner)?.mediaVerification
          == .confirmed)
    }
    let recreated = try f.coordinator(flow)
    let restored = try await recreated.restore(result.group, owner: f.owner)
    #expect(restored.phase == .completed)
    _ = try await recreated.start(restored.group, owner: f.owner)
    #expect(await flow.attempts.count == 3)
    #expect(await flow.reads.isEmpty)
  }

  @Test func independentMediaCapabilitiesCannotOpenThreadCreation() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedThreadFlow(root: f.root)
    let closed = try f.coordinator(flow, policy: .ordinary)
    await #expect(throws: ThreadDraftError.invalid) {
      try await closed.start(f.group, owner: f.owner)
    }
    #expect(await flow.attempts.isEmpty)
    #expect(await flow.uploads == 0)
    #expect(await flow.preflights == 0)
    #expect(try await f.drafts.publication(for: f.group.items[0].id, owner: f.owner) == nil)
  }

  @Test func unknownACKRequiresExplicitFreshCandidateRecoveryWithoutResending() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedThreadFlow(root: f.root)
    await flow.configure(lost: true)
    let pending = try await finished(f.coordinator(flow), f.group, f.owner)
    guard case .uncertain(let attempt) = pending.phase else {
      Issue.record("Expected uncertainty")
      return
    }
    let recreated = try f.coordinator(flow)
    let unchanged = try await finished(recreated, pending.group, f.owner)
    #expect(unchanged.phase == .uncertain(attempt))
    #expect(await flow.created.count == 1)
    let recovered = try await recreated.recover(
      unchanged.group, candidate: try #require(await flow.created.first), attempt: attempt,
      owner: f.owner)
    #expect(recovered.group.confirmed.count == 1)
    #expect(
      try await f.drafts.publication(for: recovered.group.items[0].id, owner: f.owner)?
        .mediaVerification == .confirmed)
    #expect(await flow.created.count == 1)
    await flow.configure()
    let final = try await finished(recreated, recovered.group, f.owner)
    #expect(final.phase == .completed)
    #expect(await flow.created.count == 3)
  }

  @Test func changedParentBeforeClaimPreservesPrefixAndLeavesNextReceiptEmpty() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try MixedThreadFlow(root: f.root)
    await flow.configure(child: true)
    let result = try await finished(f.coordinator(flow), f.group, f.owner)
    #expect(result.phase == .failed(.preparing) && result.group.confirmed.count == 1)
    #expect(await flow.created.count == 1)
    #expect(try await f.drafts.publication(for: result.group.items[1].id, owner: f.owner) == nil)
  }

}

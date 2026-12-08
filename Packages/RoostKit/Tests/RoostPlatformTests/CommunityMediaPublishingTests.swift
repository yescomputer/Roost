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

private actor CommunityMediaTestFlow: PostCreating, MediaUploadCommands, PhotoMetadataWriting {
  nonisolated var capabilities: PostCreationCapabilities {
    [.standard, .community, .communityMedia]
  }
  let ledger: SyntheticThreadPosts
  let synthetic: SyntheticPostPublisher
  private(set) var headers = 0
  private(set) var creates = 0
  private(set) var reads = 0
  private(set) var uploads = 0
  private var failedHeader = 0
  private var failRead = false
  private var loseResponse = false
  private var changedField: String?
  private var beforeClaim: (@Sendable () async throws -> Void)?
  init(root: URL) throws {
    ledger = try SyntheticThreadPosts(root: root)
    synthetic = SyntheticPostPublisher(writes: SyntheticWrites(), threads: ledger)
  }
  func configure(
    header: Int = 0, read: Bool = false, lost: Bool = false, field: String? = nil,
    beforeClaim: (@Sendable () async throws -> Void)? = nil
  ) {
    failedHeader = header
    failRead = read
    loseResponse = lost
    changedField = field
    self.beforeClaim = beforeClaim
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
    guard case .communityMedia(let target, let mediaCount) = validation else {
      throw CommunityPostingError.unavailable
    }
    try await validatePhotoVideoCommunityPublishing(
      target: target, mediaCount: mediaCount, owner: owner)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .communityMedia(let text, let target, let media):
      return try await createPhotoVideoCommunityPost(
        text: text, target: target, media: media, owner: owner,
        beforeSend: beforeSend, onDispatched: onDispatched)
    case .community:
      Issue.record("Community media cannot fall back to the text-only community form")
      throw CommunityPostingError.unavailable
    default:
      Issue.record("Community media cannot fall back to ordinary CreateTweet")
      throw PublishingError.unavailable
    }
  }
  func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
    headers += 1
    let context = try await synthetic.readCommunity(id, owner: owner)
    return CommunityPostingContext(
      owner: owner, community: context.community,
      membershipIsConfirmed: context.membershipIsConfirmed && failedHeader != headers)
  }
  func validatePhotoVideoCommunityPublishing(
    target: CommunityDraftTarget, mediaCount: Int, owner: AccountRef
  ) async throws {
    let fresh = try await readCommunity(target.id, owner: owner)
    guard target.isValid, (2...4).contains(mediaCount), fresh.owner == owner,
      fresh.community.id == target.id, fresh.membershipIsConfirmed,
      fresh.community.membershipStatus == .member
    else { throw CommunityPostingError.membershipChanged }
  }
  func createPhotoVideoCommunityPost(
    text: String, target: CommunityDraftTarget, media: [PostMediaEvidence], owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: (@Sendable () -> Void)?
  ) async throws -> PostIdentity {
    try await validatePhotoVideoCommunityPublishing(
      target: target, mediaCount: media.count, owner: owner)
    try await beforeClaim?()
    try await beforeSend()
    creates += 1
    onDispatched?()
    var actual = media
    var actualText = text
    var actualTarget = target
    var actualOwner = owner
    switch changedField {
    case "order": actual.reverse()
    case "body": actualText += " changed"
    case "community":
      actualTarget = .init(id: "other-community", name: target.name, broadcast: true)
    case "author": actualOwner = .init(id: .init(userID: "other-author"), sessionGeneration: 1)
    case "alt": actual[0] = .init(id: actual[0].id, kind: .photo, altText: "Different photograph")
    case "type":
      actual[0] = .init(id: actual[0].id, kind: .video)
      actual[1] = .init(id: actual[1].id, kind: .photo)
    default: break
    }
    let post = try await ledger.createCommunity(
      text: actualText, target: actualTarget, owner: actualOwner, media: actual)
    if loseResponse { throw URLError(.timedOut) }
    return post
  }
  func verifyPhotoVideoCommunityPost(
    _ post: PostIdentity, text: String, target: CommunityDraftTarget,
    media: [PostMediaEvidence], owner: AccountRef
  ) async throws {
    reads += 1
    if failRead { throw URLError(.timedOut) }
    let detail = try await ledger.detail(post, owner: owner)
    guard
      CommunityMediaIntent.matches(
        detail, post: post, text: text, target: target, media: media, owner: owner)
    else { throw CommunityPostingError.unconfirmed }
  }
}

@MainActor struct CommunityMediaPublishingTests {
  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let root: URL
    let draft: Draft
    func coordinator(
      _ flow: CommunityMediaTestFlow, communityCapability: Bool = true,
      publisher: (any PostCreating)? = nil
    ) throws
      -> PublishCoordinator
    {
      let uploader = MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"))
      return PublishCoordinator(
        drafts: drafts,
        attachments: AttachmentStore(root: root.appendingPathComponent("attachments")),
        uploader: uploader,
        publisher: publisher
          ?? PublishingPostDecorator(
            base: flow, capabilities: [.standard, .community, .communityMedia]),
        category: { a, _ in
          a.contentType?.hasPrefix("video/") == true ? "amplify_video" : "tweet_image"
        },
        metadata: flow, videoUploader: uploader,
        mediaPolicy: PostMediaPolicy(
          newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4,
          communityMaximum: communityCapability ? 4 : 0))
    }
  }
  private func setup(
    count: Int = 3, uploaded: Bool = true, text: String = "Colour and motion 🐦"
  ) async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(
      id: AccountID(userID: "synthetic-community-media-owner"), sessionGeneration: 1)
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
    let media = (0..<count).map { index in
      let video = index == 1
      let alt = video ? nil : "Photo \(index) 🐦"
      return DraftAttachment(
        relativePath: "source-\(index)", contentType: video ? "video/mp4" : "image/png",
        byteCount: 1,
        upload: uploaded
          ? UploadedMedia(
            mediaID: "synthetic-media-\(index)", byteCount: 1,
            sha256: String(repeating: "a", count: 64),
            uploadedAt: Date(), altText: alt.map { .confirmed($0) },
            category: video ? "amplify_video" : "tweet_image") : nil, altText: alt)
    }
    let saved = try await drafts.save(
      Draft(
        owner: owner.id,
        target: .community(
          CommunityDraftTarget(id: "600001", name: "Local group", broadcast: true)),
        text: text, attachments: media), owner: owner)
    return Fixture(owner: owner, drafts: drafts, root: root, draft: saved)
  }
  private func finished(_ coordinator: PublishCoordinator, draft: Draft, owner: AccountRef)
    async throws -> PublishTaskSnapshot
  {
    _ = try await coordinator.start(draft, owner: owner)
    for await values in await coordinator.updates(owner: owner) {
      if let value = values.first(where: { $0.id == draft.id }), !value.phase.isRunning {
        return value
      }
    }
    throw CancellationError()
  }

  @Test func basicCommunityRegistrationDoesNotEnableMixedCommunityPublishing() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    let coordinator = try f.coordinator(
      flow, publisher: PublishingPostDecorator(base: flow, capabilities: [.standard, .community]))
    await #expect(throws: PublishFailure(stage: .preparing, draft: f.draft, cause: .unavailable)) {
      try await coordinator.publish(f.draft, owner: f.owner)
    }
    #expect(await flow.uploads == 0)
    #expect(await flow.creates == 0)
    #expect(await flow.reads == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts == [f.draft])
  }

  @Test(arguments: [2, 3, 4])
  func wholeMixedIntentRequiresTwoMembershipChecksCreateACKAndIndependentFreshDetail(count: Int)
    async throws
  {
    let f = try await setup(count: count)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    let result = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    guard case .completed = result.phase else {
      Issue.record("Expected confirmed community media")
      return
    }
    #expect(result.requiresCommunityConfirmation && !result.requiresMediaConfirmation)
    #expect(await flow.headers == 2)
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    #expect(await flow.uploads == 0)
    #expect(try await f.drafts.drafts(owner: f.owner).drafts.isEmpty)
  }

  @Test func ordinaryCapabilitiesCannotGrantCommunityUploadsOrCreate() async throws {
    let f = try await setup(uploaded: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    let result = try await finished(
      f.coordinator(flow, communityCapability: false), draft: f.draft, owner: f.owner)
    #expect(result.phase == .failed(.preparing))
    #expect(await flow.headers == 0)
    #expect(await flow.uploads == 0)
    #expect(await flow.creates == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
  }

  @Test(arguments: ["", "  \n", String(repeating: "界", count: 281)])
  func unsupportedCommunityTextCannotReadMembershipUploadOrClaim(text: String) async throws {
    let f = try await setup(uploaded: false, text: text)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    let result = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    #expect(result.phase == .failed(.preparing))
    #expect(await flow.headers == 0)
    #expect(await flow.uploads == 0)
    #expect(await flow.creates == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
  }

  @Test(arguments: [1, 2])
  func membershipFailureBeforeUploadOrFinalClaimCannotCreateOrLeaveUncertainJournal(header: Int)
    async throws
  {
    let f = try await setup(uploaded: header != 1)
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    await flow.configure(header: header)
    let result = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    #expect(result.phase == .failed(.preparing))
    #expect(await flow.headers == header)
    #expect(await flow.uploads == 0)
    #expect(await flow.creates == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
  }

  @Test func unknownACKIsLockedAcrossCoordinatorRecreationWithoutGuessingOrResending() async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    await flow.configure(lost: true)
    let pending = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    #expect(pending.phase == .failed(.publishing))
    #expect(
      try await finished(f.coordinator(flow), draft: pending.draft, owner: f.owner).phase
        == .failed(.publishing))
    #expect(await flow.creates == 1)
    #expect(await flow.reads == 0)
    #expect(await flow.uploads == 0)
  }

  @Test func editedIntentImmediatelyBeforeClaimCannotSend() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    await flow.configure(beforeClaim: {
      var changed = f.draft
      changed.text = "Changed in another editor"
      _ = try await f.drafts.save(changed, owner: f.owner)
    })
    let result = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    #expect(result.phase == .failed(.preparing))
    #expect(await flow.creates == 0)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: f.owner) == nil)
  }

  @Test func supersededOwnerImmediatelyBeforeClaimCannotSend() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let flow = try CommunityMediaTestFlow(root: f.root)
    await flow.configure(beforeClaim: {
      await f.drafts.synchronize(AccountRef(id: f.owner.id, sessionGeneration: 2))
    })
    let result = try await finished(f.coordinator(flow), draft: f.draft, owner: f.owner)
    #expect(result.phase == .failed(.preparing))
    #expect(await flow.creates == 0)
    let current = AccountRef(id: f.owner.id, sessionGeneration: 2)
    #expect(try await f.drafts.publication(for: f.draft.id, owner: current) == nil)
  }
}

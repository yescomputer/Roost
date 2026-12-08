import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostTestSupport
import Testing

@testable import RoostUI

/// Tagged photos, X GIFs and Post Video: write phases, intent confirmation, and the local
/// records a cleanup may touch.
@Suite(.timeLimit(.minutes(1))) @MainActor struct IntentPublishingTests {
  private let owner = AccountRef(id: AccountID(userID: "900001"), sessionGeneration: 1)

  private func setup() async throws -> (DraftStore, AttachmentStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let database = try await PersistenceActor.open(
      url: root.appendingPathComponent("drafts.store"))
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return (DraftStore(persistence: database), AttachmentStore(root: root), root)
  }

  private func coordinator(
    _ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL,
    _ intents: any PostCreating
  ) throws -> PublishCoordinator {
    PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: intents,
      category: { _, _ in nil })
  }

  private func photo(_ attachments: AttachmentStore, _ root: URL) throws -> DraftAttachment {
    let url = root.appendingPathComponent("picked-\(UUID().uuidString).png")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 3, count: 32).write(to: url)
    return try attachments.importFile(from: url, owner: owner.id, contentType: "image/png")
  }

  // MARK: - F01: a cleanup deletes only files no other row references

  @Test func deletingADraftKeepsAFileAnotherDraftStillReferences() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let shared = try photo(attachments, root)
    let file = try attachments.url(for: shared, owner: owner.id)
    let keep = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "keep", attachments: [shared]),
      owner: owner)
    let remove = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "remove", attachments: [shared]),
      owner: owner)
    let files = try await drafts.delete(
      remove.id, revision: try #require(remove.revision), owner: owner)
    #expect(files.isEmpty, "the shared file is still referenced")
    #expect(FileManager.default.fileExists(atPath: file.path))
    let after = try await drafts.drafts(owner: owner)
    #expect(after.drafts.map(\.id) == [keep.id])

    // Once the last reference goes, the file is returned for deletion.
    let last = try await drafts.delete(
      keep.id, revision: try #require(keep.revision), owner: owner)
    #expect(last.map(\.id) == [shared.id])
  }

  // MARK: - F02: a removed source video stays removed; a thread keeps it

  @Test func removingTheSourceVideoSurvivesSaveAndColdRead() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
        username: "someone"))
    var draft = Draft(owner: owner.id, target: .newPost, text: "source")
    draft.videoSource = source
    let saved = try await drafts.save(draft, owner: owner)
    let composer = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments)
    composer.removeVideoSource()
    #expect(await composer.save())
    let read = try await drafts.drafts(owner: owner)
    #expect(read.drafts.first { $0.id == saved.id }?.videoSource == nil)
  }

  @Test func aCommentlessSourceDraftSaves() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let composer = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    composer.attachVideoSource(
      try #require(
        DraftVideoSource(
          post: PostIdentity(postID: "123"), author: UserIdentity(userID: "456"),
          username: "someone")))
    composer.text = ""
    #expect(composer.canSave)
    #expect(await composer.save())
    let read = try await drafts.drafts(owner: owner)
    #expect(read.drafts.first?.videoSource?.post.postID == "123")
  }

  // MARK: - F03 / F05: intent phases and recovery

  @Test func aFailureBeforeDispatchLeavesNoUnknownReceipt() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.failure(PublishingError.unavailable)], verifies: [])
    let publishing = try coordinator(drafts, attachments, root, stub)
    let attachment = try photo(attachments, root)
    var draft = Draft(owner: owner.id, target: .newPost, text: "tagged")
    draft.attachments = [attachment]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    let saved = try await drafts.save(draft, owner: owner)
    await #expect(throws: PublishFailure.self) {
      try await publishing.publish(saved, owner: owner)
    }
    let receipt = try await drafts.publication(for: saved.id, owner: owner)
    #expect(receipt == nil)
    // The draft is still editable and can be retried.
    let remaining = try await drafts.drafts(owner: owner)
    #expect(remaining.drafts.contains { $0.id == saved.id })
  }

  @Test func aCompleteRefusalKeepsXSCodesAndLeavesTheDraftEditable() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let refusal = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
        credentialRevision: 1, partialData: false))
    let stub = IntentStub(creates: [.failure(refusal)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let attachment = try photo(attachments, root)
    var draft = Draft(owner: owner.id, target: .newPost, text: "gif")
    draft.attachments = [attachment]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    let saved = try await drafts.save(draft, owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a refusal must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .publishing)
      #expect(failure.cause == .serviceRejection)
      #expect(failure.refusalCodes == [186])
    }
    let receipt = try await drafts.publication(for: saved.id, owner: owner)
    #expect(receipt == nil)
  }

  @Test func aPartialAnswerWithAnAcknowledgementIsUnknownAndKeepsItsReceipt() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let partial = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
        credentialRevision: 1, partialData: true))
    let stub = IntentStub(
      creates: [.failure(partial)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let draft = try await taggedDraft(drafts, attachments, root)
    let saved = try await drafts.save(draft, owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a partial answer must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .publishing)
      #expect(failure.refusalCodes.isEmpty, "a partial answer is not a complete refusal")
      #expect(failure.dispatched)
      #expect(failure.draft.revision == saved.revision, "the stored intent is unchanged")
    }
    #expect(try await drafts.publication(for: saved.id, owner: owner) != nil)
  }

  @Test func aMalformedErrorListIsUnknownAndKeepsItsReceipt() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let malformed = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: nil), ServiceError(code: 186)], decodeIssues: [],
        authMode: .cookie, credentialRevision: 1, partialData: false))
    let stub = IntentStub(
      creates: [.failure(malformed)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a malformed error list must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.refusalCodes.isEmpty)
      #expect(failure.dispatched)
    }
    let receipt = try await drafts.publication(for: saved.id, owner: owner)
    #expect(receipt != nil)
  }

  @Test func aCancelAfterDispatchIsUnknownRatherThanUnsent() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.failure(CancellationError())], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a cancelled dispatched attempt must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.dispatched)
      #expect(failure.stage == .publishing)
    } catch {
      Issue.record("unexpected error \(error)")
    }
    #expect(try await drafts.publication(for: saved.id, owner: owner) != nil)
  }

  @Test func aCompleteRefusalReturnsTheStoredDraftSoEditingCanContinue() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let refusal = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
        credentialRevision: 1, partialData: false))
    let stub = IntentStub(creates: [.failure(refusal)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    var failure: PublishFailure?
    do { _ = try await publishing.publish(saved, owner: owner) } catch let value as PublishFailure {
      failure = value
    }
    let reported = try #require(failure)
    #expect(reported.refusalCodes == [186])
    let cold = try #require(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id })
    #expect(reported.draft.revision == cold.revision)
    #expect(try await drafts.publication(for: saved.id, owner: owner) == nil)
  }

  private func taggedDraft(
    _ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL
  ) async throws -> Draft {
    var draft = Draft(owner: owner.id, target: .newPost, text: "tagged")
    draft.attachments = [try photo(attachments, root)]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    return draft
  }

  /// F05(1): a complete refusal is editable again, and an explicit new publish starts a new
  /// attempt instead of returning the failed job.
  @Test func anExplicitPublishAfterARefusalCreatesAgain() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let refusal = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
        credentialRevision: 1, partialData: false))
    let stub = IntentStub(
      creates: [.failure(refusal), .success(PostIdentity(postID: "second"))],
      verifies: [true], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    await #expect(throws: PublishFailure.self) {
      try await publishing.publish(saved, owner: owner)
    }
    let afterRefusal = try #require(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id })
    let post = try await publishing.publish(afterRefusal, owner: owner)
    #expect(post == PostIdentity(postID: "second"))
    #expect(await stub.createCalls == 2)
  }

  /// The same path through the editor: a refusal unlocks it and the next tap creates.
  @Test func theEditorPublishesAgainAfterARefusal() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let refusal = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 200, transportFailure: nil,
        serviceErrors: [ServiceError(code: 186)], decodeIssues: [], authMode: .cookie,
        credentialRevision: 1, partialData: false))
    let stub = IntentStub(
      creates: [.failure(refusal), .success(PostIdentity(postID: "second"))],
      verifies: [true], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    let model = ComposerModel(
      owner: owner, draft: saved, drafts: drafts, attachments: attachments,
      publishing: publishing)
    await model.refreshPublication()
    #expect(await model.post() == false)
    #expect(model.canPost, "a refusal leaves the editor editable")
    #expect(await model.post())
    #expect(await stub.createCalls == 2)
  }

  /// F05(3): a material failure that carries an HTTP envelope still never became a write.
  @Test func aMaterialAnswerBeforeTheWriteIsNotDispatched() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let materialFailure = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: 403, transportFailure: nil, serviceErrors: [ServiceError(code: 353)],
        decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false))
    let stub = IntentStub(creates: [.failure(materialFailure)], verifies: [])
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a material failure must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(!failure.dispatched)
      #expect(failure.stage == .preparing)
      #expect(failure.refusalCodes.isEmpty, "a material answer is not a write refusal")
      #expect(failure.cause == .unavailable)
    }
    #expect(try await drafts.publication(for: saved.id, owner: owner) == nil)
  }

  /// F05(4): a progress failure before the write releases the claim.
  @Test func aProgressFailureBeforeTheWriteLeavesNoReceipt() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.success(PostIdentity(postID: "never"))], verifies: [])
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await drafts.save(
      try await taggedDraft(drafts, attachments, root), owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner) { progress in
        if progress.stage == .publishing { throw CancellationError() }
      }
      Issue.record("a cancelled pre-write attempt must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(!failure.dispatched)
      #expect(failure.stage == .preparing)
    }
    #expect(await stub.createCalls == 0)
    #expect(try await drafts.publication(for: saved.id, owner: owner) == nil)
  }

  @Test func anUnansweredDispatchedAttemptKeepsItsReceipt() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let timeout = RequestFailure.envelope(
      ErrorEnvelope(
        transportStatus: nil, transportFailure: .timeout, serviceErrors: [], decodeIssues: [],
        authMode: .cookie, credentialRevision: 1, partialData: false))
    let stub = IntentStub(creates: [.failure(timeout)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let attachment = try photo(attachments, root)
    var draft = Draft(owner: owner.id, target: .newPost, text: "tagged")
    draft.attachments = [attachment]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    let saved = try await drafts.save(draft, owner: owner)
    await #expect(throws: PublishFailure.self) {
      try await publishing.publish(saved, owner: owner)
    }
    let receipt = try #require(try await drafts.publication(for: saved.id, owner: owner))
    #expect(receipt.post == nil, "an unanswered attempt stays unknown, never confirmed")
    #expect(await stub.createCalls == 1)
  }
}

// MARK: - Stubs

actor IntentStub: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.intent] }
  private var creates: [Result<PostIdentity, any Error>]
  private var verifies: [Bool]
  private let dispatchesBeforeFailure: Bool
  private(set) var createCalls = 0
  private(set) var verifyCalls = 0
  private var verifyError: (any Error)?
  func setVerifyError(_ error: any Error) { verifyError = error }

  init(
    creates: [Result<PostIdentity, any Error>], verifies: [Bool],
    dispatchesBeforeFailure: Bool = false
  ) {
    self.creates = creates
    self.verifies = verifies
    self.dispatchesBeforeFailure = dispatchesBeforeFailure
  }

  func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
    switch validation {
    case .intent, .intentTargets: return
    default: throw PublishingError.unavailable
    }
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .intent = request else { throw PublishingError.unavailable }
    createCalls += 1
    let next = creates.removeFirst()
    switch next {
    case .success(let post):
      try await beforeSend()
      return post
    case .failure(let error):
      if dispatchesBeforeFailure {
        try await beforeSend()
        onDispatched()
      }
      throw error
    }
  }

}

/// F06 and F10: the confirmation needs the GIF description, and a source video is checked again
/// against what the detail states.
@Suite(.timeLimit(.minutes(1))) @MainActor struct IntentMatchTests {
  private let owner = AccountRef(id: AccountID(userID: "900002"), sessionGeneration: 1)

  private func detail(
    media: [JSONValue], authorProtected: Bool = false
  ) throws -> ThreadPostDetail {
    let post = "post-1"
    let tweet: JSONValue = .object([
      "__typename": .string("Tweet"), "rest_id": .string(post),
      "core": .object([
        "user_results": .object([
          "result": .object([
            "rest_id": .string("author-1"),
            "privacy": .object(["protected": .bool(authorProtected)]),
          ])
        ])
      ]),
      "legacy": .object([
        "id_str": .string(post), "user_id_str": .string("author-1"),
        "conversation_id_str": .string(post), "full_text": .string("SYNTHETIC"),
        "is_quote_status": .bool(false),
        "extended_entities": .object(["media": .array(media)]),
      ]),
    ])
    let data: JSONValue = .object([
      "instructions": .array([
        .object([
          "entries": .array([
            .object([
              "content": .object([
                "itemContent": .object(["tweet_results": .object(["result": tweet])])
              ])
            ])
          ])
        ])
      ])
    ])
    return try ThreadPostDetail.decode(
      data, timelinePath: [], post: PostIdentity(postID: post))
  }

  private func gifMedia(alt: String?) -> JSONValue {
    var media: [String: JSONValue] = [
      "id_str": .string("gif-1"), "type": .string("animated_gif"),
      "media_url_https": .string("https://pbs.twimg.com/tweet_video_thumb/x.jpg"),
    ]
    if let alt { media["ext_alt_text"] = .string(alt) }
    return .object(media)
  }

  @Test func aGifOnlyMatchesWhenTheDetailStatesTheSameDescription() throws {
    let evidence = [
      PostMediaEvidence(id: "gif-1", kind: .animatedGIF, altText: "Alpha GIF")
    ]
    let matching = try detail(media: [gifMedia(alt: "Alpha GIF")])
    #expect(
      IntentPostIntent.matches(
        matching, intent: .remoteGif, post: PostIdentity(postID: "post-1"), text: "SYNTHETIC",
        media: evidence, videoSource: nil,
        author: UserIdentity(userID: "author-1")))
    let different = try detail(media: [gifMedia(alt: "Other")])
    #expect(
      !IntentPostIntent.matches(
        different, intent: .remoteGif, post: PostIdentity(postID: "post-1"), text: "SYNTHETIC",
        media: evidence, videoSource: nil, author: UserIdentity(userID: "author-1")))
    let absent = try detail(media: [gifMedia(alt: nil)])
    #expect(
      !IntentPostIntent.matches(
        absent, intent: .remoteGif, post: PostIdentity(postID: "post-1"), text: "SYNTHETIC",
        media: evidence, videoSource: nil, author: UserIdentity(userID: "author-1")))
  }

  @Test func aSourceVideoMustBePublicAnotherAccountsSingleVideo() async throws {
    let source = try #require(
      DraftVideoSource(
        post: PostIdentity(postID: "post-1"), author: UserIdentity(userID: "author-1"),
        username: "author"))
    let video = try detail(media: [
      .object([
        "id_str": .string("video-1"), "type": .string("video"),
        "media_url_https": .string("https://pbs.twimg.com/x.jpg"),
      ])
    ])
    let publicVerifier = FixedVerifier(detail: video)
    try await LivePostPublisher.validateSourcePost(
      source, owner: owner, verifier: publicVerifier)
    let protected = try detail(
      media: [
        .object([
          "id_str": .string("video-1"), "type": .string("video"),
          "media_url_https": .string("https://pbs.twimg.com/x.jpg"),
        ])
      ], authorProtected: true)
    await #expect(throws: PublishingError.self) {
      try await LivePostPublisher.validateSourcePost(
        source, owner: owner, verifier: FixedVerifier(detail: protected))
    }
    // The account's own post is never a source.
    await #expect(throws: PublishingError.self) {
      try await LivePostPublisher.validateSourcePost(
        source, owner: AccountRef(id: AccountID(userID: "author-1"), sessionGeneration: 1),
        verifier: FixedVerifier(detail: video))
    }
  }

  @Test func aGifPagingCycleEnds() async throws {
    let page = GifPage(
      items: [
        try #require(
          GifCandidate(
            assetID: "alpha", provider: .giphy, altText: "Alpha",
            previewURL: try #require(
              URL(string: "https://media3.giphy.com/media/v1.synthetic/alpha/giphy.gif")),
            thumbnailURL: nil, width: 1, height: 1))
      ],
      nextCursor: "B")
    let second = GifPage(items: page.items, nextCursor: "A")
    let source = CycleGifs(pages: [page, second])
    let model = GifSearchModel(source: source, owner: owner, clock: ImmediateCycleClock())
    model.search("coffee")
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while model.nextCursor != nil, clock.now < deadline {
      await model.loadMore()
    }
    #expect(!model.canLoadMore, "the A → B → A cursor cycle ends paging")
    #expect(await source.calls < 6)
  }
}

private struct FixedVerifier: ThreadPostVerifying {
  let detail: ThreadPostDetail
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail { detail }
}

private actor CycleGifs: GifSearching {
  private var pages: [GifPage]
  private(set) var calls = 0
  init(pages: [GifPage]) { self.pages = pages }
  func category(_ category: GifCategory, owner: AccountRef) async throws -> GifPage {
    GifPage(items: [], nextCursor: nil)
  }
  func search(_ query: String, cursor: String?, owner: AccountRef) async throws -> GifPage {
    calls += 1
    if calls == 1 { return pages[0] }
    return pages.count > 1 ? pages[1] : GifPage(items: [], nextCursor: nil)
  }
}

private actor ImmediateCycleClock: RequestClock {
  func now() -> Duration { .zero }
  func sleep(for duration: Duration) {}
}

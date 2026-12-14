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
@Suite(.timeLimit(.minutes(1))) @MainActor struct IntentPublishingTests: IntentPublishingSuite {
  let owner = AccountRef(id: AccountID(userID: "900001"), sessionGeneration: 1)
  let photoFill: (byte: UInt8, count: Int) = (3, 32)

  /// X's complete answer refusing the write with code 186.
  static let refusal = envelope(serviceErrors: [ServiceError(code: 186)])

  nonisolated static func envelope(
    status: Int? = 200, transport: TransportFailure? = nil, serviceErrors: [ServiceError] = [],
    partialData: Bool = false
  ) -> RequestFailure {
    .envelope(
      ErrorEnvelope(
        transportStatus: status, transportFailure: transport, serviceErrors: serviceErrors,
        decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: partialData))
  }

  enum PreDispatchFailure: String, Sendable, CaseIterable {
    case unavailable, materialAnswer
    var error: any Error {
      switch self {
      case .unavailable: PublishingError.unavailable
      case .materialAnswer:
        IntentPublishingTests.envelope(status: 403, serviceErrors: [ServiceError(code: 353)])
      }
    }
  }

  enum UnknownAnswer: String, Sendable, CaseIterable {
    case partial, malformed, cancelled, timeout
    var error: any Error {
      switch self {
      case .partial:
        IntentPublishingTests.envelope(serviceErrors: [ServiceError(code: 186)], partialData: true)
      case .malformed:
        IntentPublishingTests.envelope(
          serviceErrors: [ServiceError(code: nil), ServiceError(code: 186)])
      case .cancelled: CancellationError()
      case .timeout: IntentPublishingTests.envelope(status: nil, transport: .timeout)
      }
    }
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

  /// Failures that never became a write, including a material answer that carries an HTTP
  /// envelope, leave no receipt and keep the draft editable.
  @Test(arguments: PreDispatchFailure.allCases)
  func aFailureBeforeDispatchLeavesNoUnknownReceipt(_ mode: PreDispatchFailure) async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(creates: [.failure(mode.error)], verifies: [])
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await tagged(drafts, attachments, root)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a failure before the write must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(!failure.dispatched)
      #expect(failure.stage == .preparing)
      #expect(failure.refusalCodes.isEmpty, "an answer before the write is not a write refusal")
      #expect(failure.cause == .unavailable)
    }
    #expect(try await drafts.publication(for: saved.id, owner: owner) == nil)
    // The draft is still editable and can be retried.
    let remaining = try await drafts.drafts(owner: owner)
    #expect(remaining.drafts.contains { $0.id == saved.id })
  }

  /// F05(1): a complete refusal keeps X's codes, returns the stored draft so editing can continue,
  /// and an explicit new publish starts a new attempt instead of returning the failed job.
  @Test func aCompleteRefusalKeepsXSCodesAndAnExplicitPublishCreatesAgain() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.failure(Self.refusal), .success(PostIdentity(postID: "second"))],
      verifies: [true], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await tagged(drafts, attachments, root)
    var failure: PublishFailure?
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a refusal must not be reported as success")
    } catch let value as PublishFailure {
      failure = value
    }
    let reported = try #require(failure)
    #expect(reported.stage == .publishing)
    #expect(reported.cause == .serviceRejection)
    #expect(reported.refusalCodes == [186])
    #expect(try await drafts.publication(for: saved.id, owner: owner) == nil)
    let afterRefusal = try #require(
      try await drafts.drafts(owner: owner).drafts.first { $0.id == saved.id })
    #expect(reported.draft.revision == afterRefusal.revision)
    let post = try await publishing.publish(afterRefusal, owner: owner)
    #expect(post == PostIdentity(postID: "second"))
    #expect(await stub.createCalls == 2)
  }

  /// A dispatched write whose answer is partial, malformed, cancelled or missing is an unknown
  /// outcome: never a refusal, never unsent, and its receipt stays without a post.
  @Test(arguments: UnknownAnswer.allCases)
  func aDispatchedAttemptWithoutACompleteAnswerKeepsItsReceipt(_ mode: UnknownAnswer)
    async throws
  {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.failure(mode.error)], verifies: [], dispatchesBeforeFailure: true)
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await tagged(drafts, attachments, root)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("an unknown outcome must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .publishing)
      #expect(failure.refusalCodes.isEmpty, "only a complete answer is a refusal")
      #expect(failure.dispatched)
      #expect(failure.draft.revision == saved.revision, "the stored intent is unchanged")
    }
    let receipt = try #require(try await drafts.publication(for: saved.id, owner: owner))
    #expect(receipt.post == nil, "an unanswered attempt stays unknown, never confirmed")
    #expect(await stub.createCalls == 1)
  }

  /// The same path through the editor: a refusal unlocks it and the next tap creates.
  @Test func theEditorPublishesAgainAfterARefusal() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.failure(Self.refusal), .success(PostIdentity(postID: "second"))],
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
    let model = GifSearchModel(source: source, owner: owner, clock: ImmediateRequestClock())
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

import Foundation
import RoostContracts
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostProtocol
import Synchronization
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostNetworking
@testable import RoostPlatform

/// The real publish path, one transaction per failure stage: the same classification for
/// plain, mixed and linked creates, and the acknowledgement's ownership. Only the transport and
/// credential material are synthetic.
@MainActor @Suite(.timeLimit(.minutes(2))) struct PublishDispatchStageTests {
  // MARK: - Fixture

  private actor Secrets: SecretStore {
    private var records: [SecretKey: Data] = [:]
    func read(_ key: SecretKey) -> Data? { records[key] }
    func replace(_ key: SecretKey, expected: Data?, value: Data?) throws {
      guard records[key] == expected else { throw SecretStoreError.changed }
      records[key] = value
    }
  }

  @MainActor private final class WebContexts: WebContextStore {
    var contexts: Set<UUID> = []
    func identifiers() -> [UUID] { Array(contexts) }
    func remove(_ contextID: UUID) { contexts.remove(contextID) }
  }

  private struct Gate: EndpointExecutionGate {
    func validate(_ endpoint: PipelineEndpoint) throws {}
  }

  private actor Transport: HTTPTransport {
    enum Behaviour: Sendable {
      case acknowledge
      case choiceImageAcknowledge(cardURI: String)
      case challenged
      case transportFailure(TransportFailure)
      case refusal(code: Int)
      case serverError(status: Int)
    }
    var behaviour: Behaviour
    let detail: Data?
    private(set) var posts = 0
    private(set) var requests: [URLRequest] = []
    var afterPost: @Sendable () async -> Void = {}

    init(_ behaviour: Behaviour, detail: Data? = nil) {
      self.behaviour = behaviour
      self.detail = detail
    }
    func set(_ value: Behaviour) { behaviour = value }
    func setAfterPost(_ action: @escaping @Sendable () async -> Void) { afterPost = action }

    func send(_ request: URLRequest, maximumBytes: Int) async throws -> NetworkResponse {
      requests.append(request)
      let url = try #require(request.url)
      let isPost = request.httpMethod == "POST"
      if isPost { posts += 1 }
      let body: Data
      let status: Int
      var headers: [String: String] = [:]
      if !isPost, request.url?.path.contains("TweetDetail") == true, let detail {
        body = detail
        status = 200
      } else {
        switch behaviour {
        case .acknowledge:
          body = Data(
            #"{"data":{"create_tweet":{"tweet_results":{"result":{"rest_id":"synthetic-post"}}}}}"#
              .utf8)
          status = 200
        case .choiceImageAcknowledge(let cardURI):
          body = Data(
            #"{"data":{"create_tweet":{"tweet_results":{"result":{"rest_id":"synthetic-image-poll","card":{"legacy":{"url":"\#(cardURI)"}}}}}}}"#
              .utf8)
          status = 200
        case .challenged:
          headers["cf-mitigated"] = "challenge"
          body = Data("<html>Just a moment...</html>".utf8)
          status = 403
        case .refusal(let code):
          body = Data(
            #"{"errors":[{"code":\#(code),"message":"Synthetic refusal"}]}"#.utf8)
          status = 200
        case .serverError(let value):
          body = Data(#"{"errors":[{"code":324,"message":"Synthetic"}]}"#.utf8)
          status = value
        case .transportFailure(let failure):
          throw RequestFailure.envelope(
            ErrorEnvelope(
              transportStatus: nil, transportFailure: failure, serviceErrors: [],
              decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false))
        }
      }
      if isPost { await afterPost() }
      return NetworkResponse(url: url, status: status, headers: headers, body: body)
    }

    func upload(
      _ request: URLRequest, fromFile file: URL, maximumBytes: Int,
      progress: (@Sendable (Int64) -> Void)? = nil
    ) async throws
      -> NetworkResponse
    {
      try await send(request, maximumBytes: maximumBytes)
    }
  }

  enum PublishQueue: Sendable { case none, plain, threadMixed }

  private final class Material: WebClientMaterialProviding, Sendable {
    private let failure: Mutex<(any Error & Sendable)?>
    private let count = Mutex(0)
    init(_ failure: (any Error & Sendable)? = nil) { self.failure = Mutex(failure) }
    var calls: Int { count.withLock { $0 } }
    func material(for owner: AccountRef, profile: BrowserProfile) async throws -> WebClientMaterial
    {
      count.withLock { $0 += 1 }
      if let failure = failure.withLock({ $0 }) { throw failure }
      return WebClientMaterial(
        bearer: "SYNTHETIC-WEB", sessionUserID: owner.id.userID,
        scriptURL: URL(string: "https://abs.twimg.com/responsive-web/client-web/main.0a.js")!)
    }
    func discard(_ account: AccountID) async {}
  }

  private final class Transactions: TransactionIDGenerating, Sendable {
    enum Mode: Sendable { case ok, unavailable, offline, invalid }
    private let mode = Mutex<Mode>(.ok)
    func next(_ value: Mode) { mode.withLock { $0 = value } }
    func material(for owner: AccountRef, profile: BrowserProfile) -> String { "SYNTHETIC" }
    func transactionID(method: String, path: String, material: String) throws -> String {
      let current = mode.withLock { value in
        defer { value = .ok }
        return value
      }
      switch current {
      case .ok: return "SYNTHETIC-TRANSACTION"
      case .unavailable: throw PublishingError.unavailable
      case .offline: throw URLError(.notConnectedToInternet)
      case .invalid: return ""
      }
    }
  }

  /// Cancels the running task right after the real live publisher returns its ACK for the
  /// chosen queue, so the acknowledgement rule can be tested without guessing from an error.
  private struct CancelAfterACKPublisher: PostCreating {
    let base: any PostCreating
    let queue: PublishQueue
    var capabilities: PostCreationCapabilities { base.capabilities }

    func validate(_ validation: PostCreationValidation, owner: AccountRef) async throws {
      try await base.validate(validation, owner: owner)
    }

    func create(
      _ request: PostCreation, owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> PostIdentity {
      let post = try await base.create(
        request, owner: owner, beforeSend: beforeSend, onDispatched: onDispatched)
      switch (queue, request) {
      case (.plain, .standard), (.threadMixed, .mixedMediaThreadItem):
        unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
      default:
        break
      }
      return post
    }

    func readCommunity(_ id: String, owner: AccountRef) async throws -> CommunityPostingContext {
      try await base.readCommunity(id, owner: owner)
    }
  }

  @MainActor private struct Fixture {
    let service: AccountService
    let contexts: WebContexts
    let owner: AccountRef
    let store: PersistenceActor
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let attachments: AttachmentStore
    let root: URL
    let pipeline: RequestPipeline
    let transactions: BrowserMaterialCache<Transactions>
    let transactionGenerator: Transactions
    let transport: Transport

    static func make(_ behaviour: Transport.Behaviour, detail: Data? = nil) async throws
      -> Fixture
    {
      let contexts = WebContexts()
      let store = try await PersistenceActor.open(inMemory: true)
      let service = AccountService(
        persistence: store,
        vault: CredentialVault(store: Secrets()),
        pointer: ActiveAccountPointer.inMemory(), webContexts: contexts,
        ownsAllWebContexts: false)
      try await service.start()
      let lease = try await service.beginLogin(target: nil)
      contexts.contexts.insert(lease.contextID)
      let candidate = try WebIdentity.candidate(
        cookies: [
          CookieRecord(name: "auth_token", value: "SYNTHETIC", domain: ".x.com"),
          CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF", domain: ".x.com"),
          CookieRecord(name: "twid", value: "u%3D100001", domain: ".x.com"),
        ],
        profile: BrowserProfile(
          userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        at: #require(URL(string: "https://x.com/home")))
      try await service.completeLogin(candidate, lease: lease)
      let owner = try #require(
        service.current?.accounts.first { $0.id == AccountID(userID: "100001") }?.reference)
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let clock = MonotonicRequestClock()
      let transport = Transport(behaviour, detail: detail)
      let transactions = Transactions()
      let pipeline = RequestPipeline(
        transport: transport,
        scheduler: try RequestScheduler(maximumRequests: 100, maximumPerOrigin: 20, clock: clock),
        clock: clock, gate: Gate(), random: { 0.5 })
      return Fixture(
        service: service, contexts: contexts, owner: owner,
        store: store, drafts: DraftStore(persistence: store),
        threads: ThreadDraftStore(persistence: store),
        attachments: AttachmentStore(root: root),
        root: root, pipeline: pipeline,
        transactions: BrowserMaterialCache(generator: transactions),
        transactionGenerator: transactions, transport: transport)
    }

    func coordinator(_ materialFailure: (any Error & Sendable)? = nil) -> PublishCoordinator {
      coordinator(material: Material(materialFailure))
    }

    /// `cancelAfterACK` wraps only the create the test exercises; the underlying call is the
    /// real live publisher and pipeline.
    func coordinator(material: Material, cancelAfterACK: PublishQueue = .none) -> PublishCoordinator
    {
      let publisher = LivePostPublisher(
        context: LiveRequestContext(
          service: service, pipeline: pipeline, challenges: ChallengeCoordinator(),
          webClient: material, transactions: transactions),
        catalog: ReviewedPublishingCatalog())
      let uploader = MediaUploader(
        commands: NoUploads(), policy: try! ProcessingWaitPolicy(), scratch: root)
      let wrapped: any PostCreating =
        cancelAfterACK == .none
        ? publisher
        : CancelAfterACKPublisher(base: publisher, queue: cancelAfterACK)
      return PublishCoordinator(
        drafts: drafts, attachments: attachments, uploader: uploader,
        publisher: wrapped,
        category: { attachment, _ in
          attachment.contentType?.hasPrefix("video") == true ? "amplify_video" : "tweet_image"
        },
        animatedUploader: uploader, videoUploader: uploader, threadDrafts: threads,
        mediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4),
        threadMediaPolicy: PostMediaPolicy(newPostMaximum: 4, replyMaximum: 4, quoteMaximum: 4))
    }

    func replaceSession() async throws {
      let lease = try await service.beginLogin(target: owner.id)
      contexts.contexts.insert(lease.contextID)
      let candidate = try WebIdentity.candidate(
        cookies: [
          CookieRecord(name: "auth_token", value: "SYNTHETIC-2", domain: ".x.com"),
          CookieRecord(name: "ct0", value: "SYNTHETIC-CSRF-2", domain: ".x.com"),
          CookieRecord(name: "twid", value: "u%3D100001", domain: ".x.com"),
        ],
        profile: BrowserProfile(
          userAgent: "SYNTHETIC-WebKit/1", acceptLanguage: "en", source: .runtime),
        at: #require(URL(string: "https://x.com/home")))
      try await service.completeLogin(candidate, lease: lease)
    }

    func clean() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private struct NoUploads: MediaUploadCommands {
    func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
      async throws -> String
    {
      throw PublishingError.unavailable
    }
    func append(
      mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
      progress: (@Sendable (Int) -> Void)? = nil
    )
      async throws
    {
      throw PublishingError.unavailable
    }
    func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
      -> ProcessingState
    {
      throw PublishingError.unavailable
    }
    func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
      throw PublishingError.unavailable
    }
  }

  private func failure(_ body: () async throws -> PostIdentity) async -> PublishFailure? {
    do {
      _ = try await body()
      return nil
    } catch let value as PublishFailure {
      return value
    } catch {
      return nil
    }
  }

  // MARK: - Plain post

  /// Guards the plain path's material stage: a failure before the write must leave no claim.
  @Test func plainPostMaterialFailureLeavesNoClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure {
      try await f.coordinator(URLError(.notConnectedToInternet)).publish(saved, owner: f.owner)
    }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(reported.cause == .offline)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// Guards the plain path's write stage: a timeout is an unknown outcome with its claim kept.
  @Test func plainPostTransportTimeoutKeepsClaimAndReportsDispatched() async throws {
    let f = try await Fixture.make(.transportFailure(.timeout))
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result)
    #expect(reported.stage == .publishing)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) != nil)
  }

  /// Guards the plain path's refusal: X's codes are kept and the claim is released.
  @Test func plainPostCompleteRefusalKeepsCodesAndReleasesClaim() async throws {
    let f = try await Fixture.make(.refusal(code: 186))
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result)
    #expect(reported.refusalCodes == [186])
    #expect(reported.dispatched)
    #expect(reported.cause == .serviceRejection)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// Guards the acknowledgement's ownership: X accepted the post, but the claim disappears
  /// before its ACK can be stored, so the run stays unconfirmed — never success, never a clean
  /// pre-write failure.
  @Test func plainPostLostAcknowledgementIsUnconfirmed() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let fixture = f
    await f.transport.setAfterPost {
      guard let receipt = try? await fixture.drafts.publication(for: saved.id, owner: fixture.owner)
      else { return }
      _ = try? await fixture.drafts.abandonPublication(
        saved.id, attempt: receipt.attempt, owner: fixture.owner)
    }
    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result, "an ACK that cannot be stored is not a success")
    #expect(reported.dispatched)
    #expect(reported.stage == .verifying)
    #expect(await f.transport.posts == 1)
  }

  /// A progress observer that throws after the claim exists must not send, and must leave the
  /// draft editable.
  @Test func plainPostProgressFailureBeforeCreateLeavesNoClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    struct Observer: Error {}
    let result = await failure {
      try await f.coordinator().publish(
        saved, owner: f.owner,
        progress: { progress in
          if progress.stage == .publishing { throw Observer() }
        })
    }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// A failure to build the transaction header happens before the write: no claim, no POST.
  @Test func plainPostTransactionFailureLeavesNoClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    f.transactionGenerator.next(.unavailable)
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  // MARK: - Targeted mixed

  /// Guards the mixed quote path's write stage: it must report its own dispatch signal.
  @Test func mixedQuoteTransportTimeoutReportsDispatched() async throws {
    let detail = Data(
      #"{"data":{"threaded_conversation_with_injections_v2":{"instructions":[{"entries":[{"content":{"itemContent":{"tweet_results":{"result":{"__typename":"Tweet","rest_id":"2100000000000000001","core":{"user_results":{"result":{"rest_id":"200002"}}},"legacy":{"id_str":"2100000000000000001","user_id_str":"200002","is_quote_status":false,"conversation_id_str":"2100000000000000001","full_text":"Parent","entities":{"media":[],"urls":[]},"extended_entities":{"media":[]}}}}}}}]}]}}}"#
        .utf8)
    let f = try await Fixture.make(.transportFailure(.timeout), detail: detail)
    defer { f.clean() }
    var draft = Draft(
      owner: f.owner.id, target: .quote(PostIdentity(postID: "2100000000000000001")),
      text: "Synthetic mixed quote")
    draft.attachments = [
      upload("photo-1", "image/png"), upload("video-1", "video/mp4"),
    ]
    let saved = try await f.drafts.save(draft, owner: f.owner)

    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result)

    #expect(reported.dispatched, "the mixed create reported its transport hand-off")
    #expect(reported.stage == .publishing)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) != nil)
  }

  private func upload(_ id: String, _ type: String) -> DraftAttachment {
    DraftAttachment(
      relativePath: id + (type.hasPrefix("video") ? ".mp4" : ".png"), contentType: type,
      byteCount: 8,
      upload: UploadedMedia(
        mediaID: id, byteCount: 8, sha256: String(repeating: "a", count: 64),
        uploadedAt: Date(), category: type.hasPrefix("video") ? "amplify_video" : "tweet_image"))
  }

  // MARK: - Linked thread item

  /// Guards the linked item's pre-write failure end to end: the item must really reach the
  /// credential stage and its claim, then be released and editable again.
  @Test func threadItemMaterialFailureReleasesItsClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let material = Material(URLError(.notConnectedToInternet))
    let group = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "First"),
          Draft(owner: f.owner.id, target: .newPost, text: "Second"),
        ]), owner: f.owner)
    let grant = try await f.threads.begin(group, owner: f.owner)
    let item = try #require(group.items.first)
    let coordinator = f.coordinator(material: material)
    let result = await failure {
      try await coordinator.publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(material.calls > 0, "the create must reach the credential stage, not the guard")
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: item.id, owner: f.owner) == nil)
    // The released item is the next one again: it can be published once the material works.
    #expect(try await f.threads.prepareNext(grant, owner: f.owner)?.id == item.id)
  }

  /// Material failures keep their own cause and never leave a claim, whatever the shape.
  @Test(arguments: ["unavailable", "timeout", "envelope"])
  func plainPostMaterialFailureVariantsLeaveNoClaim(_ kind: String) async throws {
    let error: any Error & Sendable =
      switch kind {
      case "unavailable": PublishingError.unavailable
      case "timeout": URLError(.timedOut)
      default:
        RequestFailure.envelope(
          ErrorEnvelope(
            transportStatus: 503, transportFailure: nil, serviceErrors: [],
            decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false))
      }
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let material = Material(error)
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure {
      try await f.coordinator(material: material).publish(saved, owner: f.owner)
    }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(material.calls > 0)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// A transaction header that cannot be built, or is empty, stops before the claim.
  @Test(arguments: [Transactions.Mode.offline, .invalid])
  private func plainPostHeaderFailureLeavesNoClaim(_ mode: Transactions.Mode) async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    f.transactionGenerator.next(mode)
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let result = await failure { try await f.coordinator().publish(saved, owner: f.owner) }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// A real `Task.cancel()` raised by a progress observer stops the write and frees the draft.
  @Test func plainPostRealCancellationLeavesNoClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let cancelled = Mutex(false)
    let published = await Task { () -> Bool in
      do {
        _ = try await f.coordinator().publish(
          saved, owner: f.owner,
          progress: { progress in
            if progress.stage == .publishing {
              cancelled.withLock { $0 = true }
              unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            }
          })
        return true
      } catch {
        return false
      }
    }.value
    #expect(!published, "the cancelled write must not report success")
    #expect(cancelled.withLock { $0 }, "the observer must cancel its own running task")
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: saved.id, owner: f.owner) == nil)
  }

  /// Cancelling after X answered must still store the acknowledgement and report unknown.
  @Test func plainPostCancelAfterRealACKKeepsTheAcknowledgement() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let saved = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Synthetic plain"), owner: f.owner)
    let material = Material()
    let outcome = await Task { () -> PublishFailure? in
      await failure {
        try await f.coordinator(material: material, cancelAfterACK: .plain).publish(
          saved, owner: f.owner)
      }
    }.value
    let reported = try #require(outcome, "a cancelled run must not return the post")
    #expect(reported.stage == .verifying)
    #expect(reported.cause == .cancelled)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
    let receipt = try #require(try await f.drafts.publication(for: saved.id, owner: f.owner))
    #expect(receipt.post?.postID == "synthetic-post", "the ACK is stored although cancelled")
  }

  // MARK: - Mixed thread item

  private func mixedThread(_ f: Fixture) async throws -> (ThreadDraft, ThreadRunGrant, Draft) {
    var first = Draft(owner: f.owner.id, target: .newPost, text: "Mixed thread")
    first.attachments = [upload("thread-photo", "image/png"), upload("thread-video", "video/mp4")]
    let group = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [first, Draft(owner: f.owner.id, target: .newPost, text: "Second")]),
      owner: f.owner)
    let grant = try await f.threads.begin(group, owner: f.owner)
    return (group, grant, try #require(group.items.first))
  }

  /// Guards the mixed thread's pre-claim material failure: the credential read fails before the
  /// write, so no POST, no claim, and the item is the next one again.
  @Test func mixedThreadMaterialOfflineReleasesItsClaim() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let material = Material(URLError(.notConnectedToInternet))
    let coordinator = f.coordinator(material: material)
    let result = await failure {
      try await coordinator.publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result)
    #expect(reported.stage == .preparing)
    #expect(!reported.dispatched)
    #expect(reported.draft.id == item.id)
    #expect(reported.draft.revision == item.revision, "the released item is the editable one")
    #expect(material.calls > 0)
    #expect(await f.transport.posts == 0)
    #expect(try await f.drafts.publication(for: item.id, owner: f.owner) == nil)
    #expect(try await f.threads.prepareNext(grant, owner: f.owner)?.id == item.id)
  }

  /// Guards the mixed thread's refusal: X's code is kept and the item is released.
  @Test func mixedThreadCompleteRefusalKeepsCodesAndReleasesClaim() async throws {
    let f = try await Fixture.make(.refusal(code: 186))
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let result = await failure {
      try await f.coordinator().publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result)
    #expect(reported.refusalCodes == [186])
    #expect(reported.dispatched)
    #expect(reported.cause == .serviceRejection)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: item.id, owner: f.owner) == nil)
  }

  /// Guards the mixed thread's unknown outcome: a timeout keeps the claim.
  @Test func mixedThreadTransportTimeoutKeepsClaim() async throws {
    let f = try await Fixture.make(.transportFailure(.timeout))
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let result = await failure {
      try await f.coordinator().publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result)
    #expect(reported.stage == .publishing)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: item.id, owner: f.owner) != nil)
  }

  /// Guards the mixed thread's acknowledgement ownership: an ACK that cannot be stored reports
  /// unconfirmed with the claim kept, never success.
  @Test func mixedThreadLostAcknowledgementIsUnconfirmed() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let fixture = f
    await f.transport.setAfterPost {
      guard
        let receipt = try? await fixture.drafts.publication(for: item.id, owner: fixture.owner)
      else { return }
      _ = try? await fixture.threads.abandonPublication(
        item.id, attempt: receipt.attempt, grant: grant, owner: fixture.owner)
    }
    let result = await failure {
      try await f.coordinator().publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result, "an ACK that cannot be stored is not a success")
    #expect(reported.stage == .verifying)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
  }

  /// Guards the mixed thread's ACK after cancellation: it is stored before the failure surfaces.
  @Test func mixedThreadCancelAfterRealACKKeepsTheAcknowledgement() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let material = Material()
    let outcome = await Task { () -> PublishFailure? in
      await failure {
        try await f.coordinator(material: material, cancelAfterACK: .threadMixed).publish(
          item, owner: f.owner, threadRun: grant)
      }
    }.value
    let reported = try #require(outcome, "a cancelled run must not return the post")
    #expect(reported.stage == .verifying)
    #expect(reported.cause == .cancelled)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
    let receipt = try #require(try await f.drafts.publication(for: item.id, owner: f.owner))
    #expect(receipt.post?.postID == "synthetic-post")
  }

  /// Guards a session replacement while the create is in flight: the write is already dispatched
  /// under the old owner, so the failure reports dispatched.
  @Test func mixedThreadSessionReplacementDuringCreateReportsDispatched() async throws {
    let f = try await Fixture.make(.acknowledge)
    defer { f.clean() }
    let (_, grant, item) = try await mixedThread(f)
    let fixture = f
    await f.transport.setAfterPost { try? await fixture.replaceSession() }
    let result = await failure {
      try await f.coordinator().publish(item, owner: f.owner, threadRun: grant)
    }
    let reported = try #require(result)
    #expect(reported.dispatched)
    #expect([.publishing, .verifying].contains(reported.stage))
    #expect(await f.transport.posts == 1)
  }

  /// Guards M-09: a Cloudflare/access challenge on non-idempotent `CreateTweet` MUST NOT replay
  /// the write even if a challenge coordinator is present.
  @Test func plainCreateChallengedAfterDispatchNeverReplays() async throws {
    let f = try await Fixture.make(.challenged)
    defer { f.clean() }
    let draft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "No replay on challenge"), owner: f.owner)
    let result = await failure {
      try await f.coordinator().publish(draft, owner: f.owner)
    }
    let reported = try #require(result)
    #expect(reported.stage == .publishing)
    #expect(reported.dispatched)
    #expect(await f.transport.posts == 1)
    #expect(try await f.drafts.publication(for: draft.id, owner: f.owner) != nil)
  }

  /// Guards M-18: `createChoiceImagePoll` reports transport hand-off via `onDispatched`.
  @Test func choiceImagePollCreateInvokesOnDispatched() async throws {
    let cardURI = "card://synthetic-choice-image-poll"
    let f = try await Fixture.make(.choiceImageAcknowledge(cardURI: cardURI))
    defer { f.clean() }
    let publisher = LivePostPublisher(
      context: LiveRequestContext(
        service: f.service, pipeline: f.pipeline, challenges: ChallengeCoordinator(),
        webClient: Material(), transactions: f.transactions),
      catalog: ReviewedPublishingCatalog())
    let input = PollCardInput(
      labels: ["Alpha", "Beta"], durationMinutes: 60,
      choiceImageMediaIDs: ["media-1", "media-2"])
    let card = CreatedPollCard(
      creation: try PollCardCreation.decode(
        .object(["status": .string("OK"), "card_uri": .string(cardURI)]), httpStatus: 200),
      input: input, owner: f.owner)
    let dispatched = Mutex(0)
    let identity = try await publisher.createChoiceImagePoll(
      text: "Pick one", card: card, owner: f.owner,
      onDispatched: { dispatched.withLock { $0 += 1 } })
    #expect(identity.postID == "synthetic-image-poll")
    #expect(dispatched.withLock { $0 } == 1)
    #expect(await f.transport.posts == 1)
  }
}

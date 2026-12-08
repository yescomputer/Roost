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
import Synchronization
import Testing

@testable import RoostSynthetic
@testable import RoostUI

/// Publication claims across a real cancellation, cold restore and the plain create path, the
/// probe manifest's copy-on-write, and the synthetic account staying offline.
@Suite(.timeLimit(.minutes(1))) @MainActor struct PublishClaimRecoveryTests {
  private let owner = AccountRef(id: AccountID(userID: "900101"), sessionGeneration: 1)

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

  private func photo(_ attachments: AttachmentStore, _ root: URL) throws -> DraftAttachment {
    let url = root.appendingPathComponent("picked-\(UUID().uuidString).png")
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 5, count: 24).write(to: url)
    return try attachments.importFile(from: url, owner: owner.id, contentType: "image/png")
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

  private func tagged(_ drafts: DraftStore, _ attachments: AttachmentStore, _ root: URL)
    async throws -> Draft
  {
    var draft = Draft(owner: owner.id, target: .newPost, text: "tagged")
    draft.attachments = [try photo(attachments, root)]
    draft.attachments[0].upload = UploadedMedia(
      mediaID: "media-1", byteCount: 1, sha256: "s", uploadedAt: Date())
    draft.attachments[0].taggedUsers = [
      try #require(
        MediaTaggedUser(user: UserIdentity(userID: "17"), name: "Tag", username: "tag"))
    ]
    return try await drafts.save(draft, owner: owner)
  }

  /// F05(1): cancelling the real task before the create releases the claim. The store's
  /// cancellation check makes a same-task release fail, so this needs the detached path.
  @Test func aRealCancellationBeforeTheCreateReleasesTheClaim() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(
      creates: [.success(PostIdentity(postID: "never"))], verifies: [])
    let publishing = try coordinator(drafts, attachments, root, stub)
    let saved = try await tagged(drafts, attachments, root)
    let started = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let task = Task {
      try await publishing.publish(saved, owner: owner) { progress in
        guard progress.stage == .publishing else { return }
        started.continuation.yield(())
        var iterator = release.stream.makeAsyncIterator()
        _ = await iterator.next()
        // The surrounding task was cancelled while the write was still pending.
        try Task.checkCancellation()
      }
    }
    var iterator = started.stream.makeAsyncIterator()
    _ = await iterator.next()
    task.cancel()
    release.continuation.yield(())
    _ = try? await task.value
    #expect(await stub.createCalls == 0)
    let receipt = try await drafts.publication(for: saved.id, owner: owner)
    #expect(receipt == nil, "a cancelled pre-write attempt leaves no unknown receipt")
  }

  /// F05(2): a cold restore of a pending receipt is an unknown outcome, never "not sent".
  @Test func aColdRestoreOfAPendingReceiptStaysUnknown() async throws {
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = IntentStub(creates: [], verifies: [])
    let saved = try await tagged(drafts, attachments, root)
    _ = try await drafts.beginPublication(saved, owner: owner, requiresMediaVerification: true)
    let fresh = try coordinator(drafts, attachments, root, stub)
    let restored = try #require(try await fresh.restore(saved, owner: owner))
    #expect(restored.dispatched, "a surviving claim always means the write may have happened")
    #expect(restored.phase == .failed(.publishing))

    // The same holds for an ordinary post's pending receipt.
    let plain = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "plain"), owner: owner)
    _ = try await drafts.beginPublication(plain, owner: owner)
    let plainRestored = try #require(try await fresh.restore(plain, owner: owner))
    #expect(plainRestored.dispatched)
  }

  enum PlainFailure: String, Sendable, CaseIterable {
    case timeout, connection, cancelled
    var error: any Error {
      switch self {
      case .timeout, .connection:
        let failure: TransportFailure = self == .timeout ? .timeout : .connection
        return RequestFailure.envelope(
          ErrorEnvelope(
            transportStatus: nil, transportFailure: failure, serviceErrors: [],
            decodeIssues: [], authMode: .cookie, credentialRevision: 1, partialData: false))
      case .cancelled: return CancellationError()
      }
    }
  }

  /// F05(3): the plain path's write-stage failures keep the dispatch fact in both states.
  @Test(arguments: PlainFailure.allCases)
  func aPlainWriteFailureIsNeverReportedAsUnsent(_ mode: PlainFailure) async throws {
    let error = mode.error
    let (drafts, attachments, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = FailingPosts(failure: error)
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: stub, category: { _, _ in nil })
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "plain"), owner: owner)
    do {
      _ = try await publishing.publish(saved, owner: owner)
      Issue.record("a failed create must not be reported as success")
    } catch let failure as PublishFailure {
      #expect(failure.dispatched, "the request left the device")
      #expect(failure.stage == .publishing)
    }
    let receipt = try await drafts.publication(for: saved.id, owner: owner)
    #expect(receipt != nil)
    let fresh = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: stub, category: { _, _ in nil })
    let restored = try #require(try await fresh.restore(saved, owner: owner))
    #expect(restored.dispatched)
  }

  /// F11: the synthetic completion keeps its handles inside X's limits, so the domain accepts
  /// them and a mention or tagging prefix finds candidates.
  @Test func syntheticTypeaheadOffersValidHandlesAndTopics() async throws {
    let source = SyntheticTypeahead()
    let mention = try await source.typeahead(context: .mention, text: "@synthetic", owner: owner)
    #expect(!mention.users.isEmpty)
    #expect(mention.users.allSatisfy { $0.username.utf16.count <= 15 })
    #expect(mention.users.contains { $0.mediaTagging == true })
    let tagging = try await source.typeahead(
      context: .photoTagging, text: "@synthetic_x", owner: owner)
    #expect(tagging.users.contains { $0.mediaTagging == false })
    let topics = try await source.typeahead(context: .hashtag, text: "#cof", owner: owner)
    #expect(topics.topics.map(\.topic) == ["#coffee"])
  }

  /// F11: the synthetic picker's candidates survive the production resolver, convert to a
  /// draft attachment, and load their preview from local pixels without a request.
  @Test func syntheticGifPreviewsLoadAndAttachWithNoRequest() async throws {
    RequestCounter.start()
    defer { RequestCounter.stop() }
    let loader = SyntheticGifImages()
    let items = try await SyntheticGifSearch().category(.trending, owner: owner).items
    #expect(!items.isEmpty)
    for candidate in items {
      // The production resolver accepts the GIPHY-shaped address.
      let resource = try ImageVariantResolver.resolve(candidate.previewURL)
      let request = ImageRequest(
        resource: resource, access: .publicResource,
        environment: MediaEnvironment(
          isExpensive: false, isConstrained: false, isLowPower: false),
        maximumDimension: 256, priority: .normal)
      let presentation = ImagePresentation()
      presentation.start(request, using: loader)
      for _ in 0..<200 where presentation.phase == .idle || presentation.phase == .loading {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(presentation.phase == .loaded, "the injected loader draws the preview locally")
      #expect(presentation.image?.decoded.sourceWidth == 8)
      presentation.cancel()
      // The same candidate becomes a remote draft attachment and joins a draft.
      let gif = try #require(DraftRemoteGif(candidate: candidate))
      var draft = Draft(owner: owner.id, target: .newPost, text: "gif")
      draft.attachments = [DraftAttachment(remoteGif: gif, altText: gif.originalAltText)]
      #expect(draft.creationIntent == .remoteGif)
      #expect(draft.remoteGif != nil)
    }
    #expect(RequestCounter.countValue == 0, "the synthetic preview loader never dials out")
  }
}

// MARK: - Stubs

private struct FailingPosts: PostCreating {
  let failure: any Error & Sendable
  var capabilities: PostCreationCapabilities { [.standard] }

  /// The write is reported as dispatched before it fails, which is what a real create does.
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard = request else { throw PublishingError.unavailable }
    try await beforeSend()
    onDispatched()
    throw failure
  }
}

private final class RequestCounter: URLProtocol, @unchecked Sendable {
  private static let count = Mutex<Int>(0)
  static var countValue: Int { count.withLock { $0 } }
  static func start() {
    URLProtocol.registerClass(RequestCounter.self)
  }
  static func stop() {
    URLProtocol.unregisterClass(RequestCounter.self)
  }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    RequestCounter.count.withLock { $0 += 1 }
    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
  }
  override func stopLoading() {}
}

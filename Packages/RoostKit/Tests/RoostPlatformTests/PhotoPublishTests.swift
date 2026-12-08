import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Testing
import UniformTypeIdentifiers

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor PhotoUploadCommands: MediaUploadCommands {
  private(set) var types: [String] = []
  private(set) var uploaded = Data()
  let refuses: Bool
  let cancels: Bool
  init(refuses: Bool = false, cancels: Bool = false) {
    self.refuses = refuses
    self.cancels = cancels
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) throws
    -> String
  {
    types.append(mediaType)
    if cancels { throw CancellationError() }
    if refuses { throw URLError(.cannotConnectToHost) }
    return "prepared-photo"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    uploaded.append(try Data(contentsOf: segment))
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) throws -> ProcessingState {
    throw URLError(.unsupportedURL)
  }
}

private actor PhotoPostPublisher: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private(set) var calls = 0
  private var refuses = true
  func allow() { refuses = false }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else { throw PublishingError.unavailable }
    try await beforeSend()
    onDispatched()
    calls += 1
    if refuses { throw URLError(.timedOut) }
    #expect(mediaIDs == ["prepared-photo"])
    return PostIdentity(postID: "photo-post")
  }
}

private enum PhotoFailure: Sendable { case corrupt, refused, cancelled }

@MainActor struct PhotoPublishTests {
  private func setup() async throws
    -> (AccountRef, DraftStore, AttachmentStore, UploadManifestStore, URL)
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let account = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let context = UUID()
    try await database.beginLogin(account: account.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (
      account, DraftStore(persistence: database), AttachmentStore(root: root),
      UploadManifestStore(persistence: database), root
    )
  }

  private func heic(_ root: URL) throws -> URL {
    let context = try #require(
      unsafe CGContext(
        data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
    let file = root.appendingPathComponent("picked.heic")
    let destination = try #require(
      CGImageDestinationCreateWithURL(file as CFURL, UTType.heic.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    try #require(CGImageDestinationFinalize(destination))
    return file
  }

  @Test func aSavedHEICDraftUploadsJPEGAndARetryKeepsTheConfirmedUpload() async throws {
    let (owner, drafts, attachments, manifests, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = try heic(root)
    let bytes = try Data(contentsOf: original)
    let attachment = try attachments.importFile(
      from: original, owner: owner.id, contentType: "image/heic")
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "", attachments: [attachment]), owner: owner)
    let commands = PhotoUploadCommands()
    let publisher = PhotoPostPublisher()
    let preparation = root.appendingPathComponent("prepared")
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: commands, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"), manifests: manifests),
      publisher: publisher, category: { _, _ in "tweet_image" },
      photoPreparationDirectory: preparation)
    do {
      _ = try await coordinator.publish(saved, owner: owner)
      Issue.record("The first create should fail")
    } catch let failure as PublishFailure {
      #expect(failure.stage == .publishing)
    }
    let kept = try #require(try await drafts.drafts(owner: owner).drafts.first)
    let uploaded = await commands.uploaded
    let image = try #require(CGImageSourceCreateWithData(uploaded as CFData, nil))
    #expect(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
    #expect(try await manifests.manifests(owner: owner).isEmpty)
    #expect(kept.attachments.first?.contentType == "image/heic")
    #expect(kept.attachments.first?.upload?.byteCount == uploaded.count)
    #expect(
      kept.attachments.first?.upload?.sha256
        == SHA256.hash(data: uploaded).lowercaseHex)
    #expect(try Data(contentsOf: attachments.url(for: attachment, owner: owner.id)) == bytes)
    #expect(try FileManager.default.contentsOfDirectory(atPath: preparation.path).isEmpty)
    await publisher.allow()
    let receipt = try #require(try await drafts.publication(for: kept.id, owner: owner))
    let retry = try #require(
      try await coordinator.acknowledgeUncertainPost(
        kept.id, owner: owner, attempt: receipt.attempt))
    #expect(
      try await coordinator.publish(retry, owner: owner) == PostIdentity(postID: "photo-post"))
    #expect(await commands.types == ["image/jpeg"])
    #expect(await publisher.calls == 2)
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test(arguments: [PhotoFailure.corrupt, .refused, .cancelled])
  fileprivate func preparationAndUploadFailuresKeepTheOriginalAndNeverCreate(mode: PhotoFailure)
    async throws
  {
    let (owner, drafts, attachments, manifests, root) = try await setup()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try heic(root)
    if mode == .corrupt { try Data("damaged".utf8).write(to: file) }
    let bytes = try Data(contentsOf: file)
    let attachment = try attachments.importFile(
      from: file, owner: owner.id, contentType: "image/heic")
    let saved = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "kept", attachments: [attachment]),
      owner: owner)
    let commands = PhotoUploadCommands(refuses: mode == .refused, cancels: mode == .cancelled)
    let publisher = PhotoPostPublisher()
    let preparation = root.appendingPathComponent("prepared")
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: commands, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments"), manifests: manifests),
      publisher: publisher, category: { _, _ in "tweet_image" },
      photoPreparationDirectory: preparation)
    do {
      _ = try await coordinator.publish(saved, owner: owner)
      Issue.record("Nothing should be created")
    } catch is CancellationError {
      #expect(mode == .cancelled)
    } catch let failure as PublishFailure {
      #expect(failure.stage == (mode == .corrupt ? .preparing : .uploading))
    }
    #expect(await commands.types == (mode == .corrupt ? [] : ["image/jpeg"]))
    #expect(await publisher.calls == 0)
    #expect(try await drafts.drafts(owner: owner).drafts == [saved])
    #expect(try Data(contentsOf: attachments.url(for: attachment, owner: owner.id)) == bytes)
    #expect(
      (try? FileManager.default.contentsOfDirectory(atPath: preparation.path))?.isEmpty != false)
  }
}

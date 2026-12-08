import CoreGraphics
import Foundation
import ImageIO
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor EditedUploadFlow: MediaUploadCommands, PostCreating, PhotoMetadataWriting {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private(set) var sources: [MediaUploadSource] = []
  private(set) var photoDimensions: [Int] = []
  private(set) var mediaIDs: [String] = []
  private(set) var descriptions: [String] = []
  private(set) var originalBytesAtCreate: Data?
  private let originalFile: URL?
  init(originalFile: URL? = nil) { self.originalFile = originalFile }
  func initialize(source: MediaUploadSource, owner: AccountRef) -> String {
    sources.append(source)
    return "edited-media-\(sources.count)"
  }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  { "unused" }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, source: MediaUploadSource, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    if source.mediaType == "image/png" {
      let imageSource = try #require(CGImageSourceCreateWithURL(segment as CFURL, nil))
      let pixels = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
      photoDimensions = [pixels.width, pixels.height]
    }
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
    descriptions.append(mediaID + ":" + text)
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else { throw PublishingError.unavailable }
    try await beforeSend()
    onDispatched()
    if let originalFile { originalBytesAtCreate = try? Data(contentsOf: originalFile) }
    self.mediaIDs = mediaIDs
    return PostIdentity(postID: "edited-post")
  }
}

@MainActor struct MediaEditPublishingTests {
  private func setup(video: Bool) async throws -> (
    AccountRef, DraftStore, AttachmentStore, Draft, URL
  ) {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "offline-edited-publisher"), sessionGeneration: 1)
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
    let file: URL
    if video {
      file = try #require(
        Bundle.module.url(
          forResource: "video", withExtension: "mp4", subdirectory: "Fixtures/MediaUpload"))
    } else {
      file = root.appendingPathComponent("photo.png")
      let context = try #require(
        unsafe CGContext(
          data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 256,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
      context.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
      let image = try #require(context.makeImage())
      let destination = try #require(
        CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
      CGImageDestinationAddImage(destination, image, nil)
      try #require(CGImageDestinationFinalize(destination))
    }
    let attachments = AttachmentStore(root: root)
    var attachment = try attachments.importFile(
      from: file, owner: owner.id, contentType: video ? "video/mp4" : "image/png")
    if video {
      let info = try await VideoUploadPreparation.inspectForEditing(file)
      attachment.edit = DraftMediaEdit(
        sourceSHA256: info.sha256,
        operation: .videoTrim(
          MediaVideoTrim(
            start: .init(value: 150, timescale: 600), end: .init(value: 450, timescale: 600))))
    } else {
      let info = try PhotoUploadPreparation.inspectForEditing(file, mediaType: "image/png")
      attachment.edit = DraftMediaEdit(
        sourceSHA256: info.sha256,
        operation: .photoCrop(
          MediaPhotoCrop(
            x: 0.25, y: 0, width: 0.5, height: 1, sourceWidth: 64, sourceHeight: 32,
            sourceOrientation: 1)))
      attachment.altText = "A cropped wall"
    }
    let store = DraftStore(persistence: database)
    let draft = try await store.save(
      Draft(owner: owner.id, target: .newPost, text: "A scene", attachments: [attachment]),
      owner: owner)
    return (owner, store, attachments, draft, root)
  }
  private func coordinator(
    owner: AccountRef, drafts: DraftStore, attachments: AttachmentStore, root: URL,
    flow: EditedUploadFlow
  ) throws -> PublishCoordinator {
    let uploader = MediaUploader(
      commands: flow, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("uploads"))
    return PublishCoordinator(
      drafts: drafts, attachments: attachments, uploader: uploader, publisher: flow,
      category: { image, _ in image.contentType == "video/mp4" ? "amplify_video" : "tweet_image" },
      photoPreparationDirectory: root.appendingPathComponent("preparation"), metadata: flow,
      videoUploader: uploader)
  }
  @Test(arguments: [false, true])
  func editedPixelsAndMeasuredClipReachTheirOwnUploaderWithoutChangingOriginal(video: Bool)
    async throws
  {
    let (owner, drafts, attachments, draft, root) = try await setup(video: video)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try attachments.url(for: draft.attachments[0], owner: owner.id)
    let original = try Data(contentsOf: file)
    let flow = EditedUploadFlow(originalFile: file)
    let publisher = try coordinator(
      owner: owner, drafts: drafts, attachments: attachments, root: root, flow: flow)
    #expect(try await publisher.publish(draft, owner: owner) == PostIdentity(postID: "edited-post"))
    let source = try #require(await flow.sources.first)
    let sources = await flow.sources
    let mediaIDs = await flow.mediaIDs
    #expect(sources.count == 1 && mediaIDs == ["edited-media-1"])
    if video {
      #expect(source.mediaType == "video/mp4" && source.category == "amplify_video")
      #expect(
        source.durationMilliseconds == 500
          && source.totalBytes <= VideoUploadPreparation.publishingMaximumBytes)
      #expect(
        source.segmentBytes == min(source.totalBytes, VideoUploadPreparation.publishingSegmentBytes)
      )
    } else {
      #expect(source.mediaType == "image/png" && source.category == "tweet_image")
      let dimensions = await flow.photoDimensions
      let descriptions = await flow.descriptions
      #expect(dimensions == [32, 32] && descriptions == ["edited-media-1:A cropped wall"])
    }
    let stored = try await drafts.drafts(owner: owner)
    #expect(await flow.originalBytesAtCreate == original && stored.drafts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    let preparation = root.appendingPathComponent("preparation")
    #expect(
      (try? FileManager.default.contentsOfDirectory(atPath: preparation.path))?.isEmpty != false)
  }
  @Test func replacingEditedSourceBytesFailsBeforeAnyUploadOrCreate() async throws {
    let (owner, drafts, attachments, draft, root) = try await setup(video: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try attachments.url(for: draft.attachments[0], owner: owner.id)
    try Data([0, 1, 2]).write(to: file)
    let flow = EditedUploadFlow()
    let publisher = try coordinator(
      owner: owner, drafts: drafts, attachments: attachments, root: root, flow: flow)
    do {
      _ = try await publisher.publish(draft, owner: owner)
      Issue.record("Changed source must fail")
    } catch let error as PublishFailure {
      #expect(error.stage == .preparing && error.draft == draft)
    }
    let sources = await flow.sources
    let mediaIDs = await flow.mediaIDs
    #expect(sources.isEmpty && mediaIDs.isEmpty)
    #expect(try await drafts.drafts(owner: owner).drafts == [draft])
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor WarningFlow: MediaUploadCommands, PhotoMetadataWriting, PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  enum Mode: Sendable { case success, metadataFailure, postFailure }
  private(set) var events: [String] = []
  private(set) var uploads = 0
  private(set) var mode: Mode
  init(_ mode: Mode) { self.mode = mode }
  func setMode(_ value: Mode) { mode = value }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef) -> String
  {
    uploads += 1
    events.append("upload")
    return "media-\(uploads)"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) {}
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState { .succeeded }
  func setAltText(_ text: String, mediaID: String, owner: AccountRef) throws {
    events.append("alt:\(mediaID)")
    if mode == .metadataFailure { throw URLError(.timedOut) }
  }
  func setMetadata(
    altText: String?, warning: [MediaSensitiveWarning], mediaID: String, owner: AccountRef
  ) throws {
    events.append(
      "metadata:\(mediaID):" + (altText ?? "-") + ":"
        + warning.map(\.rawValue).joined(separator: ","))
    if mode == .metadataFailure { throw URLError(.timedOut) }
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else {
      throw PublishingError.unavailable
    }
    try await beforeSend()
    events.append("post:" + mediaIDs.joined(separator: ","))
    onDispatched()
    if mode == .postFailure { throw URLError(.timedOut) }
    return PostIdentity(postID: "confirmed")
  }
}

@MainActor struct MediaWarningPublishingTests {
  private func setup(
    _ mode: WarningFlow.Mode, warnings: [MediaSensitiveWarning] = [.adultContent],
    options: DraftPostOptions = .default, composition: String = "photo"
  ) async throws -> (AccountRef, DraftStore, PublishCoordinator, WarningFlow, Draft, URL) {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "100301"), sessionGeneration: 1)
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
    let photo = root.appendingPathComponent("photo.png")
    try SyntheticPhotoFixture.write(to: photo)
    let video = root.appendingPathComponent("clip.mp4")
    try Data(repeating: 2, count: 64).write(to: video)
    let attachments = AttachmentStore(root: root)
    var media: [DraftAttachment] = []
    var image = try attachments.importFile(from: photo, owner: owner.id, contentType: "image/png")
    image.altText = "A bridge."
    image.setWarnings(warnings)
    media.append(image)
    if composition == "mixed" {
      media.append(
        try attachments.importFile(from: video, owner: owner.id, contentType: "video/mp4"))
    }
    let drafts = DraftStore(persistence: database)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "", attachments: media, options: options),
      owner: owner)
    let flow = WarningFlow(mode)
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: flow, category: { _, _ in "tweet_image" }, metadata: flow)
    return (owner, drafts, coordinator, flow, draft, root)
  }

  @Test func warningMetadataIsConfirmedBeforeTheSingleCreate() async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(.postFailure)
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    let events = await flow.events
    #expect(events == ["upload", "metadata:media-1:A bridge.:adult_content", "post:media-1"])
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(saved.attachments[0].upload?.warning == .confirmed([.adultContent]))
    #expect(saved.attachments[0].upload?.altText == .confirmed("A bridge."))
  }

  @Test func metadataFailureStopsBeforeCreateAndARetryReusesTheUpload() async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(.metadataFailure)
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    #expect(await !flow.events.contains { $0.hasPrefix("post:") })
    let failed = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(failed.attachments[0].upload?.warning == .pending([.adultContent]))
    #expect(failed.attachments[0].upload?.altText == .pending("A bridge."))
    await flow.setMode(.success)
    _ = try await coordinator.publish(failed, owner: owner)
    #expect(await flow.uploads == 1)
    #expect(await flow.events.filter { $0.hasPrefix("metadata:") }.count == 2)
    #expect(await flow.events.last == "post:media-1")
  }

  @Test func mixedMediaRefusesCreationOptionsBeforeAnyUpload() async throws {
    let (owner, _, coordinator, flow, draft, root) = try await setup(
      .success, options: DraftPostOptions(reply: .network), composition: "mixed")
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    #expect(await flow.events.isEmpty)
  }

  @Test func disabledOptionSendsNoMetadataField() async throws {
    let (owner, _, coordinator, flow, draft, root) = try await setup(.success, warnings: [])
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try await coordinator.publish(draft, owner: owner)
    #expect(await flow.events == ["upload", "metadata:media-1:A bridge.:", "post:media-1"])
  }
}

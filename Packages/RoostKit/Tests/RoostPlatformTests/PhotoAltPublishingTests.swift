import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import Testing

@testable import RoostApplication
@testable import RoostLive
@testable import RoostPlatform

private actor AltFlow: MediaUploadCommands, PhotoMetadataWriting, PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  enum Mode: Sendable { case metadataFailure, cancellation, postFailure, success }
  private(set) var events: [String] = []
  private var uploads = 0
  var mode: Mode
  init(_ mode: Mode) { self.mode = mode }
  func change(_ mode: Mode) { self.mode = mode }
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
    events.append("alt:\(mediaID):\(text)")
    if mode == .metadataFailure { throw URLError(.timedOut) }
    if mode == .cancellation { throw CancellationError() }
  }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else { throw PublishingError.unavailable }
    try await beforeSend()
    events.append("post:" + mediaIDs.joined(separator: ","))
    onDispatched()
    if mode == .postFailure { throw URLError(.timedOut) }
    return PostIdentity(postID: "confirmed")
  }
}

@MainActor struct PhotoAltPublishingTests {
  @Test(arguments: ["create-web", "create-roost"])
  func confirmedPhotoFixturesCarryTheDescription(name: String) throws {
    let file = try #require(
      Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures/PhotoAlt")
    )
    let fixture = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))
    let media = try #require(
      fixture.at([
        "payload", "data", "create_tweet", "tweet_results", "result", "legacy", "extended_entities",
        "media",
      ])?.arrayValue)
    #expect(media.count == 1)
    #expect(media.first?.at(["ext_alt_text"])?.stringValue == "[redacted]")
  }

  private func setup(_ mode: AltFlow.Mode, descriptions: [String?] = ["A bridge."])
    async throws -> (AccountRef, DraftStore, PublishCoordinator, AltFlow, Draft, URL)
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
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
    let file = root.appendingPathComponent("photo.png")
    try SyntheticPhotoFixture.write(to: file)
    let attachments = AttachmentStore(root: root)
    var photos: [DraftAttachment] = []
    for description in descriptions {
      var photo = try attachments.importFile(from: file, owner: owner.id, contentType: "image/png")
      photo.altText = description
      photos.append(photo)
    }
    let drafts = DraftStore(persistence: database)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "", attachments: photos), owner: owner)
    let flow = AltFlow(mode)
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: flow, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: flow, category: { _, _ in "tweet_image" }, metadata: flow)
    return (owner, drafts, coordinator, flow, draft, root)
  }

  /// Models an explicit person-checked retry only when create left a durable uncertain attempt.
  private func checkedUnsent(
    _ draft: Draft, owner: AccountRef, drafts: DraftStore, coordinator: PublishCoordinator
  ) async throws -> Draft {
    guard let receipt = try await drafts.publication(for: draft.id, owner: owner) else {
      return draft
    }
    return try #require(
      try await coordinator.acknowledgeUncertainPost(
        draft.id, owner: owner, attempt: receipt.attempt))
  }

  @Test func descriptionsAreConfirmedPerPhotoBeforeCreateAndPreservedOnRetry() async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(
      .postFailure, descriptions: ["First.", nil, "Third. 🐦"])
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(
      saved.attachments.map(\.upload?.altText) == [
        .confirmed("First."), nil, .confirmed("Third. 🐦"),
      ])
    await flow.change(.success)
    let retry = try await checkedUnsent(
      saved, owner: owner, drafts: drafts, coordinator: coordinator)
    _ = try await coordinator.publish(retry, owner: owner)
    #expect(
      await flow.events == [
        "upload", "upload", "upload", "alt:media-1:First.", "alt:media-3:Third. 🐦",
        "post:media-1,media-2,media-3", "post:media-1,media-2,media-3",
      ])
    #expect(try await drafts.drafts(owner: owner).drafts.isEmpty)
  }

  @Test(arguments: [AltFlow.Mode.metadataFailure, .cancellation])
  fileprivate func metadataFailureKeepsTheAttemptAndNeverCreates(mode: AltFlow.Mode) async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(mode)
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      _ = try await coordinator.publish(draft, owner: owner)
      Issue.record("Must fail")
    } catch is CancellationError { #expect(mode == .cancellation) } catch let failure
      as PublishFailure
    { #expect(failure.stage == .metadata) }
    let saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    #expect(saved.attachments[0].upload?.altText == .pending("A bridge."))
    #expect(await flow.events == ["upload", "alt:media-1:A bridge."])
    await flow.change(.success)
    let retry = try await checkedUnsent(
      saved, owner: owner, drafts: drafts, coordinator: coordinator)
    _ = try await coordinator.publish(retry, owner: owner)
    #expect(
      await flow.events == [
        "upload", "alt:media-1:A bridge.", "alt:media-1:A bridge.", "post:media-1",
      ])
  }

  @Test(arguments: [AltFlow.Mode.metadataFailure, .postFailure], ["A lake.", "", " \n"])
  fileprivate func changingOrRemovingAnAttemptedDescriptionRequiresFreshMedia(
    mode: AltFlow.Mode, next: String
  ) async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(mode)
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    var saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    saved.attachments[0].altText = next
    saved = try await drafts.save(saved, owner: owner)
    await flow.change(.success)
    let retry = try await checkedUnsent(
      saved, owner: owner, drafts: drafts, coordinator: coordinator)
    _ = try await coordinator.publish(retry, owner: owner)
    let expected =
      ["upload", "alt:media-1:A bridge."]
      + (mode == .postFailure ? ["post:media-1"] : []) + ["upload"]
      + (PhotoAltText.normalized(next).map { ["alt:media-2:\($0)"] } ?? []) + ["post:media-2"]
    #expect(await flow.events == expected)
  }

  @Test func addingADescriptionAfterAnUnconfirmedPostRequiresFreshMedia() async throws {
    let (owner, drafts, coordinator, flow, draft, root) = try await setup(
      .postFailure, descriptions: [nil])
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    var saved = try #require(try await drafts.drafts(owner: owner).drafts.first)
    saved.attachments[0].altText = "A lake."
    saved = try await drafts.save(saved, owner: owner)
    await flow.change(.success)
    let retry = try await checkedUnsent(
      saved, owner: owner, drafts: drafts, coordinator: coordinator)
    _ = try await coordinator.publish(retry, owner: owner)
    #expect(
      await flow.events == [
        "upload", "post:media-1", "upload", "alt:media-2:A lake.", "post:media-2",
      ])
  }

  @Test func anOversizedDescriptionStopsBeforeUploadingAnyPhoto() async throws {
    let (owner, _, coordinator, flow, draft, root) = try await setup(
      .success, descriptions: [nil, String(repeating: "a", count: 1001)])
    defer { try? FileManager.default.removeItem(at: root) }
    do {
      _ = try await coordinator.publish(draft, owner: owner)
      Issue.record("Must fail")
    } catch let failure as PublishFailure { #expect(failure.stage == .preparing) }
    #expect(await flow.events.isEmpty)
  }

  @Test func aNonBMPDescriptionUsesTheUTF16BudgetBeforeAnyPhotoIsUploaded() async throws {
    let text = String(repeating: "🐦", count: 500) + "a"
    #expect(text.count == 501 && PhotoAltText.remaining(text) == -1)
    let (owner, _, coordinator, flow, draft, root) = try await setup(
      .success, descriptions: [nil, text])
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: PublishFailure.self) {
      try await coordinator.publish(draft, owner: owner)
    }
    #expect(await flow.events.isEmpty)
  }
}

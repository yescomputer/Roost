import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import SwiftData
import Testing

@testable import RoostPersistence

/// Records the upload steps; APPEND of `failAppend` fails once the call is recorded.
private actor RecordingUpload: MediaUploadCommands {
  private(set) var calls: [String] = []
  private let failAppend: Int?
  init(failAppend: Int? = nil) { self.failAppend = failAppend }
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    -> String
  {
    calls.append("init")
    return "media-1"
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)? = nil
  ) throws {
    calls.append("append \(segmentIndex)")
    if segmentIndex == failAppend { throw URLError(.networkConnectionLost) }
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) -> ProcessingState {
    calls.append("finalize")
    return .succeeded
  }
  func status(mediaID: String, owner: AccountRef) -> ProcessingState {
    calls.append("status")
    return .succeeded
  }
}

extension PersistenceActor {
  fileprivate func makeDraftUnreadable(_ id: UUID) throws {
    let rows = try modelContext.fetch(FetchDescriptor<DraftRecord>())
    for row in rows where row.draftID == id {
      row.payload = Data("not a draft".utf8)
    }
    try modelContext.save()
  }

  fileprivate func setUploadFormat(_ format: Int) throws {
    for row in try modelContext.fetch(FetchDescriptor<UploadTaskRecord>()) {
      row.formatVersion = format
    }
    try modelContext.save()
  }
}

struct UploadManifestStoreTests {
  private func install(_ id: String, store: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let account = AccountRef(id: AccountID(userID: id), sessionGeneration: generation)
    let context = UUID()
    try await store.beginLogin(account: account.id, contextID: context)
    try await store.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: account.id, loginContextID: context),
        credential: CredentialRef(account: account, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await store.commitLogin(contextID: context)
    try await store.finishLoginCleanup(contextID: context)
    return account
  }

  private func source(in root: URL, bytes: Int = 9000) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("clip.mp4")
    try Data((0..<bytes).map { UInt8($0 % 239) }).write(to: url)
    return url
  }

  private func manifest(_ task: UUID, owner: AccountRef, completed: Set<Int> = [0])
    -> UploadManifest
  {
    UploadManifest(
      task: task, owner: owner, purpose: .post, mediaType: "video/mp4", category: "tweet_video",
      segmentBytes: 4096, totalBytes: 9000, sourceSHA256: "digest", stage: .appending,
      mediaID: "media-1", completedSegments: completed,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test @MainActor
  func test_MEDIA_07_anUploadResumesAfterTheDatabaseReopens() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("roost.store")
    let file = try source(in: root)
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let task = UUID()
    let request = UploadRequest(
      task: task, owner: owner, purpose: .post, file: file, mediaType: "video/mp4",
      category: "tweet_video", segmentBytes: 4096)
    let interrupted = RecordingUpload(failAppend: 1)
    await #expect(throws: UploadFailure(stage: .appending, reason: .rejected)) {
      try await MediaUploader(
        commands: interrupted, policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("scratch"),
        manifests: UploadManifestStore(persistence: database), recovery: .candidateConfirmedSteps
      ).upload(request)
    }
    #expect(await interrupted.calls == ["init", "append 0", "append 1"])

    // A new process: the database is opened again and the same task continues.
    let reopened = try await PersistenceActor.open(url: url)
    let store = UploadManifestStore(persistence: reopened)
    let saved = try #require(try await store.manifest(task: task, owner: owner))
    #expect(saved.mediaID == "media-1" && saved.completedSegments == [0])
    let resumed = RecordingUpload()
    let result = try await MediaUploader(
      commands: resumed, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"), manifests: store,
      recovery: .candidateConfirmedSteps
    ).upload(request)
    #expect(await resumed.calls == ["append 1", "append 2", "finalize"])
    #expect(result.mediaID == "media-1" && result.byteCount == 9000)
    #expect(try await store.manifests(owner: owner).isEmpty)
  }

  @Test @MainActor func recordsAreScopedToTheSessionAndLeaveWithTheAccount() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let first = try await install("100001", store: database)
    let second = try await install("100002", store: database)
    let store = UploadManifestStore(persistence: database)
    let task = UUID()
    try await store.save(manifest(task, owner: first))
    try await store.save(manifest(task, owner: second, completed: [0, 1]))
    // The same task identifier in another account is a separate record.
    #expect(try await store.manifest(task: task, owner: first)?.completedSegments == [0])
    #expect(try await store.manifest(task: task, owner: second)?.completedSegments == [0, 1])
    // Saving again updates the one row rather than adding another.
    try await store.save(manifest(task, owner: first, completed: [0, 1, 2]))
    #expect(try await store.manifests(owner: first).map(\.completedSegments) == [[0, 1, 2]])

    // A newer session supersedes older writers.
    let newer = AccountRef(id: first.id, sessionGeneration: 2)
    _ = try await store.manifests(owner: newer)
    await #expect(throws: UploadRecordError.superseded) {
      try await store.save(manifest(UUID(), owner: first))
    }

    // Once removal begins nothing more is recorded, and the rows leave with the account.
    let row = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == first.id })
    let plan = try await database.beginRemoval(account: first.id, expected: row.revision)
    await #expect(throws: UploadRecordError.superseded) {
      try await store.save(manifest(UUID(), owner: newer))
    }
    try await database.completeRemoval(account: first.id, expected: plan.revision)
    let returning = try await install("100001", store: database, generation: 3)
    #expect(try await store.manifests(owner: returning).isEmpty)
    #expect(try await store.manifests(owner: second).map(\.task) == [task])
  }

  @Test @MainActor func aRecordThisBuildCannotReadIsTreatedAsAbsent() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = UploadManifestStore(persistence: database)
    let task = UUID()
    try await store.save(manifest(task, owner: owner))
    try await database.setUploadFormat(99)
    #expect(try await store.manifest(task: task, owner: owner) == nil)
    #expect(try await store.manifests(owner: owner).isEmpty)
    // A fresh record replaces it in place.
    try await store.save(manifest(task, owner: owner, completed: []))
    #expect(try await store.manifest(task: task, owner: owner)?.completedSegments == [])
    try await store.remove(task: task, owner: owner)
    #expect(try await store.manifest(task: task, owner: owner) == nil)
  }

  @Test @MainActor
  func confirmedReceiptsSurviveReopenAndStaleAcknowledgmentsCannotRemoveNewerResults()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try source(in: root)
    let url = root.appendingPathComponent("receipts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let task = UUID()
    let request = UploadRequest(
      task: task, owner: owner, purpose: .post, file: file, mediaType: "image/jpeg",
      category: "tweet_image", segmentBytes: 4096)
    let original = try await MediaUploader(
      commands: RecordingUpload(), policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"),
      manifests: UploadManifestStore(persistence: database)
    ).upload(request)
    let reopened = try await PersistenceActor.open(url: url)
    let store = UploadManifestStore(persistence: reopened)
    let commands = RecordingUpload()
    let uploader = MediaUploader(
      commands: commands, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch"), manifests: store)
    #expect(try await uploader.upload(request) == original)
    #expect(await commands.calls.isEmpty)
    var saved = try #require(try await store.manifest(task: task, owner: owner))
    saved.mediaID = "newer-media"
    try await store.save(saved)
    try await uploader.acknowledge(original)
    #expect(try await store.manifest(task: task, owner: owner)?.mediaID == "newer-media")
    let newer = UploadResult(
      task: task, owner: owner, purpose: .post, mediaID: "newer-media",
      byteCount: original.byteCount, sha256: original.sha256)
    try await uploader.acknowledge(newer)
    #expect(try await store.manifest(task: task, owner: owner) == nil)
  }

  @Test @MainActor
  func removedAttachmentsCleanOnlyTheirAccountsUnreferencedReceipts() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let other = try await install("100002", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let shared = DraftAttachment(
      relativePath: "shared.jpg", contentType: "image/jpeg", byteCount: 1)
    let unique = DraftAttachment(
      relativePath: "unique.jpg", contentType: "image/jpeg", byteCount: 1)
    var first = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "one", attachments: [shared, unique]),
      owner: owner)
    let second = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "two", attachments: [shared]), owner: owner)
    for account in [owner, other] {
      try await uploads.save(manifest(shared.id, owner: account))
      try await uploads.save(manifest(unique.id, owner: account))
    }
    first.attachments = []
    _ = try await drafts.save(first, owner: owner)
    #expect(try await uploads.manifest(task: unique.id, owner: owner) == nil)
    #expect(try await uploads.manifest(task: shared.id, owner: owner) != nil)
    #expect(try await uploads.manifests(owner: other).count == 2)
    let secondRevision = try #require(second.revision)
    try await drafts.delete(second.id, revision: secondRevision, owner: owner)
    #expect(try await uploads.manifests(owner: owner).isEmpty)
    #expect(try await uploads.manifests(owner: other).count == 2)
  }

  @Test @MainActor func staleDraftSaveOrDeletionCannotRemoveAReceipt() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let other = try await install("100002", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let photo = DraftAttachment(relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 1)
    let first = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "one", attachments: [photo]), owner: owner)
    var edited = first
    edited.text = "two"
    let latest = try await drafts.save(edited, owner: owner)
    try await uploads.save(manifest(photo.id, owner: owner))
    var stale = first
    stale.attachments = []
    let firstRevision = try #require(first.revision)
    let latestRevision = try #require(latest.revision)
    await #expect(throws: DraftError.changed) { try await drafts.save(stale, owner: owner) }
    await #expect(throws: DraftError.changed) {
      try await drafts.delete(first.id, revision: firstRevision, owner: owner)
    }
    await #expect(throws: DraftError.wrongOwner) {
      try await drafts.delete(latest.id, revision: latestRevision, owner: other)
    }
    #expect(try await uploads.manifest(task: photo.id, owner: owner) != nil)
    #expect(try await drafts.drafts(owner: owner).drafts == [latest])
    try await drafts.delete(latest.id, revision: latestRevision, owner: owner)
    #expect(try await uploads.manifests(owner: owner).isEmpty)
  }

  @Test(arguments: [false, true]) @MainActor
  func cleanupPreservesUnknownUploadFormatsAndUnreadableDraftReferences(unknownUpload: Bool)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let photo = DraftAttachment(relativePath: "photo.jpg", contentType: "image/jpeg", byteCount: 1)
    let draft = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "one", attachments: [photo]), owner: owner)
    try await uploads.save(manifest(photo.id, owner: owner))
    if unknownUpload {
      try await database.setUploadFormat(99)
    } else {
      let unknown = try await drafts.save(
        Draft(owner: owner.id, target: .newPost, text: "unreadable"), owner: owner)
      try await database.makeDraftUnreadable(unknown.id)
    }
    let revision = try #require(draft.revision)
    try await drafts.delete(draft.id, revision: revision, owner: owner)
    if unknownUpload { try await database.setUploadFormat(1) }
    #expect(try await uploads.manifest(task: photo.id, owner: owner) != nil)
  }
}

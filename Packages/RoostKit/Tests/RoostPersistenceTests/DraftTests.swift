import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

final class DraftTestBox<Value: Sendable>: Sendable {
  private let mutex: Mutex<Value>
  init(_ value: Value) { mutex = Mutex(value) }
  func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
    mutex.withLock { body(&$0) }
  }
}

struct DraftTests {

  /// A stored row keeps the number it was written with, and its payload may omit fields added
  /// since; it still reads as a draft, and the next save writes the current row.
  @Test @MainActor func storedDraftsWithoutDescriptionsReadAndDescriptionsSurviveRestart()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let id = UUID()
    let photo = UUID()
    let bytes = Data(
      """
      {"target":{"newPost":{}},"text":"old draft","attachments":[{
      "id":"\(photo.uuidString)","relativePath":"photo.png","contentType":"image/png",
      "byteCount":12,"upload":{"mediaID":"opaque-media","byteCount":12,"sha256":"digest",
      "uploadedAt":0}}]}
      """.utf8)
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    context.insert(
      DraftRecord(
        draftID: id, accountKey: owner.id.storageKey, formatVersion: 2, payload: bytes,
        updatedAt: Date(), revision: UUID()))
    try context.save()
    let store = DraftStore(persistence: try await PersistenceActor.open(url: url))
    var draft = try #require(try await store.drafts(owner: owner).drafts.first)
    #expect(draft.attachments[0].altText == nil)
    #expect(draft.attachments[0].upload?.altText == nil)
    draft.attachments[0].altText = "A bird on a branch. 🐦"
    draft.attachments[0].upload?.altText = .pending("A bird on a branch. 🐦")
    draft = try await store.save(draft, owner: owner)
    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await reopened.drafts(owner: owner).drafts == [draft])
    draft.attachments[0].upload?.altText = .confirmed("A bird on a branch. 🐦")
    draft = try await reopened.save(draft, owner: owner)
    let last = DraftStore(persistence: try await PersistenceActor.open(url: url))
    #expect(try await last.drafts(owner: owner).drafts == [draft])
    let check = ModelContext(try await PersistenceActor.makeContainer(url: url))
    #expect(
      try check.fetch(FetchDescriptor<DraftRecord>()).first?.formatVersion
        == DraftRecord.draftFormat)
  }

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

  private func reply(_ owner: AccountRef) -> Draft {
    Draft(
      owner: owner.id, target: .reply(PostIdentity(postID: "90071992547409931234")),
      text: "草稿 draft 🐦",
      attachments: [
        DraftAttachment(
          relativePath: "attachments/a.jpg", contentType: "image/jpeg", byteCount: 12),
        DraftAttachment(
          relativePath: "attachments/b.mp4", contentType: "video/mp4", byteCount: nil),
      ], updatedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test @MainActor
  func test_STORAGE_05_draftsKeepContextAcrossRestartAndUnreadableRowsStayRecoverable()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let saved = try await DraftStore(persistence: database).save(reply(owner), owner: owner)
    let reopened = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let restored = try await reopened.drafts(owner: owner)
    #expect(restored.drafts == [saved])
    #expect(restored.drafts.first?.target == .reply(PostIdentity(postID: "90071992547409931234")))
    #expect(
      restored.drafts.first?.attachments.map(\.relativePath) == [
        "attachments/a.jpg", "attachments/b.mp4",
      ])

    // A row that does not decode is listed as unreadable, never dropped or overwritten.
    let future = UUID()
    let bytes = Data(#"{"future":true}"#.utf8)
    let container = try await PersistenceActor.makeContainer(url: url)
    let context = ModelContext(container)
    context.insert(
      DraftRecord(
        draftID: future, accountKey: owner.id.storageKey,
        formatVersion: DraftRecord.draftFormat, payload: bytes,
        updatedAt: Date(), revision: UUID()))
    try context.save()
    let store = DraftStore(persistence: try await PersistenceActor.open(url: url))
    let batch = try await store.drafts(owner: owner)
    #expect(batch.drafts == [saved])
    #expect(batch.unreadable == [UnreadableDraft(id: future, owner: owner.id)])
    await #expect(throws: DecodingError.self) {
      try await store.save(
        Draft(id: future, owner: owner.id, target: .newPost, text: "older editor"), owner: owner)
    }
    let check = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let rows = try check.fetch(FetchDescriptor<DraftRecord>())
    #expect(rows.first { $0.draftID == future }?.payload == bytes)
  }

  @Test func revisionsOwnersAndRemovalDeleteDraftsSafely() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let first = try await install("100001", store: database)
    let second = try await install("100002", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(reply(first), owner: first)
    var edited = saved
    edited.text = "edited"
    let newer = try await store.save(edited, owner: first)
    let secondDraft = try await store.save(reply(second), owner: second)
    // An editor still holding the first revision cannot overwrite the newer text.
    await #expect(throws: DraftError.changed) { try await store.save(saved, owner: first) }
    await #expect(throws: DraftError.wrongOwner) { try await store.save(saved, owner: second) }
    #expect(try await store.drafts(owner: second).drafts == [secondDraft])
    await #expect(throws: DraftError.superseded) {
      try await store.drafts(owner: AccountRef(id: first.id, sessionGeneration: 0))
    }
    // Removing the account deletes its drafts while preserving the other account's drafts.
    let row = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == first.id })
    let plan = try await database.beginRemoval(account: first.id, expected: row.revision)
    try await database.completeRemoval(account: first.id, expected: plan.revision)
    await #expect(throws: DraftError.superseded) { try await store.drafts(owner: first) }
    #expect(try await store.drafts(owner: second).drafts == [secondDraft])
    let returning = try await install("100001", store: database, generation: 2)
    #expect(try await store.drafts(owner: returning).drafts.isEmpty)
    _ = newer
  }

  @Test func test_STORAGE_02_cacheCleanupNeverReachesDrafts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("db.store"))
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(reply(owner), owner: owner)
    let timelines = try TimelineFileCache(root: root)
    _ = try await timelines.cleanup(force: true)
    try await timelines.clear(account: owner.id)
    let media = try MediaDiskCache(persistence: database, root: root)
    await media.synchronizeAccount(owner)
    try await media.clear(scope: .account(owner.id), owner: owner)
    _ = try await media.cleanup(force: true)
    #expect(try await store.drafts(owner: owner).drafts == [saved])
  }

  @Test func test_PLATFORM_03_pickedFilesAreCopiedBeforeTheirTemporaryAccessEnds() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let picked = root.appendingPathComponent("IMG 0001.HEIC")
    let bytes = Data((0..<2048).map { UInt8($0 % 256) })
    try bytes.write(to: picked)
    let store = AttachmentStore(root: root.appendingPathComponent("support"))
    let owner = AccountID(userID: "100001")
    let attachment = try store.importFile(from: picked, owner: owner, contentType: "image/heic")
    #expect(attachment.relativePath == attachment.id.uuidString + ".heic")
    #expect(attachment.byteCount == 2048)
    // The picker's copy disappearing does not affect the draft's attachment.
    try FileManager.default.removeItem(at: picked)
    #expect(try Data(contentsOf: store.url(for: attachment, owner: owner)) == bytes)
    #expect(throws: AttachmentError.sourceUnavailable) {
      try store.importFile(from: picked, owner: owner, contentType: nil)
    }
    #expect(throws: AttachmentError.invalidReference) {
      try store.url(for: attachment, owner: AccountID(userID: "100002"))
    }
    for path in ["../\(attachment.relativePath)", "/etc/hosts", ".staging-x", ""] {
      #expect(throws: AttachmentError.invalidReference) {
        try store.url(
          for: DraftAttachment(
            id: attachment.id, relativePath: path, contentType: nil, byteCount: nil),
          owner: owner)
      }
    }
    let directory = try store.url(for: attachment, owner: owner).deletingLastPathComponent()
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path) == [
        attachment.relativePath
      ])
    try store.remove(attachment, owner: owner)
    #expect(throws: AttachmentError.invalidReference) {
      try store.url(for: attachment, owner: owner)
    }
  }

  @Test @MainActor
  func draftsListReadFromMainActorPreservesSnapshotOrderingAndSessionBounds() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)

    let older = try await store.save(
      Draft(
        owner: owner.id, target: .newPost, text: "older",
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000)), owner: owner)
    let newer = try await store.save(
      Draft(
        owner: owner.id, target: .newPost, text: "newer",
        updatedAt: Date(timeIntervalSince1970: 1_700_000_100)), owner: owner)
    _ = try await store.beginPublication(newer, owner: owner)

    let savedThread = try await threads.save(
      ThreadDraft(
        owner: owner.id,
        items: [
          Draft(owner: owner.id, target: .newPost, text: "part 1"),
          Draft(owner: owner.id, target: .newPost, text: "part 2"),
        ]), owner: owner)
    let grant = try await threads.begin(savedThread, owner: owner)
    let nextItem = try #require(try await threads.prepareNext(grant, owner: owner))
    _ = try await threads.beginPublication(nextItem, grant: grant, owner: owner)
    await threads.end(grant)

    let abstractStore: any DraftStoring = store
    let batch = try await abstractStore.drafts(owner: owner)
    #expect(batch.drafts == [newer, older])
    #expect(batch.threads == [savedThread])
    #expect(batch.unreadable.isEmpty)
    let snapshot = try #require(batch.publicationSnapshot)
    #expect(snapshot.storeID == ObjectIdentifier(database))
    #expect(snapshot.owner == owner)
    #expect(snapshot.receiptDraftIDs == [newer.id, nextItem.id])

    let superseded = AccountRef(id: owner.id, sessionGeneration: 2)
    await store.synchronize(superseded)
    await #expect(throws: DraftError.superseded) { try await store.drafts(owner: owner) }

    let batches = try await withThrowingTaskGroup(of: DraftBatch.self) { group in
      for _ in 0..<4 {
        group.addTask { try await store.drafts(owner: superseded) }
      }
      var results: [DraftBatch] = []
      for try await item in group { results.append(item) }
      return results
    }
    #expect(batches.count == 4)
    #expect(
      batches.allSatisfy {
        $0.drafts == [newer, older] && $0.threads == [savedThread]
          && $0.publicationSnapshot?.owner == superseded
      })
  }

  @Test @MainActor
  func cancelledDraftsReadPropagatesCancellationWithoutAdvancingSessionGeneration() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    let saved = try await store.save(reply(owner), owner: owner)
    let futureSession = AccountRef(id: owner.id, sessionGeneration: 2)

    let cancelled = Task { @MainActor in
      try await store.drafts(owner: futureSession)
    }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }

    // Cancellation prevented the read from synchronizing a higher generation onto the store.
    let batch = try await store.drafts(owner: owner)
    #expect(batch.drafts == [saved])
  }

  @Test @MainActor
  func draftStoreOperationsFromMainActorRunOffMainThreadAndHonorPreCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("detached-drafts.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("100001", store: database)
    let store = DraftStore(persistence: database)
    #if DEBUG
      let actorEntries = DraftTestBox<[Bool]>([])
      await database.observeDraftOperations(onActorEntry: { onMain in
        actorEntries.withLock { $0.append(onMain) }
      })
    #endif

    let saved = try await store.save(reply(owner), owner: owner)
    #expect(try await store.drafts(owner: owner).drafts == [saved])
    #expect(try await store.draft(saved.id, owner: owner) == saved)
    var edited = saved
    edited.text = "updated off main"
    let updated = try await store.save(edited, owner: owner)
    let updatedRevision = try #require(updated.revision)
    let removedFiles = try await store.delete(updated.id, revision: updatedRevision, owner: owner)
    #expect(removedFiles.count == 2)
    #if DEBUG
      let recorded = actorEntries.withLock { $0 }
      #expect(recorded.count == 5)
      #expect(recorded.allSatisfy { !$0 })
    #endif

    // Pre-cancelled mutations propagate cancellation without entering the actor or advancing
    // session generation.
    let kept = try await store.save(reply(owner), owner: owner)
    let keptRevision = try #require(kept.revision)
    #if DEBUG
      let countBeforeCancel = actorEntries.withLock { $0.count }
    #endif
    let futureSession = AccountRef(id: owner.id, sessionGeneration: 2)

    let cancelledSave = Task { @MainActor in
      try await store.save(reply(futureSession), owner: futureSession)
    }
    cancelledSave.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledSave.value }

    let cancelledDelete = Task { @MainActor in
      try await store.delete(kept.id, revision: keptRevision, owner: futureSession)
    }
    cancelledDelete.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledDelete.value }

    #if DEBUG
      #expect(actorEntries.withLock { $0.count } == countBeforeCancel)
    #endif
    #expect(try await store.draft(kept.id, owner: owner) == kept)
  }
}

#if DEBUG
  extension PersistenceActor {
    func observeDraftOperations(
      onActorEntry: (@Sendable (Bool) -> Void)? = nil,
      onNeighborScan: (@Sendable () -> Void)? = nil
    ) {
      draftActorEntry = onActorEntry
      draftNeighborScan = onNeighborScan
    }
  }
#endif

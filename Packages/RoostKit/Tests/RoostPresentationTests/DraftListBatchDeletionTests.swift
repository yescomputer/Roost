import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostTestSupport
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct DraftListBatchDeletionTests {
  private struct Fixture {
    let owner: AccountRef
    let database: PersistenceActor
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let attachments: AttachmentStore
    let root: URL
  }

  private func setup(userID: String = "batch-delete-list") async throws -> Fixture {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = AccountRef(id: AccountID(userID: userID), sessionGeneration: 1)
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
    return Fixture(
      owner: owner, database: database, drafts: DraftStore(persistence: database),
      threads: ThreadDraftStore(persistence: database), attachments: AttachmentStore(root: root),
      root: root)
  }

  private func importImage(_ f: Fixture, name: String) throws -> (DraftAttachment, URL) {
    try FileManager.default.createDirectory(at: f.root, withIntermediateDirectories: true)
    let source = f.root.appendingPathComponent(name)
    try Data("synthetic-image-\(name)".utf8).write(to: source)
    let attachment = try f.attachments.importFile(
      from: source, owner: f.owner, contentType: "image/jpeg")
    let storedURL = try f.attachments.url(for: attachment, owner: f.owner.id)
    return (attachment, storedURL)
  }

  private func thread(_ owner: AccountID, prefix: String, attachments: [[DraftAttachment]] = [])
    -> ThreadDraft
  {
    ThreadDraft(
      owner: owner,
      items: [
        Draft(
          owner: owner, target: .newPost, text: "\(prefix) part 1",
          attachments: attachments.first ?? []),
        Draft(
          owner: owner, target: .newPost, text: "\(prefix) part 2",
          attachments: attachments.count > 1 ? attachments[1] : []),
      ])
  }

  private func coordinators(_ f: Fixture, publisher: any PostCreating) throws
    -> (PublishCoordinator, ThreadPublishCoordinator)
  {
    let publishing = PublishCoordinator(
      drafts: f.drafts, attachments: f.attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: f.root.appendingPathComponent("segments")),
      publisher: publisher, category: { _, _ in nil }, threadDrafts: f.threads)
    let threadPublishing = ThreadPublishCoordinator(
      threads: f.threads, drafts: f.drafts, publishing: publishing,
      verifier: UnavailableBatchDeleteThreadVerifier())
    return (publishing, threadPublishing)
  }

  @Test func mixedMultiSelectCommitPreservesSharedFilesAndSupportsUndo() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }

    let (uniquePostAtt, uniquePostURL) = try importImage(f, name: "unique-post.jpg")
    let (sharedSurvivingAtt, sharedSurvivingURL) = try importImage(f, name: "shared-surviving.jpg")
    let (pollUniqueAtt, pollUniqueURL) = try importImage(f, name: "poll-unique.jpg")
    let (batchSharedAtt, batchSharedURL) = try importImage(f, name: "batch-shared.jpg")
    let (threadUniqueAtt, threadUniqueURL) = try importImage(f, name: "thread-unique.jpg")

    let post1 = try await f.drafts.save(
      Draft(
        owner: f.owner.id, target: .newPost, text: "Post 1",
        attachments: [uniquePostAtt, sharedSurvivingAtt]),
      owner: f.owner)
    let post2 = try await f.drafts.save(
      Draft(
        owner: f.owner.id, target: .newPost, text: "Post 2",
        poll: DraftPoll(
          choices: [
            DraftPoll.Choice(label: "A", image: pollUniqueAtt),
            DraftPoll.Choice(label: "B", image: batchSharedAtt),
          ],
          durationMinutes: 1440, imageIntent: true)),
      owner: f.owner)
    let surviving = try await f.drafts.save(
      Draft(
        owner: f.owner.id, target: .newPost, text: "Surviving",
        attachments: [sharedSurvivingAtt]),
      owner: f.owner)
    let group = try await f.threads.save(
      thread(
        f.owner.id, prefix: "Merged",
        attachments: [[threadUniqueAtt, batchSharedAtt], []]),
      owner: f.owner)

    let list = DraftListModel(owner: f.owner, store: f.drafts, threadStore: f.threads)
    await list.load()
    #expect(list.activities.count == 3 && list.currentThreads == [group])

    list.stageDeletion(post1)
    list.stageDeletion(post2)
    list.stageDeletion(group)
    list.stageDeletion(surviving)
    #expect(list.activities.isEmpty && list.currentThreads.isEmpty && list.canUndoDeletion)
    let files = [uniquePostURL, sharedSurvivingURL, pollUniqueURL, batchSharedURL, threadUniqueURL]
    // Staging only hides rows: every record and attachment file stays until the commit.
    let staged = try await f.drafts.drafts(owner: f.owner)
    #expect(Set(staged.drafts.map(\.id)) == Set([post1, post2, surviving].map(\.id)))
    #expect(staged.threads.map(\.id) == [group.id])
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

    // Undo restores the last staged item without touching persistence or files.
    list.undoDeletion()
    #expect(list.activities.map(\.id) == [surviving.id] && list.canUndoDeletion)
    #expect(try await f.drafts.drafts(owner: f.owner) == staged)
    #expect(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

    #expect(await list.commitDeletions(attachments: f.attachments))
    #expect(!list.deletionFailed && !list.canUndoDeletion && !list.committingDeletions)
    #expect(list.drafts == [surviving] && list.threads.isEmpty)
    #expect(list.activities.map(\.id) == [surviving.id] && list.currentThreads.isEmpty)

    #expect(!FileManager.default.fileExists(atPath: uniquePostURL.path))
    #expect(!FileManager.default.fileExists(atPath: pollUniqueURL.path))
    #expect(!FileManager.default.fileExists(atPath: batchSharedURL.path))
    #expect(!FileManager.default.fileExists(atPath: threadUniqueURL.path))
    #expect(FileManager.default.fileExists(atPath: sharedSurvivingURL.path))

    let stored = try await f.drafts.drafts(owner: f.owner)
    #expect(stored.drafts == [surviving] && stored.threads.isEmpty)
  }

  @Test func conflictAndProtectedDraftsFallBackToPartialSuccessAndReload() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }

    let (okPostAtt, okPostURL) = try importImage(f, name: "ok-post.jpg")
    let (conflictAtt, conflictURL) = try importImage(f, name: "conflict.jpg")
    let (uncertainAtt, uncertainURL) = try importImage(f, name: "uncertain.jpg")
    let (okThreadAtt, okThreadURL) = try importImage(f, name: "ok-thread.jpg")
    let (protectedThreadAtt, protectedThreadURL) = try importImage(f, name: "protected-thread.jpg")

    let okPost = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "OK post", attachments: [okPostAtt]),
      owner: f.owner)
    let conflictPost = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Conflict old", attachments: [conflictAtt]),
      owner: f.owner)
    let runningPost = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Running post"), owner: f.owner)
    let uncertainPost = try await f.drafts.save(
      Draft(
        owner: f.owner.id, target: .newPost, text: "Uncertain post",
        attachments: [uncertainAtt]),
      owner: f.owner)
    let okThread = try await f.threads.save(
      thread(f.owner.id, prefix: "OK thread", attachments: [[okThreadAtt], []]), owner: f.owner)
    let protectedThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Protected thread", attachments: [[protectedThreadAtt], []]),
      owner: f.owner)

    let publisher = PausedBatchDeletePublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    let list = DraftListModel(
      owner: f.owner, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    let pubObserver = Task { await list.observePublications() }
    defer { pubObserver.cancel() }

    await list.load()
    list.stageDeletion(okPost)
    list.stageDeletion(conflictPost)
    list.stageDeletion(runningPost)
    list.stageDeletion(uncertainPost)
    list.stageDeletion(okThread)
    list.stageDeletion(protectedThread)

    // Mutate after staging: edit conflictPost, start publishing runningPost, claim uncertainPost,
    // and claim an unconfirmed receipt on protectedThread.
    var edited = conflictPost
    edited.text = "Conflict newer"
    let newerConflict = try await f.drafts.save(edited, owner: f.owner)

    _ = try await publishing.start(runningPost, owner: f.owner)
    await publisher.entered()

    _ = try await f.drafts.beginPublication(uncertainPost, owner: f.owner)

    let grant = try await f.threads.begin(protectedThread, owner: f.owner)
    let nextItem = try #require(try await f.threads.prepareNext(grant, owner: f.owner))
    _ = try await f.threads.beginPublication(nextItem, grant: grant, owner: f.owner)
    await f.threads.end(grant)

    let committed = await list.commitDeletions(attachments: f.attachments)
    #expect(!committed && list.deletionFailed)

    // Valid items succeeded via fallback; conflicting & protected items stayed and reloaded.
    #expect(!FileManager.default.fileExists(atPath: okPostURL.path))
    #expect(!FileManager.default.fileExists(atPath: okThreadURL.path))
    #expect(FileManager.default.fileExists(atPath: conflictURL.path))
    #expect(FileManager.default.fileExists(atPath: uncertainURL.path))
    #expect(FileManager.default.fileExists(atPath: protectedThreadURL.path))

    #expect(
      Set(list.drafts.map(\.id)) == [newerConflict.id, runningPost.id, uncertainPost.id])
    #expect(list.drafts.first(where: { $0.id == newerConflict.id })?.text == "Conflict newer")
    #expect(list.threads == [protectedThread])

    await publisher.release()
    try await waitForObservation {
      list.activities.first(where: { $0.id == runningPost.id })?.publication?.phase.isRunning
        == false
    }
  }

  @Test func distinctBackingStoresAndFallbackDoublesStayIsolated() async throws {
    let first = try await setup(userID: "store-isolation")
    let second = try await setup(userID: "store-isolation")
    defer {
      try? FileManager.default.removeItem(at: first.root)
      try? FileManager.default.removeItem(at: second.root)
    }

    // 1. Two distinct batch-capable PersistenceActors never cross-merge posts and threads.
    let (splitPostAtt, splitPostURL) = try importImage(first, name: "split-batch-post.jpg")
    let (splitThreadAtt, splitThreadURL) = try importImage(first, name: "split-batch-thread.jpg")
    let splitPost = try await first.drafts.save(
      Draft(
        owner: first.owner.id, target: .newPost, text: "DB 1 batch post",
        attachments: [splitPostAtt]),
      owner: first.owner)
    let splitGroup = try await second.threads.save(
      thread(first.owner.id, prefix: "DB 2 batch thread", attachments: [[splitThreadAtt], []]),
      owner: first.owner)

    let splitBatchStore = DistinctBatchListingDraftStore(
      drafts: first.drafts, threads: second.threads)
    let splitBatchList = DraftListModel(
      owner: first.owner, store: splitBatchStore, threadStore: second.threads)
    await splitBatchList.load()
    splitBatchList.stageDeletion(splitPost)
    splitBatchList.stageDeletion(splitGroup)
    #expect(await splitBatchList.commitDeletions(attachments: first.attachments))
    let recordedRequests = await splitBatchStore.batchRequests
    #expect(recordedRequests.count == 1)
    #expect(recordedRequests.first?.drafts.map(\.id) == [splitPost.id])
    #expect(recordedRequests.first?.threads.isEmpty == true)
    #expect(try await first.drafts.drafts(owner: first.owner).drafts.isEmpty)
    #expect(try await second.drafts.drafts(owner: first.owner).threads.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: splitPostURL.path))
    #expect(!FileManager.default.fileExists(atPath: splitThreadURL.path))

    // 2. Plain DraftStoring double (non-batch) falls back conservatively to per-item delete.
    let (postAtt, postURL) = try importImage(first, name: "isolated-post.jpg")
    let (threadAtt, threadURL) = try importImage(first, name: "isolated-thread.jpg")
    let post = try await first.drafts.save(
      Draft(owner: first.owner.id, target: .newPost, text: "DB 1 post", attachments: [postAtt]),
      owner: first.owner)
    let group = try await second.threads.save(
      thread(first.owner.id, prefix: "DB 2 thread", attachments: [[threadAtt], []]),
      owner: first.owner)

    let splitList = DraftListModel(
      owner: first.owner,
      store: CombinedListingDraftStore(drafts: first.drafts, threads: second.threads),
      threadStore: second.threads)
    await splitList.load()
    splitList.stageDeletion(post)
    splitList.stageDeletion(group)
    #expect(await splitList.commitDeletions(attachments: first.attachments))
    #expect(try await first.drafts.drafts(owner: first.owner).drafts.isEmpty)
    #expect(try await second.drafts.drafts(owner: first.owner).threads.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: postURL.path))
    #expect(!FileManager.default.fileExists(atPath: threadURL.path))

    // 3. Batch commit failure falls back to per-item deletion without premature file deletion.
    let (fallbackAtt1, fallbackURL1) = try importImage(first, name: "fallback-1.jpg")
    let (fallbackAtt2, fallbackURL2) = try importImage(first, name: "fallback-2.jpg")
    let keepIfFailed = try await first.drafts.save(
      Draft(
        owner: first.owner.id, target: .newPost, text: "Fallback 1",
        attachments: [fallbackAtt1]),
      owner: first.owner)
    let staleTarget = try await first.drafts.save(
      Draft(
        owner: first.owner.id, target: .newPost, text: "Fallback 2",
        attachments: [fallbackAtt2]),
      owner: first.owner)
    let failingBatchStore = FailingBatchDraftStore(base: first.drafts)
    let fallbackList = DraftListModel(owner: first.owner, store: failingBatchStore)
    await fallbackList.load()
    fallbackList.stageDeletion(keepIfFailed)
    fallbackList.stageDeletion(staleTarget)

    var modified = staleTarget
    modified.text = "Modified before commit"
    let updated = try await first.drafts.save(modified, owner: first.owner)

    #expect(!(await fallbackList.commitDeletions(attachments: first.attachments)))
    #expect(fallbackList.deletionFailed)
    #expect(await failingBatchStore.batchAttempts == 1)
    #expect(!FileManager.default.fileExists(atPath: fallbackURL1.path))
    #expect(FileManager.default.fileExists(atPath: fallbackURL2.path))
    #expect(fallbackList.drafts == [updated])
  }

  @Test func supersededSessionAbortsBatchDeletionWithoutMutatingStorageOrFiles() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }

    let (att1, url1) = try importImage(f, name: "superseded-1.jpg")
    let (att2, url2) = try importImage(f, name: "superseded-2.jpg")
    let draft1 = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Session 1 A", attachments: [att1]),
      owner: f.owner)
    let draft2 = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Session 1 B", attachments: [att2]),
      owner: f.owner)

    let list = DraftListModel(owner: f.owner, store: f.drafts, threadStore: f.threads)
    await list.load()
    list.stageDeletion(draft1)
    list.stageDeletion(draft2)

    let newerOwner = AccountRef(id: f.owner.id, sessionGeneration: 2)
    await f.drafts.synchronize(newerOwner)

    #expect(!(await list.commitDeletions(attachments: f.attachments)))
    #expect(list.deletionFailed)
    #expect(FileManager.default.fileExists(atPath: url1.path))
    #expect(FileManager.default.fileExists(atPath: url2.path))
    let survivingIDs = Set(try await f.drafts.drafts(owner: newerOwner).drafts.map(\.id))
    #expect(survivingIDs == [draft1.id, draft2.id])
  }
}

private struct UnavailableBatchDeleteThreadVerifier: ThreadPostVerifying {
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw ThreadDetailError.unconfirmed
  }
}

/// Batch-capable `DraftStoring` double whose `batchDeletionStoreID` identifies `drafts`,
/// while listing threads from a distinct `ThreadDraftStore` to verify cross-store merge isolation.
private actor DistinctBatchListingDraftStore: DraftStoring, DraftBatchDeleting {
  let drafts: DraftStore
  let threads: ThreadDraftStore
  private(set) var batchRequests: [DraftBatchDeletionRequest] = []

  init(drafts: DraftStore, threads: ThreadDraftStore) {
    self.drafts = drafts
    self.threads = threads
  }

  nonisolated var batchDeletionStoreID: ObjectIdentifier {
    drafts.batchDeletionStoreID
  }
  func validateOwner(_ owner: AccountRef) async throws {
    try await drafts.validateOwner(owner)
  }
  func drafts(owner: AccountRef) async throws -> DraftBatch {
    let postBatch = try await drafts.drafts(owner: owner)
    let threadBatch = try await DraftStore(persistence: threads.persistence).drafts(owner: owner)
    return DraftBatch(
      drafts: postBatch.drafts,
      unreadable: postBatch.unreadable + threadBatch.unreadable,
      threads: threadBatch.threads)
  }
  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await drafts.draft(id, owner: owner)
  }
  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await drafts.save(draft, owner: owner)
  }
  @discardableResult
  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
    try await drafts.delete(id, revision: revision, owner: owner)
  }
  func deleteBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) async throws -> [DraftAttachment] {
    batchRequests.append(request)
    return try await drafts.deleteBatch(request, owner: owner)
  }
}

/// Plain `DraftStoring` double (intentionally not conforming to `DraftBatchDeleting`) that lists
/// drafts from one store and threads from another to exercise conservative non-batch fallback.
struct CombinedListingDraftStore: DraftStoring {
  let drafts: DraftStore
  let threads: ThreadDraftStore

  func validateOwner(_ owner: AccountRef) async throws {
    try await drafts.validateOwner(owner)
  }
  func drafts(owner: AccountRef) async throws -> DraftBatch {
    let postBatch = try await drafts.drafts(owner: owner)
    let threadBatch = try await DraftStore(persistence: threads.persistence).drafts(owner: owner)
    return DraftBatch(
      drafts: postBatch.drafts,
      unreadable: postBatch.unreadable + threadBatch.unreadable,
      threads: threadBatch.threads)
  }
  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await drafts.draft(id, owner: owner)
  }
  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await drafts.save(draft, owner: owner)
  }
  @discardableResult
  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
    try await drafts.delete(id, revision: revision, owner: owner)
  }
}

/// Simulates a batch commit failure before commit to verify fallback to per-item deletion.
private actor FailingBatchDraftStore: DraftStoring, DraftBatchDeleting {
  private struct SimulatedCommitFailure: Error {}

  let base: DraftStore
  private(set) var batchAttempts = 0

  init(base: DraftStore) { self.base = base }

  nonisolated var batchDeletionStoreID: ObjectIdentifier {
    base.batchDeletionStoreID
  }
  func validateOwner(_ owner: AccountRef) async throws {
    try await base.validateOwner(owner)
  }
  func drafts(owner: AccountRef) async throws -> DraftBatch {
    try await base.drafts(owner: owner)
  }
  func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
    try await base.draft(id, owner: owner)
  }
  func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
    try await base.save(draft, owner: owner)
  }
  @discardableResult
  func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
    try await base.delete(id, revision: revision, owner: owner)
  }
  func deleteBatch(
    _ request: DraftBatchDeletionRequest, owner: AccountRef
  ) async throws -> [DraftAttachment] {
    batchAttempts += 1
    throw SimulatedCommitFailure()
  }
}

private actor PausedBatchDeletePublisher: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .threadItem] }
  private var waiting: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard, .threadItem:
      try await beforeSend()
      onDispatched()
      await withCheckedContinuation { continuation in
        waiting = continuation
        for arrival in arrivals { arrival.resume() }
        arrivals.removeAll()
      }
      return PostIdentity(postID: "paused-batch-delete-post")
    default:
      throw PublishingError.unavailable
    }
  }

  func entered() async {
    if waiting == nil { await withCheckedContinuation { arrivals.append($0) } }
  }

  func release() {
    waiting?.resume()
    waiting = nil
  }
}

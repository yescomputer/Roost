import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostTestSupport
import Testing

@testable import RoostUI

@Suite(.timeLimit(.minutes(1))) @MainActor struct DraftListBatchRestoreTests {
  private struct Fixture {
    let owner: AccountRef
    let database: PersistenceActor
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let attachments: AttachmentStore
    let root: URL
  }

  private func setup(userID: String = "batch-draft-list") async throws -> Fixture {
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

  private func coordinators(
    _ f: Fixture, publisher: any PostCreating
  ) throws -> (PublishCoordinator, ThreadPublishCoordinator) {
    let publishing = PublishCoordinator(
      drafts: f.drafts, attachments: f.attachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: f.root.appendingPathComponent("segments")),
      publisher: publisher, category: { _, _ in nil }, threadDrafts: f.threads)
    let threadPublishing = ThreadPublishCoordinator(
      threads: f.threads, drafts: f.drafts, publishing: publishing,
      verifier: UnavailableThreadVerifier())
    return (publishing, threadPublishing)
  }

  private func thread(_ owner: AccountID, prefix: String) -> ThreadDraft {
    ThreadDraft(
      owner: owner,
      items: [
        Draft(owner: owner, target: .newPost, text: "\(prefix) part 1"),
        Draft(owner: owner, target: .newPost, text: "\(prefix) part 2"),
      ])
  }

  @Test func batchRestoreHandlesAllDraftStatesWithoutRepublishing() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var plain: [Draft] = []
    for index in 0..<5 {
      plain.append(
        try await f.drafts.save(
          Draft(owner: f.owner.id, target: .newPost, text: "Plain \(index)"), owner: f.owner))
    }
    let uncertain = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Uncertain draft"), owner: f.owner)
    let uncertainReceipt = try await f.drafts.beginPublication(uncertain, owner: f.owner)

    let community = try await f.drafts.save(
      Draft(
        owner: f.owner.id,
        target: .community(CommunityDraftTarget(id: "comm-1", name: "Community", broadcast: true)),
        text: "Community post"), owner: f.owner)
    let verifyReceipt = try await f.drafts.beginPublication(
      community, owner: f.owner, requiresCommunityVerification: true)
    let verifyPost = PostIdentity(postID: "post-needs-verification")
    try await f.drafts.confirmPublication(verifyReceipt, post: verifyPost, owner: f.owner)

    let confirmed = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Confirmed pending cleanup"),
      owner: f.owner)
    let confirmedReceipt = try await f.drafts.beginPublication(confirmed, owner: f.owner)
    let confirmedPost = PostIdentity(postID: "post-confirmed")
    try await f.drafts.confirmPublication(confirmedReceipt, post: confirmedPost, owner: f.owner)

    let earlierBase = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Original published text"),
      owner: f.owner)
    let earlierReceipt = try await f.drafts.beginPublication(earlierBase, owner: f.owner)
    let earlierPost = PostIdentity(postID: "post-earlier")
    try await f.drafts.confirmPublication(earlierReceipt, post: earlierPost, owner: f.owner)
    var editedLater = earlierBase
    editedLater.text = "Edited after confirmation"
    let confirmedEarlier = try await f.drafts.save(editedLater, owner: f.owner)

    let running = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "In-flight running draft"),
      owner: f.owner)

    let publisher = PausedBatchPublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    _ = try await publishing.start(running, owner: f.owner)
    await publisher.entered()

    let list = DraftListModel(
      owner: f.owner, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    let observer = Task { await list.observePublications() }
    defer { observer.cancel() }

    await list.load()
    try await waitForObservation { list.publications.count == 5 }

    let byID = Dictionary(uniqueKeysWithValues: list.activities.map { ($0.id, $0) })
    for draft in plain {
      let row = try #require(byID[draft.id])
      #expect(row.publication == nil && row.canDelete && row.canOpen)
    }
    let uncertainRow = try #require(byID[uncertain.id])
    #expect(uncertainRow.publication?.phase == .failed(.publishing))
    #expect(uncertainRow.publication?.publicationAttempt == uncertainReceipt.attempt)
    #expect(!uncertainRow.canDelete && uncertainRow.canOpen)

    let verifyRow = try #require(byID[community.id])
    #expect(verifyRow.publication?.phase == .needsVerification(verifyPost))
    #expect(!verifyRow.canDelete)

    let confirmedRow = try #require(byID[confirmed.id])
    #expect(confirmedRow.publication?.phase == .completed(confirmedPost))
    #expect(!confirmedRow.canOpen && !confirmedRow.canDelete)
    #expect(try await f.drafts.draft(confirmed.id, owner: f.owner) == nil)

    let earlierRow = try #require(byID[confirmedEarlier.id])
    #expect(earlierRow.publication?.phase == .confirmedEarlier(earlierPost))
    #expect(earlierRow.canOpen && !earlierRow.canDelete)
    #expect(try await f.drafts.draft(confirmedEarlier.id, owner: f.owner) == confirmedEarlier)

    let runningRow = try #require(byID[running.id])
    #expect(runningRow.publication?.phase == .publishing)
    #expect(!runningRow.canDelete)

    // Only the explicitly started running draft called create; restore never republishes.
    #expect(await publisher.calls == 1)
    await publisher.release()
    try await waitForObservation {
      list.activities.first(where: { $0.id == running.id })?.publication?.phase.isRunning == false
    }
    #expect(await publisher.calls == 1)
  }

  @Test func reloadDetectsNewReceiptForIdenticalDraftAndThreadContent() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let savedDraft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Unchanged draft text"), owner: f.owner)
    let savedThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Unchanged"), owner: f.owner)

    let publisher = PausedBatchPublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    let list = DraftListModel(
      owner: f.owner, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    let pubObserver = Task { await list.observePublications() }
    let threadObserver = Task { await list.observeThreads() }
    defer {
      pubObserver.cancel()
      threadObserver.cancel()
    }

    await list.load()
    #expect(list.activities.count == 1 && list.activities[0].publication == nil)
    #expect(list.currentThreads == [savedThread] && list.threadPublications.isEmpty)
    #expect(list.canDelete(savedThread))

    // Persist receipts directly without changing any Draft or ThreadDraft fields.
    let draftReceipt = try await f.drafts.beginPublication(savedDraft, owner: f.owner)
    let grant = try await f.threads.begin(savedThread, owner: f.owner)
    let firstItem = try #require(try await f.threads.prepareNext(grant, owner: f.owner))
    let threadReceipt = try await f.threads.beginPublication(
      firstItem, grant: grant, owner: f.owner)
    await f.threads.end(grant)

    let reread = try await f.drafts.drafts(owner: f.owner)
    #expect(reread.drafts == [savedDraft] && reread.threads == [savedThread])

    await list.load()
    try await waitForObservation {
      list.activities.first?.publication?.publicationAttempt == draftReceipt.attempt
        && list.threadPublication(for: savedThread.id)?.phase == .uncertain(threadReceipt.attempt)
    }
    #expect(list.activities.first?.canDelete == false)
    #expect(!list.canDelete(savedThread))
    #expect(await publisher.calls == 0)
  }

  @Test func batchThreadRestoreCoalescesNotificationsSkipsIdleJobsAndPreservesRunningAndFailed()
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var idleThreads: [ThreadDraft] = []
    for index in 0..<5 {
      idleThreads.append(
        try await f.threads.save(thread(f.owner.id, prefix: "Idle \(index)"), owner: f.owner))
    }

    let completedThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Completed"), owner: f.owner)
    let completeGrant = try await f.threads.begin(completedThread, owner: f.owner)
    var parent: PostIdentity?
    var conversation: PostIdentity?
    for index in 0..<2 {
      let item = try #require(try await f.threads.prepareNext(completeGrant, owner: f.owner))
      let receipt = try await f.threads.beginPublication(
        item, grant: completeGrant, owner: f.owner)
      let post = PostIdentity(postID: "thread-complete-\(index)")
      try await f.drafts.confirmPublication(receipt, post: post, owner: f.owner)
      let conv = conversation ?? post
      conversation = conv
      _ = try await f.threads.confirm(
        ThreadPostConfirmation(
          itemID: item.id, post: post, author: UserIdentity(userID: f.owner.id.userID),
          parent: parent, conversation: conv), grant: completeGrant, owner: f.owner)
      parent = post
    }
    await f.threads.end(completeGrant)

    let uncertainThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Uncertain"), owner: f.owner)
    let uncertainGrant = try await f.threads.begin(uncertainThread, owner: f.owner)
    let uncertainItem = try #require(
      try await f.threads.prepareNext(uncertainGrant, owner: f.owner))
    let uncertainReceipt = try await f.threads.beginPublication(
      uncertainItem, grant: uncertainGrant, owner: f.owner)
    await f.threads.end(uncertainGrant)

    let verifyThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Verify"), owner: f.owner)
    let verifyGrant = try await f.threads.begin(verifyThread, owner: f.owner)
    let verifyItem = try #require(try await f.threads.prepareNext(verifyGrant, owner: f.owner))
    let verifyReceipt = try await f.threads.beginPublication(
      verifyItem, grant: verifyGrant, owner: f.owner)
    let verifyPost = PostIdentity(postID: "thread-verify-0")
    try await f.drafts.confirmPublication(verifyReceipt, post: verifyPost, owner: f.owner)
    await f.threads.end(verifyGrant)

    let runningThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Running"), owner: f.owner)

    let publisher = PausedBatchPublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    _ = try await threadPublishing.start(runningThread, owner: f.owner)
    await publisher.entered()

    let stream = await threadPublishing.updates(owner: f.owner)
    var iterator = stream.makeAsyncIterator()
    let initial = try #require(await iterator.next())
    #expect(initial.map(\.id) == [runningThread.id])

    let list = DraftListModel(
      owner: f.owner, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    let observer = Task { await list.observeThreads() }
    defer { observer.cancel() }

    await list.load()
    // All 3 newly restored non-idle threads arrive in one coalesced batch emission, with no
    // idle jobs retained for the 5 untouched threads and the running thread preserved.
    let batchUpdate = try #require(await iterator.next())
    #expect(batchUpdate.count == 4)
    #expect(await threadPublishing.tasks(owner: f.owner).count == 4)
    try await waitForObservation { list.threadPublications.count == 4 }

    for idle in idleThreads {
      #expect(list.threadPublication(for: idle.id) == nil)
      #expect(list.canDelete(idle))
      var stale = idle
      stale.revision = UUID()
      #expect(!list.canDelete(stale))
    }
    #expect(list.threadPublication(for: completedThread.id)?.phase == .completed)
    #expect(list.canDelete(try #require(list.currentThreads.first { $0.id == completedThread.id })))
    #expect(
      list.threadPublication(for: uncertainThread.id)?.phase == .uncertain(uncertainReceipt.attempt)
    )
    #expect(!list.canDelete(uncertainThread))
    #expect(list.threadPublication(for: verifyThread.id)?.phase == .needsVerification(verifyPost))
    #expect(!list.canDelete(verifyThread))
    #expect(list.threadPublication(for: runningThread.id)?.phase.isRunning == true)
    #expect(!list.canDelete(runningThread))

    // Clearing the uncertain receipt directly in persistence refreshes on reload (and proves no
    // extra queued emissions preceded it from the first batch restore).
    let ackGrant = try await f.threads.begin(uncertainThread, owner: f.owner)
    let clearedGroup = try await f.threads.acknowledgeNotSent(
      uncertainItem.id, attempt: uncertainReceipt.attempt, grant: ackGrant, owner: f.owner)
    await f.threads.end(ackGrant)
    await list.load()
    let refreshed = try #require(await iterator.next())
    #expect(refreshed.first(where: { $0.id == uncertainThread.id })?.phase == .idle)
    try await waitForObservation {
      list.threadPublication(for: uncertainThread.id)?.phase == .idle
        && list.currentThreads.contains(clearedGroup)
    }
    #expect(list.canDelete(clearedGroup))

    // Stop the running thread cleanly; it finishes the in-flight part and stops before part 2.
    await list.stopThread(runningThread.id)
    await publisher.release()
    try await waitForObservation {
      list.threadPublication(for: runningThread.id)?.phase == .stopped
    }
    #expect(await publisher.calls == 1)

    // A journal-free .failed thread stays .failed across identical reloads, then clears on edit.
    var broken = idleThreads[0]
    broken.items[0].attachments = [
      DraftAttachment(relativePath: "missing.png", contentType: "image/png", byteCount: 8)
    ]
    broken = try await f.threads.save(broken, owner: f.owner)
    _ = try await threadPublishing.start(broken, owner: f.owner)
    try await waitForObservation {
      if case .failed? = list.threadPublication(for: broken.id)?.phase { true } else { false }
    }
    await list.load()
    if case .failed? = list.threadPublication(for: broken.id)?.phase {
      // Preserved across reload when group is unchanged and journal-free.
    } else {
      Issue.record("Expected .failed phase to remain preserved across reload")
    }
    var fixed = broken
    fixed.items[0].attachments = []
    fixed.items[0].text = "Fixed part 1"
    fixed = try await f.threads.save(fixed, owner: f.owner)
    await list.load()
    try await waitForObservation {
      list.threadPublication(for: fixed.id)?.phase == .idle
        && list.currentThreads.contains(fixed)
    }
    #expect(list.canDelete(fixed))
    #expect(await publisher.calls == 1)
  }

  @Test func draftStoringDoubleWithoutBatchSnapshotStillRestoresReceipts() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let savedDraft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Via double"), owner: f.owner)
    let draftReceipt = try await f.drafts.beginPublication(savedDraft, owner: f.owner)

    let savedThread = try await f.threads.save(
      thread(f.owner.id, prefix: "Double thread"), owner: f.owner)
    let grant = try await f.threads.begin(savedThread, owner: f.owner)
    let next = try #require(try await f.threads.prepareNext(grant, owner: f.owner))
    let threadReceipt = try await f.threads.beginPublication(next, grant: grant, owner: f.owner)
    await f.threads.end(grant)

    let publisher = PausedBatchPublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    let strippingStore = SnapshotStrippingDraftStore(base: f.drafts)
    let list = DraftListModel(
      owner: f.owner, store: strippingStore, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    let pubObserver = Task { await list.observePublications() }
    let threadObserver = Task { await list.observeThreads() }
    defer {
      pubObserver.cancel()
      threadObserver.cancel()
    }

    await list.load()
    try await waitForObservation {
      list.activities.first?.publication?.publicationAttempt == draftReceipt.attempt
        && list.threadPublication(for: savedThread.id)?.phase == .uncertain(threadReceipt.attempt)
    }
    #expect(list.activities.first?.canDelete == false)
    #expect(!list.canDelete(savedThread))
    #expect(await publisher.calls == 0)
  }

  @Test func sessionGenerationUndoableDeletionCASAndStopPreserveInvariants() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let draft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Deletable draft"), owner: f.owner)
    let group = try await f.threads.save(thread(f.owner.id, prefix: "Deletable"), owner: f.owner)

    let publisher = PausedBatchPublisher()
    let (publishing, threadPublishing) = try coordinators(f, publisher: publisher)
    let list = DraftListModel(
      owner: f.owner, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    await list.load()
    #expect(list.activities.count == 1 && list.currentThreads == [group])
    #expect(list.canDelete(group))

    // Stage and undo deletion keep indexed lookups consistent.
    list.stageDeletion(group)
    #expect(list.currentThreads.isEmpty && !list.canDelete(group) && list.canUndoDeletion)
    list.undoDeletion()
    #expect(list.currentThreads == [group] && list.canDelete(group) && !list.canUndoDeletion)

    // Edit the draft elsewhere so CAS rejects stale deletion on commit.
    var edited = draft
    edited.text = "Edited elsewhere"
    let newerDraft = try await f.drafts.save(edited, owner: f.owner)
    list.stageDeletion(draft)
    #expect(!(await list.commitDeletions(attachments: f.attachments)))
    #expect(list.deletionFailed && list.drafts == [newerDraft])

    // Superseding the session generation causes stale-owner load and batch restore to fail.
    let newerSession = AccountRef(id: f.owner.id, sessionGeneration: 2)
    await f.drafts.synchronize(newerSession)
    await list.load()
    #expect(list.failed)
    await #expect(throws: DraftError.superseded) {
      try await publishing.restore([newerDraft], owner: f.owner)
    }
    await #expect(throws: DraftError.superseded) {
      try await threadPublishing.restore([group], owner: f.owner)
    }

    // Newer session loads cleanly and stop() clears all indexed state.
    let newerList = DraftListModel(
      owner: newerSession, store: f.drafts, publishing: publishing,
      threadPublishing: threadPublishing, threadStore: f.threads)
    await newerList.load()
    #expect(!newerList.failed && newerList.drafts == [newerDraft])
    #expect(newerList.currentThreads == [group] && newerList.canDelete(group))
    newerList.stop()
    #expect(newerList.activities.isEmpty && newerList.currentThreads.isEmpty)
    #expect(newerList.threadPublication(for: group.id) == nil && !newerList.canDelete(group))
  }
}

private struct UnavailableThreadVerifier: ThreadPostVerifying {
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw ThreadDetailError.unconfirmed
  }
}

private struct SnapshotStrippingDraftStore: DraftStoring {
  let base: DraftStore
  func validateOwner(_ owner: AccountRef) async throws {
    try await base.validateOwner(owner)
  }
  func drafts(owner: AccountRef) async throws -> DraftBatch {
    let batch = try await base.drafts(owner: owner)
    return DraftBatch(drafts: batch.drafts, unreadable: batch.unreadable, threads: batch.threads)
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
}

private actor PausedBatchPublisher: PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard, .threadItem] }
  private var waiting: CheckedContinuation<Void, Never>?
  private var arrivals: [CheckedContinuation<Void, Never>] = []
  private(set) var calls = 0

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    switch request {
    case .standard, .threadItem:
      try await beforeSend()
      calls += 1
      onDispatched()
      await withCheckedContinuation { continuation in
        waiting = continuation
        for arrival in arrivals { arrival.resume() }
        arrivals.removeAll()
      }
      return PostIdentity(postID: "paused-batch-post")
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

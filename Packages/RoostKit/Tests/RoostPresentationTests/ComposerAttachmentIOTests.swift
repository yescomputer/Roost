import Dispatch
import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostMedia
import RoostPersistence
import Synchronization
import Testing

@testable import RoostUI

@Suite(.serialized, .timeLimit(.minutes(1)))
@MainActor struct ComposerAttachmentIOTests {
  private final class BlockingGate: Sendable {
    private struct State: Sendable {
      var entered = false
      var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private let label: String

    init(_ label: String) {
      self.label = label
    }

    func enterAndWait(timeout: DispatchTimeInterval = .seconds(10)) {
      let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
        s.entered = true
        let w = s.waiter
        s.waiter = nil
        return w
      }
      waiter?.resume()
      if releaseSemaphore.wait(timeout: .now() + timeout) != .success {
        Issue.record("Timed out waiting on test semaphore: \(label)")
      }
    }

    @MainActor
    func waitUntilEntered() async {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let alreadyEntered = state.withLock { s -> Bool in
          if s.entered { return true }
          s.waiter = continuation
          return false
        }
        if alreadyEntered { continuation.resume() }
      }
    }

    func release() {
      releaseSemaphore.signal()
    }
  }

  private final class BlockingAttachmentStore: AttachmentStoring {
    struct Call: Sendable, Equatable {
      let attachmentID: UUID
      let owner: AccountID
      let ranOnMainThread: Bool
    }

    private struct State: Sendable {
      var removeGate: BlockingGate?
      var urlGate: BlockingGate?
      var failRemoveIDs: Set<UUID> = []
      var missingURLIDs: Set<UUID> = []
      var removeCalls: [Call] = []
      var urlCalls: [Call] = []
    }

    let base: AttachmentStore
    private let state = Mutex(State())

    init(base: AttachmentStore) {
      self.base = base
    }

    var removeCalls: [Call] { state.withLock { $0.removeCalls } }
    var urlCalls: [Call] { state.withLock { $0.urlCalls } }

    func armRemoveGate(_ gate: BlockingGate, failingIDs: Set<UUID> = []) {
      state.withLock {
        $0.removeGate = gate
        $0.failRemoveIDs = failingIDs
      }
    }

    func armURLGate(_ gate: BlockingGate?, missingIDs: Set<UUID> = []) {
      state.withLock {
        $0.urlGate = gate
        $0.missingURLIDs = missingIDs
      }
    }

    func clearCalls() {
      state.withLock {
        $0.removeCalls = []
        $0.urlCalls = []
      }
    }

    func importFile(from source: URL, owner: AccountID, contentType: String?) throws
      -> DraftAttachment
    {
      try base.importFile(from: source, owner: owner, contentType: contentType)
    }

    func importFile(from source: URL, owner: AccountRef, contentType: String?) throws
      -> DraftAttachment
    {
      try base.importFile(from: source, owner: owner, contentType: contentType)
    }

    func importFile(movingFrom source: URL, owner: AccountRef, contentType: String?) throws
      -> DraftAttachment
    {
      try base.importFile(movingFrom: source, owner: owner, contentType: contentType)
    }

    func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
      let call = Call(
        attachmentID: attachment.id, owner: owner, ranOnMainThread: Thread.isMainThread)
      let (gate, isMissing) = state.withLock { s -> (BlockingGate?, Bool) in
        s.urlCalls.append(call)
        let pending = s.urlGate
        s.urlGate = nil
        return (pending, s.missingURLIDs.contains(attachment.id))
      }
      gate?.enterAndWait()
      if isMissing { throw AttachmentError.invalidReference }
      return try base.url(for: attachment, owner: owner)
    }

    func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
      let call = Call(
        attachmentID: attachment.id, owner: owner, ranOnMainThread: Thread.isMainThread)
      let (gate, shouldFail) = state.withLock { s -> (BlockingGate?, Bool) in
        s.removeCalls.append(call)
        let pending = s.removeGate
        s.removeGate = nil
        return (pending, s.failRemoveIDs.contains(attachment.id))
      }
      gate?.enterAndWait()
      if shouldFail { throw AttachmentError.storageFailed }
      try base.remove(attachment, owner: owner)
    }

    func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
      try base.removeIfPresent(attachment, owner: owner)
    }

    func removeAccount(_ owner: AccountID) throws { try base.removeAccount(owner) }
    func synchronize(_ owners: Set<AccountRef>) { base.synchronize(owners) }
    func synchronize(_ owners: Set<AccountRef>, revision: UInt64) {
      base.synchronize(owners, revision: revision)
    }
    func beginRemoval(_ owner: AccountID) { base.beginRemoval(owner) }
    func drainAndRemoveAccount(_ owner: AccountID) async throws {
      try await base.drainAndRemoveAccount(owner)
    }
  }

  private struct UnavailablePostPublisher: PostCreating {
    var capabilities: PostCreationCapabilities { [] }
    func create(
      _ request: PostCreation, owner: AccountRef,
      beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> PostIdentity {
      throw PublishingError.unavailable
    }
  }

  private struct UnavailableThreadVerifier: ThreadPostVerifying {
    func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
      throw PublishingError.unavailable
    }
  }

  private struct UnavailableUnsentService: UnsentPostServing {
    func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] { [] }
    func write(
      _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
      owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
      onDispatched: @escaping @Sendable () -> Void
    ) async throws -> String? {
      throw UnsentError.unavailable
    }
  }

  private final class StubDraftStore: DraftStoring {
    private struct State: Sendable {
      var deletedAttachments: [DraftAttachment]
      var shouldFailDelete: Bool
      var remainingDrafts: [Draft] = []
    }

    private let state: Mutex<State>

    init(deletedAttachments: [DraftAttachment], shouldFailDelete: Bool = false) {
      state = Mutex(
        State(deletedAttachments: deletedAttachments, shouldFailDelete: shouldFailDelete))
    }

    func validateOwner(_ owner: AccountRef) async throws {}

    func drafts(owner: AccountRef) async throws -> DraftBatch {
      DraftBatch(drafts: state.withLock { $0.remainingDrafts }, unreadable: [])
    }

    func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? { nil }

    func save(_ draft: Draft, owner: AccountRef) async throws -> Draft { draft }

    func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
      try state.withLock { s in
        if s.shouldFailDelete { throw DraftError.changed }
        return s.deletedAttachments
      }
    }
  }

  private struct Fixture {
    let owner: AccountRef
    let drafts: DraftStore
    let threads: ThreadDraftStore
    let journal: UnsentPublicationStore
    let baseAttachments: AttachmentStore
    let blockingAttachments: BlockingAttachmentStore
    let publisher: PublishCoordinator
    let threadCoordinator: ThreadPublishCoordinator
    let root: URL
  }

  private func setup() async throws -> Fixture {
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
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let journal = UnsentPublicationStore(persistence: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let baseAttachments = AttachmentStore(root: root)
    let blockingAttachments = BlockingAttachmentStore(base: baseAttachments)
    let publisher = PublishCoordinator(
      drafts: drafts, attachments: baseAttachments,
      uploader: MediaUploader(
        commands: UnavailableUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: UnavailablePostPublisher(),
      category: { _, _ in "tweet_image" }, threadDrafts: threads)
    let threadCoordinator = ThreadPublishCoordinator(
      threads: threads, drafts: drafts, publishing: publisher,
      verifier: UnavailableThreadVerifier())
    return Fixture(
      owner: owner, drafts: drafts, threads: threads, journal: journal,
      baseAttachments: baseAttachments, blockingAttachments: blockingAttachments,
      publisher: publisher, threadCoordinator: threadCoordinator, root: root)
  }

  private func importSample(_ fixture: Fixture, name: String) throws -> (DraftAttachment, URL) {
    try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    let source = fixture.root.appendingPathComponent(name)
    try Data("synthetic-\(name)".utf8).write(to: source)
    let attachment = try fixture.baseAttachments.importFile(
      from: source, owner: fixture.owner.id, contentType: "image/png")
    let stored = try fixture.baseAttachments.url(for: attachment, owner: fixture.owner.id)
    return (attachment, stored)
  }

  private func remoteGif(_ asset: String = "alpha") throws -> DraftRemoteGif {
    let address = try #require(
      URL(string: "https://media3.giphy.com/media/v1.synthetic/\(asset)/giphy.gif"))
    return try #require(
      DraftRemoteGif(
        provider: .giphy, assetID: asset, sourceURL: address, previewURL: address,
        thumbnailURL: nil, originalAltText: "Synthetic GIF", width: 480, height: 400))
  }

  @Test func threadDeleteLocalDraftCleansUpOffMainActorAndSurvivesCancellationAndFailure()
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (first, firstURL) = try importSample(f, name: "thread-1.png")
    let (second, secondURL) = try importSample(f, name: "thread-2.png")
    let (third, thirdURL) = try importSample(f, name: "thread-3.png")
    let saved = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "One", attachments: [first, second]),
          Draft(owner: f.owner.id, target: .newPost, text: "Two", attachments: [third]),
        ]), owner: f.owner)
    let model = ThreadComposerModel(
      owner: f.owner, group: saved, threads: f.threads, drafts: f.drafts,
      attachments: f.blockingAttachments, coordinator: f.threadCoordinator,
      publishingAvailable: true)

    let gate = BlockingGate("thread-delete-remove")
    // Inject a file error on the second attachment to verify cleanup ignores file errors and
    // finishes removing the remaining files even if the task is cancelled mid-cleanup.
    f.blockingAttachments.armRemoveGate(gate, failingIDs: [second.id])
    let task = Task { await model.deleteLocalDraft() }
    await gate.waitUntilEntered()

    #expect(model.busy && !model.deleted && !model.failed)
    #expect(f.blockingAttachments.removeCalls.count == 1)
    #expect(f.blockingAttachments.removeCalls[0].ranOnMainThread == false)

    task.cancel()
    gate.release()
    await task.value

    #expect(!model.busy && model.deleted && !model.failed)
    let calls = f.blockingAttachments.removeCalls
    #expect(calls.map(\.attachmentID) == [first.id, second.id, third.id])
    #expect(calls.allSatisfy { !$0.ranOnMainThread && $0.owner == f.owner.id })
    #expect(!FileManager.default.fileExists(atPath: firstURL.path))
    #expect(FileManager.default.fileExists(atPath: secondURL.path))
    #expect(!FileManager.default.fileExists(atPath: thirdURL.path))

    // A failed durable delete must not touch attachment files.
    f.blockingAttachments.clearCalls()
    let (kept, keptURL) = try importSample(f, name: "thread-kept.png")
    let original = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "Stale", attachments: [kept]),
          Draft(owner: f.owner.id, target: .newPost, text: "Part 2"),
        ]), owner: f.owner)
    var updated = original
    updated.items[0].text = "Updated elsewhere"
    _ = try await f.threads.save(updated, owner: f.owner)
    let staleModel = ThreadComposerModel(
      owner: f.owner, group: original, threads: f.threads, drafts: f.drafts,
      attachments: f.blockingAttachments, coordinator: f.threadCoordinator,
      publishingAvailable: true)
    await staleModel.deleteLocalDraft()
    #expect(staleModel.failed && !staleModel.deleted && !staleModel.busy)
    #expect(f.blockingAttachments.removeCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: keptURL.path))
  }

  @Test(arguments: [false, true])
  func draftListCommitDeletionsAndDeleteCleanUpOffMainActorAndSkipOnFailure(
    combinedTransaction: Bool
  ) async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (postFile, postURL) = try importSample(f, name: "list-post.png")
    let (threadFile, threadURL) = try importSample(f, name: "list-thread.png")
    let post = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Post", attachments: [postFile]),
      owner: f.owner)
    let thread = try await f.threads.save(
      ThreadDraft(
        owner: f.owner.id,
        items: [
          Draft(owner: f.owner.id, target: .newPost, text: "A", attachments: [threadFile]),
          Draft(owner: f.owner.id, target: .newPost, text: "B"),
        ]), owner: f.owner)

    let store: any DraftStoring =
      combinedTransaction
      ? f.drafts : CombinedListingDraftStore(drafts: f.drafts, threads: f.threads)
    let list = DraftListModel(owner: f.owner, store: store, threadStore: f.threads)
    await list.load()
    list.stageDeletion(post)
    list.stageDeletion(thread)

    let commitGate = BlockingGate("draft-list-commit")
    f.blockingAttachments.armRemoveGate(commitGate)
    let commit = Task { await list.commitDeletions(attachments: f.blockingAttachments) }
    await commitGate.waitUntilEntered()
    #expect(list.committingDeletions)
    #expect(f.blockingAttachments.removeCalls.allSatisfy { !$0.ranOnMainThread })

    commit.cancel()
    commitGate.release()
    if combinedTransaction {
      // The gate holds file cleanup after both rows have committed. Cancellation must
      // neither report a rollback nor interrupt cleanup of either file.
      #expect(await commit.value)
      #expect(!list.committingDeletions && !list.deletionFailed)
      #expect(try await f.drafts.draft(post.id, owner: f.owner) == nil)
      await #expect(throws: DraftError.notFound) {
        try await f.threads.read(thread.id, owner: f.owner)
      }
      #expect(!FileManager.default.fileExists(atPath: postURL.path))
    } else {
      // The post is already deleted and its cleanup must finish. The thread is a separate
      // transaction which must roll back on cancellation, keeping its attachment available.
      #expect(await commit.value == false)
      #expect(!list.committingDeletions && list.deletionFailed)
      #expect(try await f.drafts.draft(post.id, owner: f.owner) == nil)
      #expect(try await f.threads.read(thread.id, owner: f.owner) == thread)
      #expect(f.blockingAttachments.removeCalls.map(\.attachmentID) == [postFile.id])
      #expect(!FileManager.default.fileExists(atPath: postURL.path))
      #expect(FileManager.default.fileExists(atPath: threadURL.path))

      await list.load()
      list.stageDeletion(thread)
      #expect(await list.commitDeletions(attachments: f.blockingAttachments))
      #expect(!list.committingDeletions && !list.deletionFailed)
    }
    #expect(
      Set(f.blockingAttachments.removeCalls.map(\.attachmentID)) == [postFile.id, threadFile.id])
    #expect(f.blockingAttachments.removeCalls.allSatisfy { !$0.ranOnMainThread })
    #expect(!FileManager.default.fileExists(atPath: postURL.path))
    #expect(!FileManager.default.fileExists(atPath: threadURL.path))

    // Direct DraftListModel.delete awaits off-main-actor cleanup and does not remove on failure.
    f.blockingAttachments.clearCalls()
    let (directFile, directURL) = try importSample(f, name: "list-direct.png")
    let directDraft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Direct", attachments: [directFile]),
      owner: f.owner)
    let directGate = BlockingGate("draft-list-direct-delete")
    f.blockingAttachments.armRemoveGate(directGate)
    let directTask = Task {
      await list.delete(directDraft, attachments: f.blockingAttachments, reload: false)
    }
    await directGate.waitUntilEntered()
    #expect(f.blockingAttachments.removeCalls.count == 1)
    #expect(f.blockingAttachments.removeCalls[0].ranOnMainThread == false)
    directGate.release()
    await directTask.value
    #expect(!list.deletionFailed)
    #expect(!FileManager.default.fileExists(atPath: directURL.path))

    f.blockingAttachments.clearCalls()
    let (staleFile, staleURL) = try importSample(f, name: "list-stale.png")
    let staleDraft = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Old", attachments: [staleFile]),
      owner: f.owner)
    var newer = staleDraft
    newer.text = "New"
    _ = try await f.drafts.save(newer, owner: f.owner)
    await list.delete(staleDraft, attachments: f.blockingAttachments, reload: false)
    #expect(list.deletionFailed)
    #expect(f.blockingAttachments.removeCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: staleURL.path))
  }

  @Test func unsentDeleteLocalCopyCleansUpOffMainActorAndRespectsStopAndFailure() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (first, firstURL) = try importSample(f, name: "unsent-1.png")
    let (second, secondURL) = try importSample(f, name: "unsent-2.png")
    let draftID = UUID()
    var receipt = UnsentPublication(
      owner: f.owner, draftID: draftID, operation: .createDraft, content: .text("Local copy"),
      baselineIDs: nil, auxiliary: true)
    receipt.phase = .ready
    let auxiliaryDraft = Draft(
      id: draftID, owner: f.owner.id, target: .newPost, text: "Local copy",
      attachments: [first, second], revision: UUID(), unsent: receipt)

    let coordinator = UnsentCoordinator(
      service: UnavailableUnsentService(), drafts: f.drafts, journal: f.journal)
    let stubDrafts = StubDraftStore(deletedAttachments: [first, second])
    let model = UnsentPostsModel(
      owner: f.owner, coordinator: coordinator, drafts: stubDrafts, journal: f.journal,
      publisher: f.publisher)

    let gate = BlockingGate("unsent-delete-local")
    f.blockingAttachments.armRemoveGate(gate)
    let task = Task {
      await model.deleteLocalCopy(auxiliaryDraft, attachments: f.blockingAttachments)
    }
    await gate.waitUntilEntered()
    #expect(model.busy)
    #expect(f.blockingAttachments.removeCalls.count == 1)
    #expect(f.blockingAttachments.removeCalls[0].ranOnMainThread == false)

    // Stopping and cancelling after the durable delete commits still completes file cleanup
    // without letting stale state touch the stopped model.
    model.stop()
    task.cancel()
    gate.release()
    _ = await task.value

    #expect(!model.busy && model.localCopies.isEmpty)
    #expect(f.blockingAttachments.removeCalls.map(\.attachmentID) == [first.id, second.id])
    #expect(f.blockingAttachments.removeCalls.allSatisfy { !$0.ranOnMainThread })
    #expect(!FileManager.default.fileExists(atPath: firstURL.path))
    #expect(!FileManager.default.fileExists(atPath: secondURL.path))

    // Failed durable delete skips file removal and returns false.
    f.blockingAttachments.clearCalls()
    let failingDrafts = StubDraftStore(deletedAttachments: [first], shouldFailDelete: true)
    let failingModel = UnsentPostsModel(
      owner: f.owner, coordinator: coordinator, drafts: failingDrafts, journal: f.journal,
      publisher: f.publisher)
    #expect(
      await failingModel.deleteLocalCopy(auxiliaryDraft, attachments: f.blockingAttachments)
        == false)
    #expect(f.blockingAttachments.removeCalls.isEmpty)
  }

  @Test func composerDiscardCleansUpOffMainActorSkipsRemoteAndPreservesOnFailure() async throws {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (savedFile, savedURL) = try importSample(f, name: "discard-saved.png")
    let original = try await f.drafts.save(
      Draft(owner: f.owner.id, target: .newPost, text: "Saved", attachments: [savedFile]),
      owner: f.owner)
    var newer = original
    newer.text = "Newer"
    let latest = try await f.drafts.save(newer, owner: f.owner)

    // Failure path: stale revision fails durable delete and removes nothing.
    let staleComposer = ComposerModel(
      owner: f.owner, draft: original, drafts: f.drafts, attachments: f.blockingAttachments)
    await staleComposer.discard()
    #expect(staleComposer.saveState == .failed)
    #expect(staleComposer.attachments == [savedFile])
    #expect(f.blockingAttachments.removeCalls.isEmpty)
    #expect(FileManager.default.fileExists(atPath: savedURL.path))

    // Success path: clears state, removes off main actor, completes even when cancelled.
    let composer = ComposerModel(
      owner: f.owner, draft: latest, drafts: f.drafts, attachments: f.blockingAttachments)
    let gate = BlockingGate("composer-discard")
    f.blockingAttachments.armRemoveGate(gate)
    let task = Task { await composer.discard() }
    await gate.waitUntilEntered()
    #expect(composer.attachments.isEmpty && !composer.edited)
    #expect(f.blockingAttachments.removeCalls.allSatisfy { !$0.ranOnMainThread })

    task.cancel()
    gate.release()
    await task.value
    #expect(!FileManager.default.fileExists(atPath: savedURL.path))

    // Remote GIFs never call local store removal.
    f.blockingAttachments.clearCalls()
    let remote = DraftAttachment(remoteGif: try remoteGif(), altText: nil)
    let remoteComposer = ComposerModel(
      owner: f.owner,
      draft: Draft(owner: f.owner.id, target: .newPost, text: "", attachments: [remote]),
      drafts: f.drafts, attachments: f.blockingAttachments)
    await remoteComposer.discard()
    #expect(remoteComposer.attachments.isEmpty)
    #expect(f.blockingAttachments.removeCalls.isEmpty)
  }

  @Test func thumbnailURLResolutionRunsOffMainActorAndHandlesMissingRemoteAndCancellation()
    async throws
  {
    let f = try await setup()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let (attachment, expectedURL) = try importSample(f, name: "thumb.png")

    // Normal resolution runs off MainActor while keeping MainActor responsive.
    let resolveGate = BlockingGate("thumb-resolve")
    f.blockingAttachments.armURLGate(resolveGate)
    let resolveTask = Task {
      await ComposerAttachmentIO.resolveURL(
        for: attachment, owner: f.owner.id, in: f.blockingAttachments)
    }
    await resolveGate.waitUntilEntered()
    #expect(f.blockingAttachments.urlCalls.count == 1)
    #expect(f.blockingAttachments.urlCalls[0].ranOnMainThread == false)
    resolveGate.release()
    #expect(await resolveTask.value == expectedURL)

    // Missing file returns nil fallback.
    f.blockingAttachments.armURLGate(nil, missingIDs: [attachment.id])
    #expect(
      await ComposerAttachmentIO.resolveURL(
        for: attachment, owner: f.owner.id, in: f.blockingAttachments) == nil)

    // Remote attachment skips AttachmentStore completely.
    f.blockingAttachments.clearCalls()
    let remote = DraftAttachment(remoteGif: try remoteGif("beta"), altText: nil)
    #expect(
      await ComposerAttachmentIO.resolveURL(
        for: remote, owner: f.owner.id, in: f.blockingAttachments) == nil)
    #expect(f.blockingAttachments.urlCalls.isEmpty)

    // Late completion after cancellation discards the resolved URL.
    let lateGate = BlockingGate("thumb-late-cancel")
    f.blockingAttachments.armURLGate(lateGate)
    let lateTask = Task {
      await ComposerAttachmentIO.resolveURL(
        for: attachment, owner: f.owner.id, in: f.blockingAttachments)
    }
    await lateGate.waitUntilEntered()
    lateTask.cancel()
    lateGate.release()
    #expect(await lateTask.value == nil)

    // Pre-cancelled task does not even call AttachmentStore.
    f.blockingAttachments.clearCalls()
    let preCancelled = Task { () -> URL? in
      await ComposerAttachmentIO.resolveURL(
        for: attachment, owner: f.owner.id, in: f.blockingAttachments)
    }
    preCancelled.cancel()
    #expect(await preCancelled.value == nil)
    #expect(f.blockingAttachments.urlCalls.isEmpty)
  }

  @Test func thumbnailIdentityTracksOwnerAttachmentPathEditSizeAndTypeOnly() throws {
    let owner1 = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 1)
    let owner1Relogged = AccountRef(id: AccountID(userID: "100001"), sessionGeneration: 2)
    let owner2 = AccountRef(id: AccountID(userID: "100002"), sessionGeneration: 1)
    let id = UUID()
    let base = DraftAttachment(
      id: id, relativePath: "\(id.uuidString).png", contentType: "image/png", byteCount: 128)
    let baseIdentity = ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: base)

    // Unrelated metadata (alt text, upload receipt, warnings) does not invalidate the preview.
    var metadataChanged = base
    metadataChanged.altText = "Description"
    metadataChanged.upload = UploadedMedia(
      mediaID: "m1", byteCount: 128, sha256: String(repeating: "a", count: 64),
      uploadedAt: Date(timeIntervalSince1970: 1_000))
    metadataChanged.setWarnings([.other])
    #expect(
      ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: metadataChanged)
        == baseIdentity)

    // Owner, session generation, attachment ID, path, edit, byteCount, contentType, and remote
    // status all change the preview identity.
    #expect(
      ComposerAttachmentThumbnailIdentity(owner: owner1Relogged, attachment: base) != baseIdentity)
    #expect(ComposerAttachmentThumbnailIdentity(owner: owner2, attachment: base) != baseIdentity)

    let otherID = DraftAttachment(
      id: UUID(), relativePath: base.relativePath, contentType: base.contentType,
      byteCount: base.byteCount)
    #expect(ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: otherID) != baseIdentity)

    let otherPath = DraftAttachment(
      id: id, relativePath: "\(id.uuidString)-alt.png", contentType: base.contentType,
      byteCount: base.byteCount)
    #expect(
      ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: otherPath) != baseIdentity)

    var edited = base
    edited.edit = DraftMediaEdit(
      sourceSHA256: String(repeating: "b", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0.1, y: 0.1, width: 0.5, height: 0.5, sourceWidth: 100, sourceHeight: 100,
          sourceOrientation: 1)))
    #expect(ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: edited) != baseIdentity)

    let otherSize = DraftAttachment(
      id: id, relativePath: base.relativePath, contentType: base.contentType, byteCount: 256)
    #expect(
      ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: otherSize) != baseIdentity)

    let otherType = DraftAttachment(
      id: id, relativePath: base.relativePath, contentType: "video/mp4", byteCount: base.byteCount)
    #expect(
      ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: otherType) != baseIdentity)

    let remote = DraftAttachment(
      id: id, relativePath: base.relativePath, contentType: base.contentType,
      byteCount: base.byteCount, remoteGif: try remoteGif())
    #expect(ComposerAttachmentThumbnailIdentity(owner: owner1, attachment: remote) != baseIdentity)
  }
}

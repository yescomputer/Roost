import Foundation
import RoostCredentials
import RoostDomain
import RoostIdentity
import RoostPersistence
import RoostPlatform
import Synchronization
import Testing

/// Account removal and orphan WebKit store cleanup that fail or are cancelled stay pending and
/// finish on a later pass.
@MainActor struct AccountServiceCleanupRetryTests {
  @Test func failedAttachmentRemovalStaysPendingAndCompletesOnNextLaunch() async throws {
    final class FlakyAttachments: AttachmentStoring {
      let base: AttachmentStore
      let shouldFailRemoval = Mutex(true)
      init(_ base: AttachmentStore) { self.base = base }
      func importFile(from source: URL, owner: AccountID, contentType: String?) throws
        -> DraftAttachment
      { try base.importFile(from: source, owner: owner, contentType: contentType) }
      func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
        try base.url(for: attachment, owner: owner)
      }
      func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.removeIfPresent(attachment, owner: owner)
      }
      func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
        try base.remove(attachment, owner: owner)
      }
      func removeAccount(_ owner: AccountID) throws {
        let fail = shouldFailRemoval.withLock { $0 }
        if fail { throw AttachmentError.storageFailed }
        try base.removeAccount(owner)
      }
    }
    let persistence = try await PersistenceActor.open(inMemory: true)
    let vault = CredentialVault(store: TestSecrets())
    let pointer = ActiveAccountPointer.inMemory()
    let contexts = TestWebContexts()
    let base = URL.temporaryDirectory.appendingPathComponent("Roost-flaky-\(UUID())")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    defer {
      try? FileManager.default.removeItem(at: base)
    }
    let attachmentsDir = base.appendingPathComponent("attachments")
    let dataRoot = try ApplicationSupportRoot.temporaryForTesting(attachmentsDir)
    let realAttachments = AttachmentStore(root: attachmentsDir)
    let flaky = FlakyAttachments(realAttachments)
    let durableReceipts = DurableAccountReceipts(root: dataRoot)
    func makeService() -> AccountService {
      AccountService(
        persistence: persistence, vault: vault, pointer: pointer, webContexts: contexts,
        attachments: flaky, durableReceipts: durableReceipts)
    }
    let service = makeService()
    try await service.start()
    try await completeSyntheticLogin("100101", service: service, contexts: contexts)
    let owner = try #require(service.current?.accounts.first?.reference)
    let source = base.appendingPathComponent("f.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: source)
    let attachment = try realAttachments.importFile(
      from: source, owner: owner.id, contentType: "image/png")
    let draftStore = DraftStore(persistence: persistence)
    _ = try await draftStore.save(
      Draft(owner: owner.id, target: .newPost, text: "pending", attachments: [attachment]),
      owner: owner)

    // Attachment deletion fails -> removal throws, account stays quarantined, draft not deleted yet.
    await #expect(throws: (any Error).self) { try await service.remove(owner.id) }
    #expect(service.current?.accounts.first?.diagnostic == .cleanupFailed)
    #expect((try? realAttachments.url(for: attachment, owner: owner.id)) != nil)

    // Next launch retries pending removal and cleans up both drafts and attachments.
    flaky.shouldFailRemoval.withLock { $0 = false }
    let restarted = makeService()
    try await restarted.start()
    #expect(restarted.current?.accounts.isEmpty == true)
    #expect(restarted.current?.confirmedRemovals[owner.id] != nil)
    #expect((try? realAttachments.url(for: attachment, owner: owner.id)) == nil)
    // Re-signing in with the same ID confirms the old draft rows were deleted on removal.
    try await completeSyntheticLogin("100101", service: restarted, contexts: contexts)
    let relogged = try #require(restarted.current?.accounts.first?.reference)
    #expect(try await draftStore.drafts(owner: relogged).drafts.isEmpty)
  }

  /// Guards R9: transient WebKit store removal failures leave `sweepOrphanWebContextsIfNeeded()`
  /// retriable so a subsequent pass removes the orphaned store instead of permanently dropping it.
  @Test func orphanWebContextSweepRemainsRetriableAfterTransientFailure() async throws {
    @MainActor final class FlakyWebContexts: WebContextStore {
      private var ids: Set<UUID> = []
      var failRemoval = true
      func add(_ id: UUID) { ids.insert(id) }
      func identifiers() async -> [UUID] { Array(ids) }
      func remove(_ id: UUID) async throws {
        if failRemoval { throw AttachmentError.storageFailed }
        ids.remove(id)
      }
    }

    let f = try await Fixture.make()
    let contexts = FlakyWebContexts()
    let orphanID = UUID()
    contexts.add(orphanID)
    let service = AccountService(
      persistence: f.store, vault: f.vault, pointer: f.pointer, webContexts: contexts,
      ownsAllWebContexts: true)
    try await service.start()

    // First sweep hits transient failure: orphan remains and sweep flag stays pending.
    await service.sweepOrphanWebContextsIfNeeded()
    #expect(await contexts.identifiers().contains(orphanID))

    // Once transient error clears, retrying removes the orphaned WebKit store.
    contexts.failRemoval = false
    await service.sweepOrphanWebContextsIfNeeded()
    #expect(await contexts.identifiers().isEmpty)
  }

  /// Guards R9 P2: cancelling the sole caller of `sweepOrphanWebContextsIfNeeded()` cancels the
  /// inner sweep task before deleting orphan stores (leaving it retriable), while cancelling one
  /// of two concurrent callers lets the surviving caller complete the sweep.
  @Test
  func orphanWebContextSweepCancelsWhenSoleCallerCancelsAndCompletesWhenSiblingSurvives()
    async throws
  {
    @MainActor final class PausingWebContexts: WebContextStore {
      private var ids: Set<UUID> = []
      var removeCount = 0
      var pauseIdentifiers = true
      let identifiersEntered = AsyncStream<Void>.makeStream()
      private var continuation: CheckedContinuation<Void, Never>?
      private var released = false
      func add(_ id: UUID) { ids.insert(id) }
      func releaseIdentifiers() {
        released = true
        continuation?.resume()
        continuation = nil
      }
      func resetPause() {
        pauseIdentifiers = true
        released = false
      }
      func identifiers() async -> [UUID] {
        if pauseIdentifiers {
          pauseIdentifiers = false
          identifiersEntered.continuation.yield(())
          if !released {
            await withCheckedContinuation { continuation = $0 }
          }
        }
        return Array(ids)
      }
      func remove(_ id: UUID) async throws {
        removeCount += 1
        ids.remove(id)
      }
    }

    let f = try await Fixture.make()
    let contexts = PausingWebContexts()
    let orphanID = UUID()
    contexts.add(orphanID)
    func makeService() -> AccountService {
      AccountService(
        persistence: f.store, vault: f.vault, pointer: f.pointer, webContexts: contexts,
        ownsAllWebContexts: true)
    }
    let service = makeService()
    try await service.start()

    // Case 1: sole caller cancels -> inner sweep stops before removing orphan, AND a fresh caller
    // arriving while the cancelled worker is still unwinding completes the sweep on its FIRST call.
    var iter = contexts.identifiersEntered.stream.makeAsyncIterator()
    let soleCaller = Task { await service.sweepOrphanWebContextsIfNeeded() }
    _ = await iter.next()
    soleCaller.cancel()
    try await Task.sleep(for: .milliseconds(20))
    let freshCaller = Task { await service.sweepOrphanWebContextsIfNeeded() }
    try await Task.sleep(for: .milliseconds(20))
    contexts.releaseIdentifiers()
    await soleCaller.value
    await freshCaller.value
    #expect(contexts.removeCount == 1)
    #expect(await contexts.identifiers().isEmpty)

    // Case 2: two concurrent callers; cancelling caller 1 lets caller 2 finish deleting the orphan.
    let orphan2 = UUID()
    contexts.add(orphan2)
    let service2 = makeService()
    try await service2.start()
    contexts.resetPause()
    let caller1 = Task { await service2.sweepOrphanWebContextsIfNeeded() }
    _ = await iter.next()
    let caller2 = Task { await service2.sweepOrphanWebContextsIfNeeded() }
    try await Task.sleep(for: .milliseconds(20))
    caller1.cancel()
    try await Task.sleep(for: .milliseconds(20))
    contexts.releaseIdentifiers()
    await caller1.value
    await caller2.value
    #expect(contexts.removeCount == 2)
    #expect(await contexts.identifiers().isEmpty)
  }
}

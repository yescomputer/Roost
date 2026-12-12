import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence

private final class CancellingAttachmentStore: AttachmentStoring {
  private struct State: Sendable {
    var removedIDs: [UUID] = []
    var removeOnMainThread: [Bool] = []
    var didCancel = false
  }

  private let inner: AttachmentStore
  private let state = Mutex(State())
  private let onFirstRemove: @Sendable () -> Void

  init(wrapping inner: AttachmentStore, onFirstRemove: @escaping @Sendable () -> Void) {
    self.inner = inner
    self.onFirstRemove = onFirstRemove
  }

  var removedIDs: [UUID] { state.withLock { $0.removedIDs } }
  var removeOnMainThread: [Bool] { state.withLock { $0.removeOnMainThread } }
  var didCancel: Bool { state.withLock { $0.didCancel } }

  func importFile(from source: URL, owner: AccountID, contentType: String?) throws
    -> DraftAttachment
  {
    try inner.importFile(from: source, owner: owner, contentType: contentType)
  }

  func url(for attachment: DraftAttachment, owner: AccountID) throws -> URL {
    try inner.url(for: attachment, owner: owner)
  }

  func remove(_ attachment: DraftAttachment, owner: AccountID) throws {
    let onMain = Thread.isMainThread
    let shouldCancel = state.withLock { current -> Bool in
      current.removedIDs.append(attachment.id)
      current.removeOnMainThread.append(onMain)
      if !current.didCancel {
        current.didCancel = true
        return true
      }
      return false
    }
    if shouldCancel { onFirstRemove() }
    try inner.remove(attachment, owner: owner)
  }

  func removeIfPresent(_ attachment: DraftAttachment, owner: AccountID) throws {
    try inner.removeIfPresent(attachment, owner: owner)
  }

  func removeAccount(_ owner: AccountID) throws {
    try inner.removeAccount(owner)
  }
}

@MainActor struct ThreadDraftStoreTests {
  @Test(arguments: [false, true])
  func mixedChildJournalSurvivesColdReopenAndAtomicallyConfirmsPrefix(lostACK: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("mixed-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-mixed-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    var proposed = group(owner)
    proposed.items[0].attachments = ["image/png", "video/mp4"].enumerated().map { index, type in
      DraftAttachment(
        relativePath: "synthetic-\(index)", contentType: type, byteCount: 1,
        upload: UploadedMedia(
          mediaID: "synthetic-media-\(index)", byteCount: 1,
          sha256: String(repeating: "a", count: 64), uploadedAt: Date()))
    }
    let saved = try await threads.save(proposed, owner: owner)
    let grant = try await threads.begin(saved, owner: owner)
    let item = try #require(try await threads.prepareNext(grant, owner: owner))
    await #expect(throws: DraftPublicationError.unconfirmed) {
      try await threads.beginPublication(item, grant: grant, owner: owner)
    }
    #expect(try await drafts.publication(for: item.id, owner: owner) == nil)
    let receipt = try await threads.beginPublication(
      item, grant: grant, owner: owner, requiresMediaVerification: true)
    let post = PostIdentity(postID: "synthetic-mixed-root")
    if !lostACK { try await drafts.confirmPublication(receipt, post: post, owner: owner) }
    await threads.end(grant)

    let coldDatabase = try await PersistenceActor.open(url: url)
    let coldDrafts = DraftStore(persistence: coldDatabase)
    let current = AccountRef(id: owner.id, sessionGeneration: owner.sessionGeneration + 1)
    await coldDrafts.synchronize(current)
    let cold = ThreadDraftStore(persistence: coldDatabase)
    let reopened = try await cold.read(saved.id, owner: current)
    #expect(reopened.confirmed.isEmpty)
    let recovered = try #require(try await coldDrafts.publication(for: item.id, owner: current))
    #expect(recovered.mediaVerification == .pending && recovered.post == (lostACK ? nil : post))
    let nextGrant = try await cold.begin(reopened, owner: current)
    let pending = try #require(try await cold.prepareNext(nextGrant, owner: current))
    if lostACK {
      await #expect(throws: DraftPublicationError.uncertain) {
        try await cold.beginPublication(
          pending, grant: nextGrant, owner: current, requiresMediaVerification: true)
      }
    }
    let confirmation = ThreadPostConfirmation(
      itemID: item.id, post: post, author: UserIdentity(userID: current.id.userID),
      parent: nil, conversation: post)
    let confirmed: ThreadDraft
    if lostACK {
      confirmed = try await cold.recover(
        confirmation, attempt: receipt.attempt, grant: nextGrant, owner: current)
    } else {
      confirmed = try await cold.confirm(confirmation, grant: nextGrant, owner: current)
    }
    #expect(confirmed.confirmed == [confirmation])
    #expect(
      try await coldDrafts.publication(for: item.id, owner: current)?.mediaVerification
        == .confirmed)
    #expect(try await cold.read(saved.id, owner: current).confirmed == [confirmation])
    await cold.end(nextGrant)
  }

  @Test func laterItemCannotClaimCreateBeforeItsReplyTargetIsPrepared() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread-target", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await threads.save(group(owner), owner: owner)
    let grant = try await threads.begin(saved, owner: owner)
    let confirmed = try await confirm(
      saved.items[0], post: "root", group: saved, grant: grant,
      drafts: drafts, threads: threads, owner: owner)
    let unprepared = confirmed.items[1]
    #expect(unprepared.target == .newPost)
    await #expect(throws: DraftError.changed) {
      try await threads.beginPublication(unprepared, grant: grant, owner: owner)
    }
    #expect(try await drafts.publication(for: unprepared.id, owner: owner) == nil)
    let prepared = try #require(try await threads.prepareNext(grant, owner: owner))
    #expect(prepared.target == .reply(.init(postID: "root")))
    _ = try await threads.beginPublication(prepared, grant: grant, owner: owner)
    await threads.end(grant)
  }
  @Test func editedThreadChildrenKeepParametersAndIdentityAcrossReorderAndColdReopen() async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("edited-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-edited-thread", database: database)
    let store = ThreadDraftStore(persistence: database)
    let edit = DraftMediaEdit(
      sourceSHA256: String(repeating: "a", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0, y: 0.25, width: 1, height: 0.5, sourceWidth: 128, sourceHeight: 80,
          sourceOrientation: 1)))
    var original = group(owner)
    let photo = DraftAttachment(
      relativePath: "source.png", contentType: "image/png", byteCount: 64, altText: "The wall",
      edit: edit)
    original.items[1].attachments = [photo]
    var saved = try await store.save(original, owner: owner)
    saved.items.swapAt(0, 1)
    saved = try await store.save(saved, owner: owner)
    let cold = ThreadDraftStore(persistence: try await PersistenceActor.open(url: url))
    let reopened = try await cold.read(saved.id, owner: owner)
    #expect(reopened == saved && reopened.items[0].attachments == [photo])
    let grant = try await cold.begin(reopened, owner: owner)
    let item = try #require(try await cold.prepareNext(grant, owner: owner))
    var changed = item
    changed.attachments[0].edit = nil
    await #expect(throws: DraftError.changed) {
      try await cold.saveItem(changed, grant: grant, owner: owner)
    }
    await cold.end(grant)
  }
  private func install(_ name: String, database: PersistenceActor, generation: UInt64 = 1)
    async throws -> AccountRef
  {
    let owner = AccountRef(id: AccountID(userID: name), sessionGeneration: generation)
    let context = UUID()
    try await database.beginLogin(account: owner.id, contextID: context)
    try await database.installLogin(
      AccountMetadata(
        registration: AccountRegistration(id: owner.id, loginContextID: context),
        credential: CredentialRef(account: owner, audience: .xWeb, mode: .cookie, revision: 1),
        vaultVersion: CredentialVersion(incarnation: UUID(), revision: 1)))
    try await database.commitLogin(contextID: context)
    try await database.finishLoginCleanup(contextID: context)
    return owner
  }

  private func group(_ owner: AccountRef) -> ThreadDraft {
    ThreadDraft(
      owner: owner.id,
      items: ["First", "第二条 🐦", "Last"].map {
        Draft(owner: owner.id, target: .newPost, text: $0)
      })
  }

  private func confirm(
    _ item: Draft, post: String, group: ThreadDraft, grant: ThreadRunGrant,
    drafts: DraftStore, threads: ThreadDraftStore, owner: AccountRef
  ) async throws -> ThreadDraft {
    let receipt = try await threads.beginPublication(item, grant: grant, owner: owner)
    let identity = PostIdentity(postID: post)
    try await drafts.confirmPublication(receipt, post: identity, owner: owner)
    return try await threads.confirm(
      ThreadPostConfirmation(
        itemID: item.id, post: identity, author: UserIdentity(userID: owner.id.userID),
        parent: group.confirmed.last?.post,
        conversation: group.confirmed.first?.post ?? identity), grant: grant, owner: owner)
  }

  @Test func wholeGroupReopensWithStableOrderAttachmentsAndNeverAppearsAsSeparateDrafts()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    var input = group(owner)
    input.items[1].attachments = [
      DraftAttachment(
        relativePath: "synthetic.png", contentType: "image/png", byteCount: 100,
        altText: "合成图说明")
    ]
    var saved = try await threads.save(input, owner: owner)
    let identities = saved.items.map(\.id)
    saved.items.swapAt(1, 2)
    saved = try await threads.save(saved, owner: owner)
    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopened = DraftStore(persistence: reopenedDatabase)
    let batch = try await reopened.drafts(owner: owner)
    #expect(batch.drafts.isEmpty && batch.unreadable.isEmpty)
    #expect(batch.threads == [saved])
    #expect(saved.items.map(\.id) == [identities[0], identities[2], identities[1]])
    #expect(saved.items[2].attachments == input.items[1].attachments)
    #expect(saved.items.allSatisfy { $0.threadID == saved.id })
    #expect(
      try await ThreadDraftStore(persistence: reopenedDatabase).read(saved.id, owner: owner)
        == saved)
  }

  @Test func groupCASLeaseAndConfirmedPrefixFenceOtherWindows() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    var saved = try await threads.save(group(owner), owner: owner)
    let stale = saved
    saved.items[2].text = "Changed suffix"
    saved = try await threads.save(saved, owner: owner)
    await #expect(throws: DraftError.changed) { try await threads.save(stale, owner: owner) }
    let grant = try await threads.begin(saved, owner: owner)
    await #expect(throws: ThreadDraftError.busy) { try await threads.begin(saved, owner: owner) }
    await #expect(throws: ThreadDraftError.busy) { try await threads.save(saved, owner: owner) }
    let first = try #require(try await threads.prepareNext(grant, owner: owner))
    saved = try await confirm(
      first, post: "root", group: saved, grant: grant,
      drafts: drafts, threads: threads, owner: owner)
    let second = try #require(try await threads.prepareNext(grant, owner: owner))
    #expect(second.target == .reply(PostIdentity(postID: "root")))
    await threads.end(grant)
    saved = try await threads.read(saved.id, owner: owner)
    var edited = saved
    edited.items[0].text = "Cannot replace published prefix"
    await #expect(throws: DraftError.changed) { try await threads.save(edited, owner: owner) }
    edited = saved
    edited.items.swapAt(0, 1)
    await #expect(throws: DraftError.changed) { try await threads.save(edited, owner: owner) }
    saved.items.swapAt(1, 2)
    saved = try await threads.save(saved, owner: owner)
    #expect(saved.confirmed.map(\.post.postID) == ["root"])
    let nextGrant = try await threads.begin(saved, owner: owner)
    let next = try #require(try await threads.prepareNext(nextGrant, owner: owner))
    #expect(next.text == "Changed suffix" && next.target == .reply(PostIdentity(postID: "root")))
    await threads.end(nextGrant)
  }

  @Test func ordinaryDraftAPIsCannotEditSendDeleteOrCleanLinkedItems() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await threads.save(group(owner), owner: owner)
    let item = saved.items[0]
    await #expect(throws: ThreadDraftError.linkedItem) { try await drafts.save(item, owner: owner) }
    await #expect(throws: ThreadDraftError.linkedItem) {
      try await drafts.beginPublication(item, owner: owner)
    }
    await #expect(throws: ThreadDraftError.linkedItem) {
      try await drafts.delete(item.id, revision: try #require(item.revision), owner: owner)
    }
    let detached = Draft(
      id: item.id, owner: owner.id, target: .newPost, text: item.text,
      revision: item.revision)
    await #expect(throws: ThreadDraftError.linkedItem) {
      try await drafts.save(detached, owner: owner)
    }
    let grant = try await threads.begin(saved, owner: owner)
    let receipt = try await threads.beginPublication(item, grant: grant, owner: owner)
    try await drafts.confirmPublication(receipt, post: PostIdentity(postID: "root"), owner: owner)
    await #expect(throws: ThreadDraftError.linkedItem) {
      try await drafts.completePublication(receipt, owner: owner)
    }
    await threads.end(grant)
    #expect(try await threads.read(saved.id, owner: owner).items.count == 3)
  }

  @Test func pendingSecondItemSurvivesRestartAndExactRecoveryAdvancesOnlyOnce() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    var saved = try await threads.save(group(owner), owner: owner)
    let grant = try await threads.begin(saved, owner: owner)
    saved = try await confirm(
      saved.items[0], post: "root", group: saved, grant: grant,
      drafts: drafts, threads: threads, owner: owner)
    let second = try #require(try await threads.prepareNext(grant, owner: owner))
    let pending = try await threads.beginPublication(second, grant: grant, owner: owner)
    let nextDatabase = try await PersistenceActor.open(url: url)
    let nextThreads = ThreadDraftStore(persistence: nextDatabase)
    let nextDrafts = DraftStore(persistence: nextDatabase)
    let restored = try await nextThreads.read(saved.id, owner: owner)
    #expect(restored.confirmed.count == 1)
    await #expect(throws: ThreadDraftError.uncertain) {
      try await nextThreads.save(restored, owner: owner)
    }
    let nextGrant = try await nextThreads.begin(restored, owner: owner)
    let nextItem = try #require(try await nextThreads.prepareNext(nextGrant, owner: owner))
    await #expect(throws: DraftPublicationError.uncertain) {
      try await nextThreads.beginPublication(nextItem, grant: nextGrant, owner: owner)
    }
    let wrong = ThreadPostConfirmation(
      itemID: second.id, post: PostIdentity(postID: "second"),
      author: UserIdentity(userID: "other"), parent: PostIdentity(postID: "root"),
      conversation: PostIdentity(postID: "root"))
    await #expect(throws: ThreadDraftError.invalid) {
      try await nextThreads.recover(wrong, attempt: pending.attempt, grant: nextGrant, owner: owner)
    }
    #expect(try await nextDrafts.publication(for: second.id, owner: owner)?.post == nil)
    let right = ThreadPostConfirmation(
      itemID: second.id, post: PostIdentity(postID: "second"),
      author: UserIdentity(userID: owner.id.userID), parent: PostIdentity(postID: "root"),
      conversation: PostIdentity(postID: "root"))
    saved = try await nextThreads.recover(
      right, attempt: pending.attempt, grant: nextGrant, owner: owner)
    #expect(saved.confirmed.map(\.post.postID) == ["root", "second"])
    let last = try #require(try await nextThreads.prepareNext(nextGrant, owner: owner))
    #expect(last.target == .reply(PostIdentity(postID: "second")))
    await #expect(throws: DraftError.changed) {
      try await nextThreads.recover(right, attempt: pending.attempt, grant: nextGrant, owner: owner)
    }
    await nextThreads.end(nextGrant)
    await threads.end(grant)
  }

  @Test func confirmedChildWithoutPrefixSurvivesReopenAndCanBeRecordedWithoutNewCreate()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await threads.save(group(owner), owner: owner)
    let grant = try await threads.begin(saved, owner: owner)
    let receipt = try await threads.beginPublication(saved.items[0], grant: grant, owner: owner)
    try await drafts.confirmPublication(receipt, post: PostIdentity(postID: "root"), owner: owner)
    await threads.end(grant)
    let restored = try await threads.read(saved.id, owner: owner)
    #expect(restored.confirmed.isEmpty)
    let nextGrant = try await threads.begin(restored, owner: owner)
    #expect(
      try await threads.beginPublication(restored.items[0], grant: nextGrant, owner: owner).post
        == PostIdentity(postID: "root"))
    let confirmed = try await threads.confirm(
      ThreadPostConfirmation(
        itemID: restored.items[0].id,
        post: PostIdentity(postID: "root"), author: UserIdentity(userID: owner.id.userID),
        parent: nil,
        conversation: PostIdentity(postID: "root")), grant: nextGrant, owner: owner)
    #expect(confirmed.confirmed.count == 1 && confirmed.items[0].text == "First")
    await threads.end(nextGrant)
  }

  @Test func preparationOnlyUpdatesUploadsAndCannotChangeIntentOrSkipTheNextItem() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    var input = group(owner)
    input.items[0].attachments = [
      DraftAttachment(
        relativePath: "synthetic.jpg",
        contentType: "image/jpeg", byteCount: 12, altText: "ALT")
    ]
    let saved = try await threads.save(input, owner: owner)
    let grant = try await threads.begin(saved, owner: owner)
    var first = saved.items[0]
    first.text = "Different"
    await #expect(throws: DraftError.changed) {
      try await threads.saveItem(first, grant: grant, owner: owner)
    }
    first = saved.items[0]
    first.attachments[0].upload = UploadedMedia(
      mediaID: "synthetic-media", byteCount: 12,
      sha256: "synthetic-digest", uploadedAt: Date(), altText: .confirmed("ALT"))
    let uploaded = try await threads.saveItem(first, grant: grant, owner: owner)
    #expect(uploaded.attachments[0].upload == first.attachments[0].upload)
    await #expect(throws: DraftError.changed) {
      try await threads.beginPublication(saved.items[1], grant: grant, owner: owner)
    }
    await threads.end(grant)
  }

  @Test func wrongOwnerAndSupersededSessionCannotReadOrCommitGroup() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let other = try await install("offline-other", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let saved = try await threads.save(group(owner), owner: owner)
    await #expect(throws: DraftError.wrongOwner) { try await threads.read(saved.id, owner: other) }
    #expect(try await DraftStore(persistence: database).drafts(owner: other).threads.isEmpty)
    let grant = try await threads.begin(saved, owner: owner)
    await DraftStore(persistence: database).synchronize(
      AccountRef(id: owner.id, sessionGeneration: 2))
    await #expect(throws: DraftError.superseded) {
      try await threads.prepareNext(grant, owner: owner)
    }
    await threads.end(grant)
  }

  @Test func accountRemovalDeletesThreadDraftsAndInvalidatesPriorOwner()
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("offline-thread", database: database)
    let other = try await install("other-thread", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let drafts = DraftStore(persistence: database)
    let saved = try await threads.save(group(owner), owner: owner)
    let otherSaved = try await threads.save(group(other), owner: other)
    let grant = try await threads.begin(saved, owner: owner)
    _ = try await threads.beginPublication(saved.items[0], grant: grant, owner: owner)
    await threads.end(grant)
    let account = try #require(
      try await database.loadAccounts().accounts.first { $0.registration.id == owner.id })
    let removal = try await database.beginRemoval(account: owner.id, expected: account.revision)
    try await database.completeRemoval(account: owner.id, expected: removal.revision)
    await #expect(throws: DraftError.superseded) { try await threads.read(saved.id, owner: owner) }
    #expect(try await drafts.drafts(owner: other).threads == [otherSaved])
    let returning = try await install("offline-thread", database: database, generation: 2)
    #expect(try await drafts.drafts(owner: returning).threads.isEmpty)
    #expect(try await drafts.drafts(owner: returning).drafts.isEmpty)
  }

  @Test(arguments: [false, true])
  func undecodableOrBrokenLinkedChildrenStayUnreadableAndCannotBecomeIndependentPosts(
    undecodable: Bool
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-thread", database: database)
    let saved = try await ThreadDraftStore(persistence: database).save(group(owner), owner: owner)
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let child = try #require(
      try context.fetch(FetchDescriptor<DraftRecord>()).first {
        $0.draftID == saved.items[0].id
      })
    if undecodable {
      child.payload = Data("not a draft".utf8)
    } else {
      var body = try JSONDecoder().decode(DraftPayload.self, from: child.payload)
      body.threadID = UUID()
      child.payload = try JSONEncoder().encode(body)
    }
    try context.save()
    let preserved = child.payload
    let reopened = try await PersistenceActor.open(url: url)
    let drafts = DraftStore(persistence: reopened)
    let batch = try await drafts.drafts(owner: owner)
    #expect(batch.threads.isEmpty && batch.drafts.isEmpty && batch.unreadable.count == 2)
    let threads = ThreadDraftStore(persistence: reopened)
    if undecodable {
      await #expect(throws: DecodingError.self) { try await threads.save(saved, owner: owner) }
    } else {
      await #expect(throws: PersistenceError.corruptRecord) {
        try await threads.save(saved, owner: owner)
      }
    }
    let check = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let rows = try check.fetch(FetchDescriptor<DraftRecord>())
    #expect(rows.count == 4)
    #expect(rows.first { $0.draftID == child.draftID }?.payload == preserved)
  }

  @Test func multipleThreadsIncludingMaxSizeStayOrderedIsolatedAndEditable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("multi-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-multi-owner", database: database)
    let other = try await install("offline-multi-other", database: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)

    let olderThread = try await threads.save(
      ThreadDraft(
        owner: owner.id,
        items: ["A0", "A1", "A2"].map { Draft(owner: owner.id, target: .newPost, text: $0) },
        updatedAt: Date(timeIntervalSince1970: 1_700_000_100)),
      owner: owner)
    var fullThread = try await threads.save(
      ThreadDraft(
        owner: owner.id,
        items: (0..<ThreadDraft.maximumItems).map {
          Draft(owner: owner.id, target: .newPost, text: "Post \($0)")
        },
        updatedAt: Date(timeIntervalSince1970: 1_700_000_200)),
      owner: owner)
    let newestThread = try await threads.save(
      ThreadDraft(
        owner: owner.id,
        items: ["C0", "C1", "C2", "C3"].map {
          Draft(owner: owner.id, target: .newPost, text: $0)
        },
        updatedAt: Date(timeIntervalSince1970: 1_700_000_300)),
      owner: owner)
    let standaloneOld = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Solo old",
        updatedAt: Date(timeIntervalSince1970: 1_700_000_050)),
      owner: owner)
    let standaloneNew = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Solo new",
        updatedAt: Date(timeIntervalSince1970: 1_700_000_150)),
      owner: owner)

    let otherThread = try await threads.save(group(other), owner: other)
    let otherStandalone = try await drafts.save(
      Draft(owner: other.id, target: .newPost, text: "Other solo"), owner: other)

    let initialBatch = try await drafts.drafts(owner: owner)
    #expect(initialBatch.unreadable.isEmpty)
    #expect(initialBatch.drafts == [standaloneNew, standaloneOld])
    #expect(initialBatch.threads.map(\.id) == [newestThread.id, fullThread.id, olderThread.id])
    #expect(initialBatch.threads == [newestThread, fullThread, olderThread])
    #expect(try await threads.read(fullThread.id, owner: owner) == fullThread)
    #expect(fullThread.items.count == ThreadDraft.maximumItems)

    let stale = fullThread
    fullThread.items[12].text = "Edited middle post"
    fullThread.updatedAt = Date(timeIntervalSince1970: 1_700_000_400)
    let edited = try await threads.save(fullThread, owner: owner)
    #expect(edited.revision != stale.revision)
    #expect(edited.items.map(\.id) == stale.items.map(\.id))
    #expect(edited.items[12].text == "Edited middle post")
    #expect(edited.items[0].text == "Post 0" && edited.items[24].text == "Post 24")
    await #expect(throws: DraftError.changed) { try await threads.save(stale, owner: owner) }

    let reopenedDatabase = try await PersistenceActor.open(url: url)
    let reopenedDrafts = DraftStore(persistence: reopenedDatabase)
    let reopenedThreads = ThreadDraftStore(persistence: reopenedDatabase)
    let reopenedBatch = try await reopenedDrafts.drafts(owner: owner)
    #expect(reopenedBatch.unreadable.isEmpty)
    #expect(reopenedBatch.drafts == [standaloneNew, standaloneOld])
    #expect(reopenedBatch.threads.map(\.id) == [edited.id, newestThread.id, olderThread.id])
    #expect(reopenedBatch.threads.first == edited)
    #expect(try await reopenedThreads.read(edited.id, owner: owner) == edited)

    let otherBatch = try await reopenedDrafts.drafts(owner: other)
    #expect(otherBatch.threads == [otherThread])
    #expect(otherBatch.drafts == [otherStandalone])
    #expect(otherBatch.unreadable.isEmpty)
  }

  @Test
  func crossAccountMissingAndOrphanedChildrenStayIsolatedAndNeverBecomeStandaloneDrafts()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("isolation.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-iso-owner", database: database)
    let other = try await install("offline-iso-other", database: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)

    let validThread = try await threads.save(group(owner), owner: owner)
    let missingChildThread = try await threads.save(group(owner), owner: owner)
    let standalone = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Standalone"), owner: owner)
    let otherThread = try await threads.save(group(other), owner: other)

    let crossAccountManifestID = UUID()
    let orphanNonManifestID = UUID()
    let orphanOtherAccountID = UUID()
    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    let missingRow = try #require(
      try context.fetch(FetchDescriptor<DraftRecord>()).first {
        $0.draftID == missingChildThread.items[1].id
      })
    context.delete(missingRow)
    context.insert(
      DraftRecord(
        draftID: crossAccountManifestID, accountKey: owner.id.storageKey,
        formatVersion: DraftRecord.threadManifestFormat,
        payload: try JSONEncoder().encode(
          ThreadManifest(itemIDs: [otherThread.items[0].id], confirmed: [])),
        updatedAt: Date(), revision: UUID()))
    context.insert(
      DraftRecord(
        draftID: orphanNonManifestID, accountKey: owner.id.storageKey,
        formatVersion: DraftRecord.draftFormat,
        payload: try JSONEncoder().encode(
          DraftPayload(
            target: .newPost, text: "Orphan non-manifest", attachments: [],
            threadID: standalone.id)),
        updatedAt: Date(), revision: UUID()))
    context.insert(
      DraftRecord(
        draftID: orphanOtherAccountID, accountKey: owner.id.storageKey,
        formatVersion: DraftRecord.draftFormat,
        payload: try JSONEncoder().encode(
          DraftPayload(
            target: .newPost, text: "Orphan foreign manifest", attachments: [],
            threadID: otherThread.id)),
        updatedAt: Date(), revision: UUID()))
    try context.save()

    let reopened = try await PersistenceActor.open(url: url)
    let reopenedDrafts = DraftStore(persistence: reopened)
    let reopenedThreads = ThreadDraftStore(persistence: reopened)
    let batch = try await reopenedDrafts.drafts(owner: owner)
    #expect(batch.threads == [validThread])
    #expect(batch.drafts == [standalone])
    #expect(batch.unreadable.count == 4)
    #expect(
      Set(batch.unreadable.map(\.id))
        == Set([
          missingChildThread.id, crossAccountManifestID, orphanNonManifestID, orphanOtherAccountID,
        ]))

    await #expect(throws: PersistenceError.corruptRecord) {
      try await reopenedThreads.read(missingChildThread.id, owner: owner)
    }
    await #expect(throws: PersistenceError.corruptRecord) {
      try await reopenedThreads.read(crossAccountManifestID, owner: owner)
    }
    let foreignChildAdopt = ThreadDraft(
      owner: owner.id,
      items: [
        Draft(
          id: otherThread.items[0].id, owner: owner.id, target: .newPost, text: "Steal foreign")
      ])
    await #expect(throws: DraftError.changed) {
      try await reopenedThreads.save(foreignChildAdopt, owner: owner)
    }

    let otherBatch = try await reopenedDrafts.drafts(owner: other)
    #expect(otherBatch.threads == [otherThread])
    #expect(otherBatch.drafts.isEmpty && otherBatch.unreadable.isEmpty)
  }

  @Test func sharedAttachmentsCorruptNeighborDeferralAndSaveRollbackHold() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("attachments-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-attach-owner", database: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let attachments = AttachmentStore(root: root.appendingPathComponent("attachments"))

    func importSynthetic(_ name: String) throws -> DraftAttachment {
      let source = root.appendingPathComponent(name)
      try Data(name.utf8).write(to: source)
      return try attachments.importFile(from: source, owner: owner.id, contentType: "image/png")
    }

    let sharedFile = try importSynthetic("shared.png")
    let exclusiveFile = try importSynthetic("exclusive.png")
    let deferredFile = try importSynthetic("deferred.png")

    _ = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Keeps shared attachment",
        attachments: [sharedFile]),
      owner: owner)
    var inputA = group(owner)
    inputA.items[0].attachments = [sharedFile]
    inputA.items[1].attachments = [exclusiveFile]
    var savedA = try await threads.save(inputA, owner: owner)
    savedA.items[0].attachments = []
    savedA.items[1].attachments = []
    savedA = try await threads.save(savedA, owner: owner, cleaningWith: attachments)

    #expect(throws: AttachmentError.invalidReference) {
      try attachments.url(for: exclusiveFile, owner: owner.id)
    }
    #expect((try? attachments.url(for: sharedFile, owner: owner.id)) != nil)

    var invalidEdit = savedA
    invalidEdit.items[0].text = "Must roll back"
    invalidEdit.items[1].target = .quote(PostIdentity(postID: "999"))
    await #expect(throws: ThreadDraftError.invalid) {
      try await threads.save(invalidEdit, owner: owner)
    }
    let afterRollback = try await threads.read(savedA.id, owner: owner)
    #expect(afterRollback == savedA)

    var inputB = group(owner)
    inputB.items[0].attachments = [deferredFile]
    var savedB = try await threads.save(inputB, owner: owner)

    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    context.insert(
      DraftRecord(
        draftID: UUID(), accountKey: owner.id.storageKey, formatVersion: DraftRecord.draftFormat,
        payload: Data("corrupt neighbor".utf8), updatedAt: Date(), revision: UUID()))
    try context.save()

    let reopened = try await PersistenceActor.open(url: url)
    let reopenedThreads = ThreadDraftStore(persistence: reopened)
    savedB.items[0].attachments = []
    _ = try await reopenedThreads.save(savedB, owner: owner, cleaningWith: attachments)
    #expect((try? attachments.url(for: deferredFile, owner: owner.id)) != nil)

    var inputC = group(owner)
    inputC.items[0].attachments = [deferredFile]
    let savedC = try await reopenedThreads.save(inputC, owner: owner)
    let deletedFiles = try await reopenedThreads.delete(savedC, owner: owner)
    #expect(deletedFiles.isEmpty)
    #expect((try? attachments.url(for: deferredFile, owner: owner.id)) != nil)
  }

  private func uploadManifest(_ task: UUID, owner: AccountRef) -> UploadManifest {
    UploadManifest(
      task: task, owner: owner, purpose: .post, mediaType: "image/png", category: "tweet_image",
      segmentBytes: 4096, totalBytes: 64, sourceSHA256: String(repeating: "b", count: 64),
      stage: .appending, mediaID: "media-\(task.uuidString)", completedSegments: [0],
      createdAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test func threadStoreOperationsFromMainActorRunOffMainThreadAndHonorPreCancellation()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("detached-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-detached-thread", database: database)
    let attachments = AttachmentStore(root: root.appendingPathComponent("attachments"))
    let source = root.appendingPathComponent("photo.png")
    try Data("photo".utf8).write(to: source)
    let file = try attachments.importFile(from: source, owner: owner.id, contentType: "image/png")

    let threads = ThreadDraftStore(persistence: database)
    #if DEBUG
      let actorEntries = DraftTestBox<[Bool]>([])
      await database.observeDraftOperations(onActorEntry: { onMain in
        actorEntries.withLock { $0.append(onMain) }
      })
    #endif

    var input = group(owner)
    input.items[0].attachments = [file]
    let saved = try await threads.save(input, owner: owner)
    #expect(try await threads.read(saved.id, owner: owner) == saved)
    let restored = try await threads.readWithPublications([saved.id], owner: owner)
    #expect(restored[saved.id]?.group == saved)

    var cleaned = saved
    cleaned.items[0].attachments = []
    let afterClean = try await threads.save(cleaned, owner: owner, cleaningWith: attachments)
    #expect(throws: AttachmentError.invalidReference) {
      try attachments.url(for: file, owner: owner.id)
    }
    let deleted = try await threads.delete(afterClean, owner: owner)
    #expect(deleted.isEmpty)

    #if DEBUG
      let recorded = actorEntries.withLock { $0 }
      #expect(recorded.count == 5)
      #expect(recorded.allSatisfy { !$0 })
    #endif

    // Pre-cancelled operations propagate cancellation without entering the actor or advancing
    // session generation.
    let kept = try await threads.save(group(owner), owner: owner)
    #if DEBUG
      let countBeforeCancel = actorEntries.withLock { $0.count }
    #endif
    let futureSession = AccountRef(id: owner.id, sessionGeneration: 2)

    let cancelledRead = Task { @MainActor in
      try await threads.read(kept.id, owner: futureSession)
    }
    cancelledRead.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledRead.value }

    let cancelledSave = Task { @MainActor in
      try await threads.save(kept, owner: futureSession)
    }
    cancelledSave.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledSave.value }

    let cancelledCleanSave = Task { @MainActor in
      try await threads.save(kept, owner: futureSession, cleaningWith: attachments)
    }
    cancelledCleanSave.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledCleanSave.value }

    let cancelledDelete = Task { @MainActor in
      try await threads.delete(kept, owner: futureSession)
    }
    cancelledDelete.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledDelete.value }

    #if DEBUG
      #expect(actorEntries.withLock { $0.count } == countBeforeCancel)
    #endif
    #expect(try await threads.read(kept.id, owner: owner) == kept)
  }

  @Test func threadSaveScansNeighborsOnceCoalescesReceiptsAndPreservesMovedOrSharedMedia()
    async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("single-scan-thread.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-scan-owner", database: database)
    let other = try await install("offline-scan-other", database: database)
    let drafts = DraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let attachments = AttachmentStore(root: root.appendingPathComponent("attachments"))

    let threads = ThreadDraftStore(persistence: database)
    #if DEBUG
      let neighborScans = DraftTestBox(0)
      await database.observeDraftOperations(onNeighborScan: {
        neighborScans.withLock { $0 += 1 }
      })
    #endif

    func importSynthetic(_ name: String) throws -> DraftAttachment {
      let source = root.appendingPathComponent(name)
      try Data(name.utf8).write(to: source)
      return try attachments.importFile(from: source, owner: owner.id, contentType: "image/png")
    }

    let movedFile = try importSynthetic("moved.png")
    let removedFromItem1 = try importSynthetic("removed-1.png")
    let removedFromItem2 = try importSynthetic("removed-2.png")
    let removedItemFile = try importSynthetic("removed-item.png")
    let sharedWithPost = try importSynthetic("shared-post.png")
    let sharedWithPoll = try importSynthetic("shared-poll.png")
    let sharedWithOtherThread = try importSynthetic("shared-thread.png")
    let editedFile = try importSynthetic("edited.png")

    _ = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Standalone neighbor",
        attachments: [sharedWithPost]),
      owner: owner)
    _ = try await drafts.save(
      Draft(
        owner: owner.id, target: .newPost, text: "Poll neighbor",
        poll: DraftPoll(
          choices: [
            DraftPoll.Choice(label: "Choice A", image: sharedWithPoll),
            DraftPoll.Choice(label: "Choice B"),
          ],
          durationMinutes: 60)),
      owner: owner)
    var otherThreadInput = group(owner)
    otherThreadInput.items[0].attachments = [sharedWithOtherThread]
    _ = try await threads.save(otherThreadInput, owner: owner)

    let targetInput = ThreadDraft(
      owner: owner.id,
      items: [
        Draft(owner: owner.id, target: .newPost, text: "Item 0", attachments: [movedFile]),
        Draft(
          owner: owner.id, target: .newPost, text: "Item 1",
          attachments: [removedFromItem1, sharedWithPost]),
        Draft(
          owner: owner.id, target: .newPost, text: "Item 2",
          attachments: [removedFromItem2, sharedWithPoll]),
        Draft(
          owner: owner.id, target: .newPost, text: "Item 3",
          attachments: [removedItemFile, sharedWithOtherThread]),
        Draft(owner: owner.id, target: .newPost, text: "Item 4", attachments: [editedFile]),
      ])
    var saved = try await threads.save(targetInput, owner: owner)

    let allTracked = [
      movedFile, removedFromItem1, removedFromItem2, removedItemFile,
      sharedWithPost, sharedWithPoll, sharedWithOtherThread, editedFile,
    ]
    for file in allTracked {
      try await uploads.save(uploadManifest(file.id, owner: owner))
      try await uploads.save(uploadManifest(file.id, owner: other))
    }

    // Moving an attachment between items performs zero neighbor scans and keeps both its file
    // and its upload receipt.
    #if DEBUG
      neighborScans.withLock { $0 = 0 }
    #endif
    saved.items[0].attachments = []
    saved.items[1].attachments.append(movedFile)
    saved = try await threads.save(saved, owner: owner, cleaningWith: attachments)
    #if DEBUG
      #expect(neighborScans.withLock { $0 } == 0)
    #endif
    #expect((try? attachments.url(for: movedFile, owner: owner.id)) != nil)
    #expect(try await uploads.manifest(task: movedFile.id, owner: owner) != nil)

    // Removing attachments across multiple items, dropping a whole item, and editing another
    // attachment's crop in one save performs exactly one neighbor scan (no post-commit rescan).
    #if DEBUG
      neighborScans.withLock { $0 = 0 }
    #endif
    saved.items[1].attachments = [movedFile]
    saved.items[2].attachments = []
    saved.items.remove(at: 3)
    let crop = DraftMediaEdit(
      sourceSHA256: String(repeating: "a", count: 64),
      operation: .photoCrop(
        MediaPhotoCrop(
          x: 0, y: 0.25, width: 1, height: 0.5, sourceWidth: 128, sourceHeight: 80,
          sourceOrientation: 1)))
    saved.items[3].attachments[0].edit = crop
    saved = try await threads.save(saved, owner: owner, cleaningWith: attachments)
    #if DEBUG
      #expect(neighborScans.withLock { $0 } == 1)
    #endif

    for removed in [removedFromItem1, removedFromItem2, removedItemFile] {
      #expect(throws: AttachmentError.invalidReference) {
        try attachments.url(for: removed, owner: owner.id)
      }
      #expect(try await uploads.manifest(task: removed.id, owner: owner) == nil)
    }
    for preserved in [movedFile, sharedWithPost, sharedWithPoll, sharedWithOtherThread] {
      #expect((try? attachments.url(for: preserved, owner: owner.id)) != nil)
      #expect(try await uploads.manifest(task: preserved.id, owner: owner) != nil)
    }
    // Edited media invalidates its upload receipt while keeping its local file intact.
    #expect((try? attachments.url(for: editedFile, owner: owner.id)) != nil)
    #expect(try await uploads.manifest(task: editedFile.id, owner: owner) == nil)
    // Other account's upload receipts remain isolated and untouched.
    #expect(try await uploads.manifests(owner: other).count == allTracked.count)

    // With a corrupt neighbor present, removed attachments defer both file and receipt cleanup,
    // while changedMediaTasks still unconditionally invalidates its upload receipt.
    let deferredFile = try importSynthetic("deferred-corrupt.png")
    let editedUnderCorrupt = try importSynthetic("edited-corrupt.png")
    let rollbackFile = try importSynthetic("rollback-guard.png")
    let corruptCaseInput = ThreadDraft(
      owner: owner.id,
      items: [
        Draft(owner: owner.id, target: .newPost, text: "Drop me", attachments: [deferredFile]),
        Draft(
          owner: owner.id, target: .newPost, text: "Edit me", attachments: [editedUnderCorrupt]),
        Draft(owner: owner.id, target: .newPost, text: "Guard me", attachments: [rollbackFile]),
      ])
    var corruptSaved = try await threads.save(corruptCaseInput, owner: owner)
    for file in [deferredFile, editedUnderCorrupt, rollbackFile] {
      try await uploads.save(uploadManifest(file.id, owner: owner))
    }

    // Attempting to change media while keeping an upload receipt fails and rolls back without
    // deleting removed attachments or receipts.
    var badEdit = corruptSaved
    badEdit.items[2].attachments = []
    badEdit.items[1].attachments[0].setWarnings([.adultContent])
    badEdit.items[1].attachments[0].upload = UploadedMedia(
      mediaID: "stale-upload", byteCount: 64, sha256: String(repeating: "c", count: 64),
      uploadedAt: Date())
    await #expect(throws: PersistenceError.corruptRecord) {
      try await threads.save(badEdit, owner: owner, cleaningWith: attachments)
    }
    #expect(try await threads.read(corruptSaved.id, owner: owner) == corruptSaved)
    #expect((try? attachments.url(for: rollbackFile, owner: owner.id)) != nil)
    #expect(try await uploads.manifest(task: rollbackFile.id, owner: owner) != nil)

    let context = ModelContext(try await PersistenceActor.makeContainer(url: url))
    context.insert(
      DraftRecord(
        draftID: UUID(), accountKey: owner.id.storageKey, formatVersion: DraftRecord.draftFormat,
        payload: Data("corrupt neighbor".utf8), updatedAt: Date(), revision: UUID()))
    try context.save()

    let reopened = try await PersistenceActor.open(url: url)
    let reopenedThreads = ThreadDraftStore(persistence: reopened)
    #if DEBUG
      let reopenedScans = DraftTestBox(0)
      await reopened.observeDraftOperations(onNeighborScan: {
        reopenedScans.withLock { $0 += 1 }
      })
    #endif
    let reopenedUploads = UploadManifestStore(persistence: reopened)

    corruptSaved.items[0].attachments = []
    corruptSaved.items[1].attachments[0].setWarnings([.adultContent])
    _ = try await reopenedThreads.save(corruptSaved, owner: owner, cleaningWith: attachments)
    #if DEBUG
      #expect(reopenedScans.withLock { $0 } == 1)
    #endif
    #expect((try? attachments.url(for: deferredFile, owner: owner.id)) != nil)
    #expect(try await reopenedUploads.manifest(task: deferredFile.id, owner: owner) != nil)
    #expect((try? attachments.url(for: editedUnderCorrupt, owner: owner.id)) != nil)
    #expect(try await reopenedUploads.manifest(task: editedUnderCorrupt.id, owner: owner) == nil)
  }

  @Test func postCommitCancellationDoesNotLoseCommittedThreadSaveOrSkipCleanup() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("post-commit-cancel.store")
    let database = try await PersistenceActor.open(url: url)
    let owner = try await install("offline-cancel-owner", database: database)
    let threads = ThreadDraftStore(persistence: database)
    let attachments = AttachmentStore(root: root.appendingPathComponent("attachments"))

    func importSynthetic(_ name: String) throws -> DraftAttachment {
      let source = root.appendingPathComponent(name)
      try Data(name.utf8).write(to: source)
      return try attachments.importFile(from: source, owner: owner.id, contentType: "image/png")
    }

    let firstFile = try importSynthetic("first.png")
    let secondFile = try importSynthetic("second.png")
    var input = group(owner)
    input.items[0].attachments = [firstFile]
    input.items[1].attachments = [secondFile]
    let saved = try await threads.save(input, owner: owner)

    var edited = saved
    edited.items[0].attachments = []
    edited.items[1].attachments = []

    let taskBox = DraftTestBox<Task<ThreadDraft, any Error>?>(nil)
    let spy = CancellingAttachmentStore(wrapping: attachments) {
      taskBox.withLock { $0 }?.cancel()
    }
    let saveTask = Task { @MainActor in
      try await threads.save(edited, owner: owner, cleaningWith: spy)
    }
    taskBox.withLock { $0 = saveTask }

    let committed = try await saveTask.value
    #expect(spy.didCancel)
    #expect(Set(spy.removedIDs) == Set([firstFile.id, secondFile.id]))
    #expect(spy.removeOnMainThread == [false, false])
    #expect(throws: AttachmentError.invalidReference) {
      try attachments.url(for: firstFile, owner: owner.id)
    }
    #expect(throws: AttachmentError.invalidReference) {
      try attachments.url(for: secondFile, owner: owner.id)
    }
    #expect(try await threads.read(saved.id, owner: owner) == committed)
  }
}

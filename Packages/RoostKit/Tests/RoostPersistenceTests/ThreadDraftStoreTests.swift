import Foundation
import RoostDomain
import RoostIdentity
import SwiftData
import Testing

@testable import RoostPersistence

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
}

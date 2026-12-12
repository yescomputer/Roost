import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftData
import Testing

@testable import RoostPersistence

extension PersistenceActor {
  fileprivate func corruptDraftPayload(_ id: UUID) throws {
    let rows = try modelContext.fetch(FetchDescriptor<DraftRecord>())
    for row in rows where row.draftID == id {
      row.payload = Data("not valid json".utf8)
    }
    try modelContext.save()
  }
}

@Suite(.timeLimit(.minutes(1))) struct DraftBatchDeletionTests {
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

  private func attachment(_ name: String) -> DraftAttachment {
    DraftAttachment(relativePath: name, contentType: "image/jpeg", byteCount: 32)
  }

  private func uploadManifest(_ task: UUID, owner: AccountRef) -> UploadManifest {
    UploadManifest(
      task: task, owner: owner, purpose: .post, mediaType: "image/jpeg", category: "tweet_image",
      segmentBytes: 4096, totalBytes: 32, sourceSHA256: "digest", stage: .appending,
      mediaID: "media-\(task.uuidString)", completedSegments: [0],
      createdAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  private func thread(_ owner: AccountID, texts: [String], attachments: [[DraftAttachment]] = [])
    -> ThreadDraft
  {
    let items = texts.enumerated().map { index, text in
      Draft(
        owner: owner, target: .newPost, text: text,
        attachments: index < attachments.count ? attachments[index] : [])
    }
    return ThreadDraft(owner: owner, items: items)
  }

  @Test func batchDeletePreservesSharedAttachmentsUploadRowsAndOtherAccountIsolation() async throws
  {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = try await PersistenceActor.open(url: root.appendingPathComponent("mixed.store"))
    let first = try await install("100001", store: database)
    let second = try await install("100002", store: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)

    let uniquePostImg = attachment("unique-post.jpg")
    let uniquePollImg = attachment("unique-poll.jpg")
    let uniqueThreadImg = attachment("unique-thread.jpg")
    let sharedInBatchImg = attachment("shared-in-batch.jpg")
    let sharedWithPostImg = attachment("shared-with-post.jpg")
    let sharedWithPollImg = attachment("shared-with-poll.jpg")
    let sharedWithThreadImg = attachment("shared-with-thread.jpg")
    let otherAccountImg = attachment("other-account.jpg")

    for att in [
      uniquePostImg, uniquePollImg, uniqueThreadImg, sharedInBatchImg,
      sharedWithPostImg, sharedWithPollImg, sharedWithThreadImg,
    ] {
      try await uploads.save(uploadManifest(att.id, owner: first))
    }
    try await uploads.save(uploadManifest(otherAccountImg.id, owner: second))

    let postToDelete = try await drafts.save(
      Draft(
        owner: first.id, target: .newPost, text: "Delete post",
        attachments: [uniquePostImg, sharedInBatchImg, sharedWithPostImg]),
      owner: first)
    let pollToDelete = try await drafts.save(
      Draft(
        owner: first.id, target: .newPost, text: "Delete poll",
        poll: DraftPoll(
          choices: [
            DraftPoll.Choice(label: "A", image: uniquePollImg),
            DraftPoll.Choice(label: "B", image: sharedWithPollImg),
          ],
          durationMinutes: 1440, imageIntent: true)),
      owner: first)
    let threadToDelete = try await threads.save(
      thread(
        first.id, texts: ["Delete part 1", "Delete part 2"],
        attachments: [[uniqueThreadImg, sharedInBatchImg], [sharedWithThreadImg]]),
      owner: first)

    let survivingPost = try await drafts.save(
      Draft(
        owner: first.id, target: .newPost, text: "Keep post",
        attachments: [sharedWithPostImg]),
      owner: first)
    let survivingPoll = try await drafts.save(
      Draft(
        owner: first.id, target: .newPost, text: "Keep poll",
        poll: DraftPoll(
          choices: [
            DraftPoll.Choice(label: "Keep A", image: sharedWithPollImg),
            DraftPoll.Choice(label: "Keep B"),
          ],
          durationMinutes: 1440, imageIntent: true)),
      owner: first)
    let survivingThread = try await threads.save(
      thread(
        first.id, texts: ["Keep thread 1", "Keep thread 2"],
        attachments: [[sharedWithThreadImg], []]),
      owner: first)
    let foreignDraft = try await drafts.save(
      Draft(
        owner: second.id, target: .newPost, text: "Other account",
        attachments: [otherAccountImg]),
      owner: second)

    // Cross-account target fails the whole batch with wrongOwner and changes nothing.
    let crossAccountRequest = DraftBatchDeletionRequest(
      drafts: [
        DraftDeletionTarget(id: postToDelete.id, revision: try #require(postToDelete.revision)),
        DraftDeletionTarget(id: foreignDraft.id, revision: try #require(foreignDraft.revision)),
      ])
    await #expect(throws: DraftError.wrongOwner) {
      try await drafts.deleteBatch(crossAccountRequest, owner: first)
    }
    #expect(try await drafts.draft(postToDelete.id, owner: first) == postToDelete)
    #expect(try await drafts.draft(foreignDraft.id, owner: second) == foreignDraft)

    let request = DraftBatchDeletionRequest(
      drafts: [
        DraftDeletionTarget(id: postToDelete.id, revision: try #require(postToDelete.revision)),
        DraftDeletionTarget(id: pollToDelete.id, revision: try #require(pollToDelete.revision)),
      ],
      threads: [threadToDelete])
    #if DEBUG
      let scans = DraftTestBox(0)
      await database.observeDraftOperations(onNeighborScan: { scans.withLock { $0 += 1 } })
    #endif
    let result = try await drafts.deleteBatch(request, owner: first)
    #if DEBUG
      #expect(scans.withLock { $0 } == 1)
    #endif

    let surviving = try await drafts.drafts(owner: first)
    #expect(surviving.drafts.allSatisfy { $0.id != postToDelete.id && $0.id != pollToDelete.id })
    #expect(surviving.threads.allSatisfy { $0.id != threadToDelete.id })
    let expectedUnreferenced: Set<UUID> = [
      uniquePostImg.id, uniquePollImg.id, uniqueThreadImg.id, sharedInBatchImg.id,
    ]
    #expect(result.count == expectedUnreferenced.count)
    #expect(Set(result.map(\.id)) == expectedUnreferenced)

    for id in expectedUnreferenced {
      #expect(try await uploads.manifest(task: id, owner: first) == nil)
    }
    for preservedID in [sharedWithPostImg.id, sharedWithPollImg.id, sharedWithThreadImg.id] {
      #expect(try await uploads.manifest(task: preservedID, owner: first) != nil)
    }
    #expect(try await uploads.manifest(task: otherAccountImg.id, owner: second) != nil)

    let remainingFirst = try await drafts.drafts(owner: first)
    #expect(Set(remainingFirst.drafts.map(\.id)) == [survivingPost.id, survivingPoll.id])
    #expect(remainingFirst.threads == [survivingThread])
    #expect(try await drafts.drafts(owner: second).drafts == [foreignDraft])
  }

  @Test(arguments: [false, true])
  func batchDeleteWithCorruptNeighborDefersAttachmentAndUploadCleanup(corruptThread: Bool)
    async throws
  {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)

    let postImg = attachment("post.jpg")
    let threadImg = attachment("thread.jpg")
    try await uploads.save(uploadManifest(postImg.id, owner: owner))
    try await uploads.save(uploadManifest(threadImg.id, owner: owner))

    let post = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Post", attachments: [postImg]),
      owner: owner)
    let group = try await threads.save(
      thread(owner.id, texts: ["Thread 1", "Thread 2"], attachments: [[threadImg], []]),
      owner: owner)

    let corruptID: UUID
    if corruptThread {
      let badThread = try await threads.save(
        thread(owner.id, texts: ["Corrupt thread 1", "Corrupt thread 2"]), owner: owner)
      corruptID = badThread.id
    } else {
      let badPost = try await drafts.save(
        Draft(owner: owner.id, target: .newPost, text: "Corrupt neighbor"), owner: owner)
      corruptID = badPost.id
    }
    try await database.corruptDraftPayload(corruptID)

    let result = try await drafts.deleteBatch(
      DraftBatchDeletionRequest(
        drafts: [DraftDeletionTarget(id: post.id, revision: try #require(post.revision))],
        threads: [group]),
      owner: owner)

    let remaining = try await drafts.drafts(owner: owner)
    #expect(!remaining.drafts.contains { $0.id == post.id })
    #expect(!remaining.threads.contains { $0.id == group.id })
    #expect(result.isEmpty)
    #expect(try await uploads.manifest(task: postImg.id, owner: owner) != nil)
    #expect(try await uploads.manifest(task: threadImg.id, owner: owner) != nil)

    let after = try await drafts.drafts(owner: owner)
    #expect(after.drafts.isEmpty && after.threads.isEmpty)
    #expect(after.unreadable.contains { $0.id == corruptID })
  }

  @Test func batchDeleteRollsBackAtomicallyOnConflictProtectionAndSupersession() async throws {
    let database = try await PersistenceActor.open(inMemory: true)
    let owner = try await install("100001", store: database)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let uploads = UploadManifestStore(persistence: database)
    let unsent = UnsentPublicationStore(persistence: database)

    let validImg = attachment("valid.jpg")
    try await uploads.save(uploadManifest(validImg.id, owner: owner))

    let validPost = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Valid", attachments: [validImg]),
      owner: owner)
    let staleBase = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Original"), owner: owner)
    var edited = staleBase
    edited.text = "Edited elsewhere"
    let newerPost = try await drafts.save(edited, owner: owner)

    let uncertainPost = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Uncertain"), owner: owner)
    _ = try await drafts.beginPublication(uncertainPost, owner: owner)

    let unsentBase = try await drafts.save(
      Draft(owner: owner.id, target: .newPost, text: "Locked unsent"), owner: owner)
    let lockedUnsent = try await unsent.begin(
      UnsentPublication(
        owner: owner, draftID: unsentBase.id, operation: .createDraft,
        content: .text(unsentBase.text), baselineIDs: []),
      draft: unsentBase, owner: owner)

    let busyThread = try await threads.save(
      thread(owner.id, texts: ["Busy 1", "Busy 2"]), owner: owner)
    let staleThreadBase = try await threads.save(
      thread(owner.id, texts: ["Thread old 1", "Thread old 2"]), owner: owner)
    var editedThread = staleThreadBase
    editedThread.items[0].text = "Thread edited 1"
    let newerThread = try await threads.save(editedThread, owner: owner)

    let validTarget = DraftDeletionTarget(
      id: validPost.id, revision: try #require(validPost.revision))

    // 1. Stale post revision CAS fails whole batch.
    await #expect(throws: DraftError.changed) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [
          validTarget,
          DraftDeletionTarget(id: staleBase.id, revision: try #require(staleBase.revision)),
        ]),
        owner: owner)
    }

    // 2. Uncertain post publication receipt fails whole batch.
    await #expect(throws: DraftPublicationError.uncertain) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [
          validTarget,
          DraftDeletionTarget(
            id: uncertainPost.id, revision: try #require(uncertainPost.revision)),
        ]),
        owner: owner)
    }

    // 3. Locked unsent publication fails whole batch.
    await #expect(throws: DraftPublicationError.uncertain) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [
          validTarget,
          DraftDeletionTarget(
            id: lockedUnsent.id, revision: try #require(lockedUnsent.revision)),
        ]),
        owner: owner)
    }

    // 4. Stale thread value CAS fails whole batch.
    await #expect(throws: DraftError.changed) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [validTarget], threads: [staleThreadBase]),
        owner: owner)
    }

    // 5. Active ThreadRunGrant fails whole batch with busy.
    let grant = try await threads.begin(busyThread, owner: owner)
    await #expect(throws: ThreadDraftError.busy) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [validTarget], threads: [busyThread]),
        owner: owner)
    }

    // 6. Unconfirmed thread item receipt fails whole batch with uncertain even after grant ends.
    let nextItem = try #require(try await threads.prepareNext(grant, owner: owner))
    _ = try await threads.beginPublication(nextItem, grant: grant, owner: owner)
    await threads.end(grant)
    await #expect(throws: ThreadDraftError.uncertain) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [validTarget], threads: [busyThread]),
        owner: owner)
    }

    // 7. Superseded session generation fails whole batch.
    let newerSession = AccountRef(id: owner.id, sessionGeneration: 2)
    await drafts.synchronize(newerSession)
    await #expect(throws: DraftError.superseded) {
      try await drafts.deleteBatch(
        DraftBatchDeletionRequest(drafts: [validTarget], threads: [newerThread]),
        owner: owner)
    }

    // Every single row and upload manifest survived all rolled-back attempts.
    let surviving = try await drafts.drafts(owner: newerSession)
    #expect(
      Set(surviving.drafts.map(\.id)) == [
        validPost.id, newerPost.id, uncertainPost.id, lockedUnsent.id,
      ])
    #expect(Set(surviving.threads.map(\.id)) == [busyThread.id, newerThread.id])
    #expect(try await uploads.manifest(task: validImg.id, owner: newerSession) != nil)
  }
}

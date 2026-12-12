import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import SwiftData
import Synchronization
import Testing

@testable import RoostPersistence
@testable import RoostUI

@MainActor @Suite(.serialized) struct UnsentPublicationDetachedTests {
  private actor CountingDraftStore: DraftStoring {
    let base: DraftStore
    private(set) var listReads = 0
    init(_ base: DraftStore) { self.base = base }
    func resetReads() { listReads = 0 }
    func validateOwner(_ owner: AccountRef) async throws {
      try await base.validateOwner(owner)
    }
    func drafts(owner: AccountRef) async throws -> DraftBatch {
      listReads += 1
      return try await base.drafts(owner: owner)
    }
    func draft(_ id: UUID, owner: AccountRef) async throws -> Draft? {
      try await base.draft(id, owner: owner)
    }
    func save(_ draft: Draft, owner: AccountRef) async throws -> Draft {
      try await base.save(draft, owner: owner)
    }
    func delete(_ id: UUID, revision: UUID, owner: AccountRef) async throws -> [DraftAttachment] {
      try await base.delete(id, revision: revision, owner: owner)
    }
  }

  private func receipt(
    draft: Draft, owner: AccountRef, operation: UnsentOperation, auxiliary: Bool = false
  ) -> UnsentPublication {
    UnsentPublication(
      owner: owner, draftID: draft.id, operation: operation,
      content: .text(draft.text), baselineIDs: operation.isCreate ? [] : nil,
      auxiliary: auxiliary)
  }

  @Test func stageAndBeginRunOffMainActorAndHonorPreCancellation() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let first = try await s.draft("SYNTHETIC stage body")
    let second = try await s.draft("SYNTHETIC begin body")

    #if DEBUG
      let actorEntries = Mutex<[Bool]>([])
      let commitEntries = Mutex<[Bool]>([])
      await s.database.observeUnsentActorEntry { onMain in
        actorEntries.withLock { $0.append(onMain) }
      }
      await s.database.setPublicationCommitBoundary {
        commitEntries.withLock { $0.append(Thread.isMainThread) }
      }
    #endif

    let staged = try await s.journal.stage(
      receipt(draft: first, owner: s.owner, operation: .createDraft, auxiliary: true),
      draft: first, owner: s.owner)
    #expect(staged.unsent?.phase == .ready && staged.unsent?.auxiliary == true)
    #expect(staged.revision != first.revision)

    let begun = try await s.journal.begin(
      receipt(draft: second, owner: s.owner, operation: .editDraft("SYNTHETIC-target")),
      draft: second, owner: s.owner)
    #expect(begun.unsent?.phase == .pending && begun.unsent?.locksSending == true)
    #expect(begun.revision != second.revision)

    #if DEBUG
      #expect(actorEntries.withLock { $0 } == [false, false])
      #expect(commitEntries.withLock { $0 } == [false, false])
    #endif

    // Pre-cancelled stage/begin propagate cancellation without entering the actor, advancing
    // session generation, or modifying the carrier draft.
    let kept = try await s.draft("SYNTHETIC kept")
    #if DEBUG
      let entryCountBeforeCancel = actorEntries.withLock { $0.count }
      let commitCountBeforeCancel = commitEntries.withLock { $0.count }
    #endif
    let futureSession = AccountRef(
      id: s.owner.id, sessionGeneration: s.owner.sessionGeneration + 1)

    let cancelledStage = Task { @MainActor in
      try await s.journal.stage(
        receipt(draft: kept, owner: futureSession, operation: .createDraft, auxiliary: true),
        draft: kept, owner: futureSession)
    }
    cancelledStage.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledStage.value }

    let cancelledBegin = Task { @MainActor in
      try await s.journal.begin(
        receipt(draft: kept, owner: futureSession, operation: .createDraft),
        draft: kept, owner: futureSession)
    }
    cancelledBegin.cancel()
    await #expect(throws: CancellationError.self) { try await cancelledBegin.value }

    #if DEBUG
      #expect(actorEntries.withLock { $0.count } == entryCountBeforeCancel)
      #expect(commitEntries.withLock { $0.count } == commitCountBeforeCancel)
    #endif
    #expect(try await s.drafts.draft(kept.id, owner: s.owner) == kept)

    let cold = try await s.coldRestart()
    #expect(try await cold.drafts.draft(first.id, owner: cold.owner) == staged)
    #expect(try await cold.drafts.draft(second.id, owner: cold.owner) == begun)
    #expect(try await cold.drafts.draft(kept.id, owner: cold.owner) == kept)
  }

  #if DEBUG
    @Test func commitBoundaryFailureRollsBackAtomicallyWithoutMutatingCarrier() async throws {
      let s = try await UnsentTestSystem.make(disk: true)
      defer { s.close() }
      let original = try await s.draft("SYNTHETIC rollback body")

      await s.database.setPublicationCommitBoundary { throw CancellationError() }
      await #expect(throws: CancellationError.self) {
        try await s.journal.stage(
          receipt(draft: original, owner: s.owner, operation: .createDraft, auxiliary: true),
          draft: original, owner: s.owner)
      }
      #expect(try await s.drafts.draft(original.id, owner: s.owner) == original)

      await s.database.setPublicationCommitBoundary { throw CocoaError(.fileWriteOutOfSpace) }
      await #expect(throws: CocoaError.self) {
        try await s.journal.begin(
          receipt(draft: original, owner: s.owner, operation: .editDraft("SYNTHETIC-t1")),
          draft: original, owner: s.owner)
      }
      let cold = try await s.coldRestart()
      #expect(try await cold.drafts.draft(original.id, owner: cold.owner) == original)

      await s.database.setPublicationCommitBoundary {}
      let committed = try await s.journal.begin(
        receipt(draft: original, owner: s.owner, operation: .editDraft("SYNTHETIC-t1")),
        draft: original, owner: s.owner)
      #expect(committed.unsent?.phase == .pending && committed.revision != original.revision)
    }
  #endif

  @Test func beginUnsentValidatesAllNonManifestNeighborsIncludingEmptyTargets() async throws {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let threads = ThreadDraftStore(persistence: s.database)
    _ = try await threads.save(
      ThreadDraft(
        owner: s.owner.id,
        items: [
          Draft(owner: s.owner.id, target: .newPost, text: "SYNTHETIC part 1"),
          Draft(owner: s.owner.id, target: .newPost, text: "SYNTHETIC part 2"),
        ]),
      owner: s.owner)

    // Thread manifests are skipped; staging and beginning on a clean account succeed.
    let clean = try await s.draft("SYNTHETIC clean")
    let staged = try await s.journal.stage(
      receipt(draft: clean, owner: s.owner, operation: .createDraft, auxiliary: true),
      draft: clean, owner: s.owner)
    #expect(staged.unsent?.phase == .ready)

    // A corrupt row belonging to another account does not block this account.
    let otherAccount = try await s.loginAgain(userID: "100002")
    let dbURL = s.root.appendingPathComponent("database.store")
    let corruptBytes = Data(#"{"future":true}"#.utf8)
    do {
      let context = ModelContext(try await PersistenceActor.makeContainer(url: dbURL))
      context.insert(
        DraftRecord(
          draftID: UUID(), accountKey: otherAccount.id.storageKey,
          formatVersion: DraftRecord.draftFormat, payload: corruptBytes,
          updatedAt: Date(), revision: UUID()))
      try context.save()
    }
    let afterOtherCorrupt = try await s.coldRestart()
    let allowed = try await afterOtherCorrupt.journal.stage(
      receipt(
        draft: staged, owner: afterOtherCorrupt.owner, operation: .createDraft, auxiliary: true),
      draft: staged, owner: afterOtherCorrupt.owner)
    #expect(allowed.revision != staged.revision)

    // A corrupt row in this account MUST fail readability checks even when targetIDs is empty.
    do {
      let context = ModelContext(try await PersistenceActor.makeContainer(url: dbURL))
      context.insert(
        DraftRecord(
          draftID: UUID(), accountKey: afterOtherCorrupt.owner.id.storageKey,
          formatVersion: DraftRecord.draftFormat, payload: corruptBytes,
          updatedAt: Date(), revision: UUID()))
      try context.save()
    }
    let afterSameCorrupt = try await afterOtherCorrupt.coldRestart()
    let owner = afterSameCorrupt.owner
    await #expect(throws: DecodingError.self) {
      try await afterSameCorrupt.journal.stage(
        receipt(draft: allowed, owner: owner, operation: .createDraft, auxiliary: true),
        draft: allowed, owner: owner)
    }
    await #expect(throws: DecodingError.self) {
      try await afterSameCorrupt.journal.begin(
        receipt(
          draft: allowed, owner: owner, operation: .createScheduled(UnsentTestSystem.seconds)),
        draft: allowed, owner: owner)
    }
    await #expect(throws: DecodingError.self) {
      try await afterSameCorrupt.journal.begin(
        receipt(draft: allowed, owner: owner, operation: .editDraft("SYNTHETIC-t1")),
        draft: allowed, owner: owner)
    }
    #expect(try await afterSameCorrupt.drafts.draft(allowed.id, owner: owner) == allowed)
  }

  @Test func crossWindowLocksTargetMatchingCASAndAuxiliaryGuardsRemainIntact() async throws {
    let s = try await UnsentTestSystem.make()
    defer { s.close() }
    let otherAccount = try await s.loginAgain(userID: "100002")

    let holder = try await s.draft("SYNTHETIC holder")
    let lockedSingle = try await s.journal.begin(
      receipt(draft: holder, owner: s.owner, operation: .editDraft("SYNTHETIC-t1")),
      draft: holder, owner: s.owner)
    #expect(lockedSingle.unsent?.locksSending == true)

    // Stale CAS revision throws DraftError.changed.
    await #expect(throws: DraftError.changed) {
      try await s.journal.begin(
        receipt(draft: holder, owner: s.owner, operation: .createDraft),
        draft: holder, owner: s.owner)
    }
    // Locked carrier itself throws DraftPublicationError.uncertain.
    await #expect(throws: DraftPublicationError.uncertain) {
      try await s.journal.begin(
        receipt(draft: lockedSingle, owner: s.owner, operation: .createDraft),
        draft: lockedSingle, owner: s.owner)
    }

    // Competing drafts targeting the same remote ID in the same kind are blocked (single & multi).
    let competitor = try await s.draft("SYNTHETIC competitor")
    for blockedOp in [
      UnsentOperation.editDraft("SYNTHETIC-t1"),
      .publishDraft("SYNTHETIC-t1"),
      .deleteDrafts(["SYNTHETIC-t2", "SYNTHETIC-t1"]),
    ] {
      await #expect(throws: DraftPublicationError.uncertain) {
        try await s.journal.begin(
          receipt(draft: competitor, owner: s.owner, operation: blockedOp),
          draft: competitor, owner: s.owner)
      }
    }

    // Different kind, disjoint target, empty target, and other account remain allowed.
    let diffKind = try await s.journal.stage(
      receipt(
        draft: competitor, owner: s.owner,
        operation: .editScheduled("SYNTHETIC-t1", UnsentTestSystem.seconds), auxiliary: true),
      draft: competitor, owner: s.owner)
    let disjoint = try await s.journal.stage(
      receipt(
        draft: diffKind, owner: s.owner, operation: .editDraft("SYNTHETIC-t2"), auxiliary: true),
      draft: diffKind, owner: s.owner)
    let emptyTarget = try await s.journal.stage(
      receipt(draft: disjoint, owner: s.owner, operation: .createDraft, auxiliary: true),
      draft: disjoint, owner: s.owner)
    let otherDraft = try await s.drafts.save(
      Draft(owner: otherAccount.id, target: .newPost, text: "SYNTHETIC other"), owner: otherAccount)
    _ = try await s.journal.begin(
      receipt(draft: otherDraft, owner: otherAccount, operation: .editDraft("SYNTHETIC-t1")),
      draft: otherDraft, owner: otherAccount)

    // Multi-target lock overlaps both single and multi-target requests, while allowing disjoint.
    let batchHolder = try await s.draft("SYNTHETIC batch")
    _ = try await s.journal.begin(
      receipt(
        draft: batchHolder, owner: s.owner,
        operation: .deleteDrafts(["SYNTHETIC-b1", "SYNTHETIC-b2"])),
      draft: batchHolder, owner: s.owner)
    for blockedOp in [
      UnsentOperation.editDraft("SYNTHETIC-b2"),
      .deleteDrafts(["SYNTHETIC-b2", "SYNTHETIC-b3"]),
    ] {
      await #expect(throws: DraftPublicationError.uncertain) {
        try await s.journal.begin(
          receipt(draft: emptyTarget, owner: s.owner, operation: blockedOp),
          draft: emptyTarget, owner: s.owner)
      }
    }
    let afterBatch = try await s.journal.stage(
      receipt(
        draft: emptyTarget, owner: s.owner,
        operation: .deleteDrafts(["SYNTHETIC-b3", "SYNTHETIC-b4"]), auxiliary: true),
      draft: emptyTarget, owner: s.owner)

    // Unlocked (.ready) neighbor for "SYNTHETIC-b3" does not lock a competing draft.
    let sibling = try await s.draft("SYNTHETIC sibling")
    _ = try await s.journal.begin(
      receipt(draft: sibling, owner: s.owner, operation: .editDraft("SYNTHETIC-b3")),
      draft: sibling, owner: s.owner)
    #expect(afterBatch.unsent?.locksSending == false)

    // Auxiliary ready stage refuses a draft carrying attachments.
    let withAttachment = try await s.drafts.save(
      Draft(
        owner: s.owner.id, target: .newPost, text: "SYNTHETIC photo",
        attachments: [
          DraftAttachment(
            relativePath: "photo.png", contentType: "image/png", byteCount: 8)
        ]),
      owner: s.owner)
    await #expect(throws: DraftError.changed) {
      try await s.journal.stage(
        receipt(draft: withAttachment, owner: s.owner, operation: .createDraft, auxiliary: true),
        draft: withAttachment, owner: s.owner)
    }

    // Superseded session generation is rejected.
    let newerSession = AccountRef(
      id: s.owner.id, sessionGeneration: s.owner.sessionGeneration + 1)
    await s.drafts.synchronize(newerSession)
    await #expect(throws: DraftError.superseded) {
      try await s.journal.stage(
        receipt(draft: afterBatch, owner: s.owner, operation: .createDraft, auxiliary: true),
        draft: afterBatch, owner: s.owner)
    }
  }

  @Test func saveLocalCopyStagesOffMainActorAndReusesSingleReadForRetainedLockedCopy()
    async throws
  {
    let s = try await UnsentTestSystem.make(disk: true)
    defer { s.close() }
    let source = UnsentPost(
      id: "SYNTHETIC-source", kind: .draft, content: .text("SYNTHETIC body"), authorID: "100001")
    let countingDrafts = CountingDraftStore(s.drafts)
    let model = UnsentPostsModel(
      owner: s.owner, coordinator: s.coordinator(), drafts: countingDrafts,
      journal: s.journal, publisher: try s.publisher())

    #if DEBUG
      let actorEntries = Mutex<[Bool]>([])
      await s.database.observeUnsentActorEntry { onMain in
        actorEntries.withLock { $0.append(onMain) }
      }
    #endif

    let created = try #require(
      await model.saveLocalCopy(
        content: source.content, source: source, kind: .draft, date: Date()))
    #expect(model.localCopies.map(\.id) == [created.id])

    let edited = try #require(
      await model.saveLocalCopy(
        content: .text("SYNTHETIC updated"), source: source, kind: .draft, date: Date(),
        existing: created))
    #expect(edited.id == created.id && edited.text == "SYNTHETIC updated")
    #if DEBUG
      let recorded = actorEntries.withLock { $0 }
      #expect(!recorded.isEmpty && recorded.allSatisfy { !$0 })
    #endif

    // Lock the auxiliary copy, then invoke saveLocalCopy without `existing`: it returns the
    // retained copy and refreshes localCopies from the same single drafts(owner:) read.
    let locked = try await s.journal.begin(
      UnsentPublication(
        owner: s.owner, draftID: edited.id, operation: .editDraft(source.id),
        content: .text(edited.text), baselineIDs: nil, auxiliary: true, targets: [source]),
      draft: edited, owner: s.owner)
    await countingDrafts.resetReads()

    let reused = try #require(
      await model.saveLocalCopy(
        content: .text("SYNTHETIC while locked"), source: source, kind: .draft, date: Date()))
    #expect(reused == locked)
    #expect(model.localCopies == [locked] && model.localCopyResult?.saved == true)
    #expect(await countingDrafts.listReads == 1)
  }
}

#if DEBUG
  extension PersistenceActor {
    fileprivate func observeUnsentActorEntry(_ action: (@Sendable (Bool) -> Void)?) {
      draftActorEntry = action
    }
  }
#endif

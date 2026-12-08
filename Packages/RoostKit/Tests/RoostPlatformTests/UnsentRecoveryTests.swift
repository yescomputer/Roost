import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostLive
import RoostPersistence
import RoostProtocol
import Testing

actor UnsentFaultJournal: UnsentPublicationPersisting {
  enum Fault: Sendable { case none, begin, acknowledgement, cleanup, complete, cleanupProgress }
  let base: UnsentPublicationStore
  var fault: Fault
  private var beforeRelease: @Sendable () async -> Void = {}
  let afterPublished: @Sendable () async -> Void
  init(
    _ base: UnsentPublicationStore, _ fault: Fault,
    afterPublished: @escaping @Sendable () async -> Void = {}
  ) {
    self.base = base
    self.fault = fault
    self.afterPublished = afterPublished
  }
  func set(_ value: Fault) { fault = value }
  func setBeforeRelease(_ action: @escaping @Sendable () async -> Void) { beforeRelease = action }
  func begin(_ receipt: UnsentPublication, draft: Draft, owner: AccountRef) async throws -> Draft {
    if fault == .begin { throw DraftError.changed }
    return try await base.begin(receipt, draft: draft, owner: owner)
  }
  func update(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
    // The acknowledged write is recorded as confirmed in one update.
    if fault == .acknowledgement && receipt.phase == .confirmed && receipt.cleanupFiles == nil {
      throw DraftError.changed
    }
    if fault == .cleanupProgress && receipt.cleanupFiles == [] { throw DraftError.changed }
    let result = try await base.update(receipt, owner: owner)
    if receipt.phase == .published { await afterPublished() }
    return result
  }
  func release(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
    await beforeRelease()
    return try await base.release(receipt, owner: owner)
  }
  func releaseUndispatched(
    _ receipt: UnsentPublication, owner: AccountRef, publicationAttempt: UUID?
  ) async throws
    -> Draft
  {
    await beforeRelease()
    return try await base.releaseUndispatched(
      receipt, owner: owner, publicationAttempt: publicationAttempt)
  }
  func prepareCleanup(_ receipt: UnsentPublication, owner: AccountRef) async throws -> Draft {
    if fault == .cleanup { throw DraftError.changed }
    return try await base.prepareCleanup(receipt, owner: owner)
  }
  func complete(_ receipt: UnsentPublication, owner: AccountRef) async throws {
    if fault == .complete { throw DraftError.changed }
    try await base.complete(receipt, owner: owner)
  }
}

@MainActor @Suite(.serialized) struct UnsentRecoveryTests {
  private func row(_ id: String, _ content: UnsentContent, scheduled: Bool = false) -> UnsentPost {
    UnsentPost(
      id: id, kind: scheduled ? .scheduled : .draft, content: content,
      executeAtSeconds: scheduled ? UnsentTestSystem.seconds : nil,
      state: scheduled ? .scheduled : nil,
      authorID: scheduled ? nil : "100001")
  }
  @Test func baselineObjectsAreExcludedAndUniqueNewMatchIsAdoptedWithoutReplay() async throws {
    let content = UnsentContent.text("SYNTHETIC new body")
    let system = try await UnsentTestSystem.make(
      .timeout, rows: [.draft: [row("SYNTHETIC-existing", content)]])
    defer { system.close() }
    let coordinator = system.coordinator()
    let draft = try await system.draft()
    // The model passes the list it already shows as the create's baseline.
    let unknown = try await coordinator.perform(
      draft, operation: .createDraft, content: content,
      baseline: [row("SYNTHETIC-existing", content)], owner: system.owner)
    #expect(unknown.receipt?.baselineIDs == ["SYNTHETIC-existing"])
    await system.transport.setFault(.none)
    let recovered = try await system.coordinator().restore(owner: system.owner)
    #expect(
      recovered.first?.outcome == .confirmed
        && recovered.first?.receipt?.remoteID == "SYNTHETIC-created")
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func multipleNewMatchesRequireAnExplicitCandidateAndRejectInvalidSelection() async throws {
    let system = try await UnsentTestSystem.make(.timeout)
    defer { system.close() }
    let coordinator = system.coordinator()
    let content = UnsentContent.text("SYNTHETIC new body")
    let unknown = try await coordinator.perform(
      try await system.draft(), operation: .createDraft, content: content, baseline: [],
      owner: system.owner)
    await system.transport.setFault(.none)
    let first = row("SYNTHETIC-one", content)
    let second = row("SYNTHETIC-two", content)
    await system.transport.replace(.draft, [first, second])
    let choices = try await coordinator.reconcile(unknown.draft, owner: system.owner)
    #expect(choices.outcome == .candidates([first, second]) && choices.receipt?.remoteID == nil)
    await #expect(throws: UnsentError.changed) {
      try await coordinator.reconcile(
        choices.draft, owner: system.owner, choosing: "SYNTHETIC-other")
    }
    let chosen = try await coordinator.reconcile(
      choices.draft, owner: system.owner, choosing: second.id)
    #expect(chosen.outcome == .confirmed && chosen.receipt?.remoteID == second.id)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func noMatchRequiresFreshReadAndExplicitCheckedAcknowledgementWithoutSending() async throws
  {
    let system = try await UnsentTestSystem.make(.timeout)
    defer { system.close() }
    let coordinator = system.coordinator()
    let unknown = try await coordinator.perform(
      try await system.draft(), operation: .createDraft, content: .text("SYNTHETIC new body"),
      owner: system.owner)
    await #expect(throws: UnsentError.locked) {
      try await coordinator.acknowledgeNoCreation(unknown.draft, owner: system.owner, checked: true)
    }
    await system.transport.replace(.draft, [])
    await system.transport.setFault(.none)
    let missing = try await coordinator.reconcile(unknown.draft, owner: system.owner)
    #expect(missing.outcome == .noMatch && missing.draft.unsent?.locksSending == true)
    await #expect(throws: UnsentError.locked) {
      try await coordinator.acknowledgeNoCreation(
        missing.draft, owner: system.owner, checked: false)
    }
    let unlocked = try await coordinator.acknowledgeNoCreation(
      missing.draft, owner: system.owner, checked: true)
    #expect(unlocked.unsent?.phase == .ready && unlocked.text == unknown.draft.text)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test(arguments: [
    "media_ids", "thread_tweets", "content_disclosure_options", "in_reply_to_status_id",
  ])
  func sameIDAndTextCannotHideDifferentReturnedIntent(_ field: String) async throws {
    let system = try await UnsentTestSystem.make(.timeout)
    defer { system.close() }
    let draft = try await system.draft()
    var content = UnsentContent.text(draft.text, madeWithAI: true, thread: ["SYNTHETIC child"])
    content.fields["media_ids"] = .array([.string("SYNTHETIC-media")])
    let coordinator = system.coordinator()
    let unknown = try await coordinator.perform(
      draft, operation: .createDraft, content: content, owner: system.owner)
    var changed = content
    switch field {
    case "media_ids": changed.fields[field] = .array([.string("SYNTHETIC-other")])
    case "thread_tweets": changed.fields[field] = .array([])
    case "content_disclosure_options": changed.fields[field] = nil
    default: changed.fields[field] = .string("SYNTHETIC-reply")
    }
    await system.transport.setFault(.none)
    await system.transport.replace(.draft, [row("SYNTHETIC-created", changed)])
    let result = try await coordinator.reconcile(unknown.draft, owner: system.owner)
    #expect(result.outcome == .noMatch && result.draft.unsent?.locksSending == true)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func missingBaselineCannotAdoptAnArbitraryExistingObject() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let draft = try await system.draft()
    let content = UnsentContent.text(draft.text)
    var receipt = UnsentPublication(
      owner: system.owner, draftID: draft.id, operation: .createDraft, content: content,
      baselineIDs: nil)
    receipt.phase = .unknown
    receipt.dispatched = true
    let claimed = try await system.journal.begin(receipt, draft: draft, owner: system.owner)
    await system.transport.replace(.draft, [row("SYNTHETIC-arbitrary", content)])
    let result = try await system.coordinator().reconcile(claimed, owner: system.owner)
    #expect(result.outcome == .noMatch && result.receipt?.remoteID == nil)
    #expect(await system.transport.counts().writes == 0)
  }
  @Test func elapsedScheduleAbsenceKeepsLockUntilProfileCheckedAcknowledgement() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let draft = try await system.draft()
    var receipt = UnsentPublication(
      owner: system.owner, draftID: draft.id, operation: .createScheduled(1_799_999_999),
      content: .text(draft.text), baselineIDs: [])
    receipt.phase = .unknown
    receipt.dispatched = true
    let claimed = try await system.journal.begin(receipt, draft: draft, owner: system.owner)
    let coordinator = system.coordinator()
    let result = try await coordinator.reconcile(claimed, owner: system.owner)
    #expect(
      result.outcome == .scheduledMayHavePublished && result.draft.unsent?.locksSending == true)
    _ = try await coordinator.acknowledgeNoCreation(
      result.draft, owner: system.owner, checked: true)
    #expect(await system.transport.counts().writes == 0)
  }
  @Test func failedClaimIsZeroWriteAndAcknowledgementStorageFailureStaysDispatched() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let boundary = UnsentFaultJournal(system.journal, .begin)
    let coordinator = system.coordinator(journal: boundary)
    let draft = try await system.draft()
    let failed = try await coordinator.perform(
      draft, operation: .createDraft, content: .text(draft.text), owner: system.owner)
    #expect(!failed.dispatched && failed.receipt == nil)
    #expect(await system.transport.counts().writes == 0)
    await boundary.set(.acknowledgement)
    let unknown = try await coordinator.perform(
      draft, operation: .createDraft, content: .text(draft.text), baseline: [],
      owner: system.owner)
    #expect(
      unknown.outcome == .unknown && unknown.dispatched
        && unknown.draft.unsent?.locksSending == true)
    #expect(await system.transport.counts().writes == 1)
    await boundary.set(.none)
    let adopted = try await coordinator.reconcile(unknown.draft, owner: system.owner)
    #expect(adopted.outcome == .confirmed)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test(arguments: [UnsentFaultJournal.Fault.cleanup, .complete])
  func confirmedLocalCleanupFailureRecoversWithoutAnotherWrite(_ fault: UnsentFaultJournal.Fault)
    async throws
  {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let boundary = UnsentFaultJournal(system.journal, fault)
    let coordinator = system.coordinator(journal: boundary)
    let draft = try await system.draft()
    let pending = try await coordinator.perform(
      draft, operation: .createDraft, content: .text(draft.text), owner: system.owner)
    #expect(pending.outcome == .localCleanupPending && pending.receipt?.phase == .confirmed)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.count == 1)
    await boundary.set(.none)
    let result = try await coordinator.reconcile(pending.draft, owner: system.owner)
    #expect(result.outcome == .confirmed)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.isEmpty)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test func fileRemovalFollowedByLedgerFailureIsResumableAndSharedFilesStayPresent() async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    try FileManager.default.createDirectory(at: system.root, withIntermediateDirectories: true)
    let source = system.root.appendingPathComponent("synthetic.png")
    try Data("SYNTHETIC pixels".utf8).write(to: source)
    let files = AttachmentStore(root: system.root)
    let exclusive = try files.importFile(
      from: source, owner: system.owner.id, contentType: "image/png")
    let shared = try files.importFile(
      from: source, owner: system.owner.id, contentType: "image/png")
    let exclusiveURL = try files.url(for: exclusive, owner: system.owner.id)
    let sharedURL = try files.url(for: shared, owner: system.owner.id)
    let draft = try await system.drafts.save(
      Draft(
        owner: system.owner.id, target: .newPost, text: "SYNTHETIC files",
        attachments: [exclusive, shared]), owner: system.owner)
    _ = try await system.drafts.save(
      Draft(
        owner: system.owner.id, target: .newPost, text: "SYNTHETIC preserved", attachments: [shared]
      ), owner: system.owner)
    let boundary = UnsentFaultJournal(system.journal, .cleanupProgress)
    let coordinator = UnsentCoordinator(
      service: system.live, drafts: system.drafts, journal: boundary, attachments: files,
      now: { UnsentTestSystem.now })
    let result = try await coordinator.perform(
      draft, operation: .createDraft, content: .text(draft.text), owner: system.owner)
    #expect(result.outcome == .localCleanupPending)
    #expect(
      !FileManager.default.fileExists(atPath: exclusiveURL.path())
        && FileManager.default.fileExists(atPath: sharedURL.path()))
    await boundary.set(.none)
    let resumed = try await coordinator.reconcile(result.draft, owner: system.owner)
    #expect(
      resumed.outcome == .confirmed && FileManager.default.fileExists(atPath: sharedURL.path()))
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.count == 1)
    #expect(await system.transport.counts().writes == 1)
  }
  @Test(arguments: ["", String(repeating: "a", count: 281)])
  func preparationRejectsEmptyOrOverlengthContentBeforeAnyUpload(_ text: String) async throws {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let draft = try await system.draft(text)
    let publisher = try system.publisher()
    await #expect(throws: (any Error).self) {
      try await publisher.prepareForUnsent(draft, scheduled: false, owner: system.owner)
    }
    #expect(await system.transport.requests.isEmpty)
    #expect(try await system.drafts.drafts(owner: system.owner).drafts.first == draft)
  }
  @Test func directServiceRejectsInvalidTimeUnknownFieldsAndWrongOwnerBeforeTransport() async throws
  {
    let system = try await UnsentTestSystem.make()
    defer { system.close() }
    let bad = UnsentContent(fields: ["status": .string("SYNTHETIC"), "future": .bool(true)])
    for operation in [
      UnsentOperation.createDraft, .createScheduled(1_799_999_999), .createScheduled(1_800_000_000),
    ] {
      await #expect(throws: (any Error).self) {
        try await system.live.write(
          operation, content: operation == .createDraft ? bad : .text("SYNTHETIC"), expected: [],
          owner: system.owner, beforeSend: {}, onDispatched: {})
      }
    }
    let stale = AccountRef(
      id: system.owner.id, sessionGeneration: system.owner.sessionGeneration + 1)
    await #expect(throws: (any Error).self) { try await system.live.list(.draft, owner: stale) }
    #expect(await system.transport.counts().writes == 0)
  }
}

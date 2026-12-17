import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import Testing

@testable import RoostUI

private actor StubUploadCommands: MediaUploadCommands {
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  { throw PublishingError.unavailable }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)?
  ) async throws { throw PublishingError.unavailable }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  { throw PublishingError.unavailable }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    throw PublishingError.unavailable
  }
}

private actor StubPublisher: PostCreating, ThreadPostVerifying {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity { throw PublishingError.unavailable }
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw PublishingError.unavailable
  }
}

private actor ToggleFailThreadStore: ThreadDraftStoring {
  let inner: ThreadDraftStore
  var failSave = false
  init(inner: ThreadDraftStore) { self.inner = inner }
  func setFailSave(_ value: Bool) { failSave = value }
  func read(_ id: UUID, owner: AccountRef) async throws -> ThreadDraft {
    try await inner.read(id, owner: owner)
  }
  func save(_ draft: ThreadDraft, owner: AccountRef) async throws -> ThreadDraft {
    if failSave { throw DraftError.changed }
    return try await inner.save(draft, owner: owner)
  }
  func save(
    _ draft: ThreadDraft, owner: AccountRef, cleaningWith attachments: any AttachmentStoring
  ) async throws -> ThreadDraft {
    if failSave { throw DraftError.changed }
    return try await inner.save(draft, owner: owner, cleaningWith: attachments)
  }
  func delete(_ draft: ThreadDraft, owner: AccountRef) async throws -> [DraftAttachment] {
    try await inner.delete(draft, owner: owner)
  }
}

@Suite struct ComposerVisibilityTests {
  @Test func pollRequirementPrioritizesNeedsTextOverEmptyChoiceAndClearsWhenComplete() {
    let emptyPoll = DraftPoll(
      choices: [.init(label: ""), .init(label: "")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "", poll: emptyPoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "  \n ", poll: emptyPoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: emptyPoll) == .emptyChoice)

    let partialPoll = DraftPoll(
      choices: [.init(label: "Yes"), .init(label: "   ")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: partialPoll) == .emptyChoice)

    let completePoll = DraftPoll(
      choices: [.init(label: "Yes"), .init(label: "No")], durationMinutes: 60)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: completePoll) == nil)
    #expect(ComposerPollRequirement.primary(text: "", poll: completePoll) == .needsText)

    let imagePoll = DraftPoll(
      choices: [.init(label: ""), .init(label: "")], durationMinutes: 60, imageIntent: true)
    #expect(ComposerPollRequirement.primary(text: "", poll: imagePoll) == .needsText)
    #expect(ComposerPollRequirement.primary(text: "Question", poll: imagePoll) == nil)
  }

  @Test func threadPostAddFocusTargetRespectsEditModeAndEditableState() {
    let p1 = UUID()
    let p2 = UUID()
    let p3 = UUID()
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, isEditingParts: false, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 1) == p3)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, isEditingParts: true, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, isEditingParts: false, canEdit: false, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, isEditingParts: false, canEdit: true, locksEditing: true,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: nil, isEditingParts: false, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: UUID(), isEditingParts: false, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
  }

  @Test func threadFooterRevealPrioritizesEditorWhenViewportIsTight() {
    let editor = ThreadComposerVerticalSpan(minY: 100, maxY: 220)
    let fittingFooter = ThreadComposerVerticalSpan(minY: 310, maxY: 340)
    let overflowFooter = ThreadComposerVerticalSpan(minY: 360, maxY: 410)
    #expect(
      ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: editor, footerSpan: fittingFooter, visibleRange: 0...300))
    #expect(
      !ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: editor, footerSpan: overflowFooter, visibleRange: 0...300))
    #expect(
      !ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: nil, footerSpan: nil, visibleRange: 0...300))
    #expect(
      !ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: ThreadComposerVerticalSpan(minY: 0, maxY: 250),
        footerSpan: nil, visibleRange: 0...300))
    #expect(
      ThreadComposerScrollPolicy.canRevealFooterWithEditor(
        editorSpan: ThreadComposerVerticalSpan(minY: 0, maxY: 120),
        footerSpan: nil, visibleRange: 0...300))
  }

  @Test @MainActor func threadModelAddReturnsNewIDAndNilOnConflictOrLimit() async throws {
    let owner = AccountRef(id: AccountID(userID: "thread-add-test"), sessionGeneration: 1)
    let database = try await PersistenceActor.open(inMemory: true)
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
    let rawThreads = ThreadDraftStore(persistence: database)
    let store = ToggleFailThreadStore(inner: rawThreads)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let attachments = AttachmentStore(root: root)
    let publisher = StubPublisher()
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: StubUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: publisher,
      category: { _, _ in "tweet_image" }, threadDrafts: rawThreads,
      threadMediaPolicy: .ordinary)
    let coordinator = ThreadPublishCoordinator(
      threads: rawThreads, drafts: drafts, publishing: publishing, verifier: publisher,
      mediaPolicy: .ordinary)
    let initial = (0..<(ThreadDraft.maximumItems - 1)).map {
      Draft(owner: owner.id, target: .newPost, text: "Part \($0)")
    }
    let model = ThreadComposerModel(
      owner: owner, group: ThreadDraft(owner: owner.id, items: initial),
      threads: store, drafts: drafts, attachments: attachments,
      coordinator: coordinator, publishingAvailable: true)
    await model.reload()

    // Conflict returns nil and rolls back the optimistic item.
    await store.setFailSave(true)
    #expect(await model.add() == nil)
    #expect(model.conflict)
    #expect(model.group.items.count == ThreadDraft.maximumItems - 1)

    // Success returns the newly appended item's ID.
    await store.setFailSave(false)
    let addedID = await model.add()
    #expect(addedID != nil)
    #expect(model.group.items.last?.id == addedID)
    #expect(model.group.items.count == ThreadDraft.maximumItems)

    // At maximumItems, add() returns nil without mutating the group.
    #expect(await model.add() == nil)
    #expect(model.group.items.count == ThreadDraft.maximumItems)
  }
}

import CoreGraphics
import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import SwiftUI
import Testing
import UIKit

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

@MainActor @Observable private final class FrameCaptureBox {
  var frames: [String: [CGRect]] = [:]
}

@Suite(.serialized) struct ComposerVisibilityTests {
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

    // In a tight keyboard viewport (~380 pt), the "Add part" row must scroll above 0.85 so the
    // 30 pt empty-part footer + section spacing clears the bottom tools; at AX sizes it climbs higher.
    let regularFooter = ThreadComposerVerticalSpan(minY: 540, maxY: 570)
    let largeFooter = ThreadComposerVerticalSpan(minY: 540, maxY: 620)
    let regularAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: regularFooter, visibleRange: 170...550)
    let largeAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: largeFooter, visibleRange: 170...550)
    #expect(regularAnchor < 0.85)
    #expect(largeAnchor < regularAnchor)
    #expect(largeAnchor >= 0.0)
    #expect(
      ThreadComposerScrollPolicy.needsFooterReveal(
        footerSpan: regularFooter, visibleRange: 170...550))
    #expect(
      !ThreadComposerScrollPolicy.needsFooterReveal(
        footerSpan: ThreadComposerVerticalSpan(minY: 514, maxY: 544), visibleRange: 170...550))
    #expect(ThreadComposerScrollPolicy.needsFooterReveal(footerSpan: nil, visibleRange: 170...550))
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

  @Test(.timeLimit(.minutes(1))) @MainActor
  func pollAddChoiceStaysAboveBottomToolsInKeyboardViewport() async throws {
    let owner = AccountRef(id: AccountID(userID: "poll-vis-test"), sessionGeneration: 1)
    let database = try await PersistenceActor.open(inMemory: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let drafts = DraftStore(persistence: database)
    let attachments = AttachmentStore(root: root)
    let model = ComposerModel(owner: owner, drafts: drafts, attachments: attachments)
    model.text = "投票测试"
    model.addPoll()

    let box = FrameCaptureBox()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let view = ComposerView(model: model)
      .frame(width: 440, height: 540)
      .fixedSize()
      .environment(\.locale, Locale(identifier: "zh-Hans"))
      .environment(\.dynamicTypeSize, .large)
      .onPreferenceChange(ComposerRenderedFramesKey.self) { next in
        box.frames = next
      }
    let host = UIHostingController(rootView: view)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      box.frames["composer-add-poll-choice"]?.first != nil
        && box.frames["composer-insert-tools"]?.first != nil
        && box.frames["composer-poll-empty-choice"]?.first != nil
    }
    let hint = try #require(box.frames["composer-poll-empty-choice"]?.first)
    let add = try #require(box.frames["composer-add-poll-choice"]?.first)
    let tools = try #require(box.frames["composer-insert-tools"]?.first)
    #expect(hint.maxY <= tools.minY + 0.5)
    #expect(add.maxY <= tools.minY + 0.5)
  }

  @Test func threadFooterRevealAnchorHandlesTightKeyboardTallEditAndAccessibilitySizes() {
    let keyboardViewport = 170.0...550.0
    let editViewport = 120.0...870.0
    let regularFooter = ThreadComposerVerticalSpan(minY: 540, maxY: 570)
    let largeFooter = ThreadComposerVerticalSpan(minY: 540, maxY: 620)

    let kbAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: regularFooter, visibleRange: keyboardViewport)
    let axAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: largeFooter, visibleRange: keyboardViewport)
    let editAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: regularFooter, visibleRange: editViewport)
    let tinyAnchor = ThreadComposerScrollPolicy.footerRevealAnchorY(
      footerSpan: largeFooter, visibleRange: 0...40)

    #expect(kbAnchor < 0.85 && kbAnchor > 0.5)
    #expect(axAnchor < kbAnchor && axAnchor >= 0.0)
    #expect(editAnchor == 0.85)
    #expect(tinyAnchor == 0.0)
    #expect(
      ThreadComposerScrollPolicy.footerRevealAnchorY(footerSpan: nil, visibleRange: 0...0) == 0.85)
  }
}

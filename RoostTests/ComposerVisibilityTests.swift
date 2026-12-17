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

@MainActor @Observable private final class ThreadEditModeHostState {
  var editMode: EditMode = .inactive
}

@MainActor private struct ThreadEditModeHostView: View {
  @Bindable var state: ThreadEditModeHostState
  let model: ThreadComposerModel
  let onFrames: ([String: [CGRect]]) -> Void

  var body: some View {
    ThreadComposerView(model: model, editMode: $state.editMode)
      .frame(width: 440, height: 800)
      .fixedSize()
      .environment(\.locale, Locale(identifier: "zh-Hans"))
      .onPreferenceChange(ComposerRenderedFramesKey.self, perform: onFrames)
  }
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
    #expect(
      ThreadComposerScrollPolicy.resumedPartID(
        previousFocusedID: p3, itemIDs: [p1, p2, p3], confirmedCount: 0, canEdit: true,
        isEditingParts: false) == p3)
    #expect(
      ThreadComposerScrollPolicy.resumedPartID(
        previousFocusedID: p3, itemIDs: [p1, p2, p3], confirmedCount: 0, canEdit: true,
        isEditingParts: true) == nil)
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

  @MainActor private func findFirstResponder(in view: UIView) -> UIView? {
    if view.isFirstResponder { return view }
    for subview in view.subviews {
      if let found = findFirstResponder(in: subview) { return found }
    }
    return nil
  }

  @MainActor private func findTextViews(in view: UIView) -> [UITextView] {
    var result: [UITextView] = []
    if let tv = view as? UITextView { result.append(tv) }
    for subview in view.subviews {
      result.append(contentsOf: findTextViews(in: subview))
    }
    return result
  }

  @MainActor private func findCollectionView(in view: UIView) -> UICollectionView? {
    if let cv = view as? UICollectionView { return cv }
    for subview in view.subviews {
      if let found = findCollectionView(in: subview) { return found }
    }
    return nil
  }

  @Test(.timeLimit(.minutes(1))) @MainActor
  func threadEnteringEditModeResignsFocusPreventsRefocusAndRestoresEditingOnExit() async throws {
    let owner = AccountRef(id: AccountID(userID: "thread-edit-focus-test"), sessionGeneration: 1)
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
    let p1 = Draft(owner: owner.id, target: .newPost, text: "第一条正文")
    let p2 = Draft(owner: owner.id, target: .newPost, text: "第二条正文")
    let p3 = Draft(owner: owner.id, target: .newPost, text: "")
    let model = ThreadComposerModel(
      owner: owner, group: ThreadDraft(owner: owner.id, items: [p1, p2, p3]),
      threads: rawThreads, drafts: drafts, attachments: attachments,
      coordinator: coordinator, publishingAvailable: true)

    let box = FrameCaptureBox()
    let editState = ThreadEditModeHostState()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ThreadEditModeHostView(state: editState, model: model) { box.frames = $0 }
    )
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame {
      findTextViews(in: window).count >= 3 && findCollectionView(in: window) != nil
    }
    let collectionView = try #require(findCollectionView(in: window))
    let targetField = try #require(findTextViews(in: window).last)
    #expect(targetField.becomeFirstResponder())
    try await waitForNativeFrame { findFirstResponder(in: window) === targetField }

    // Enter edit/reorder mode: existing focus must resign immediately and keyboard dismiss.
    editState.editMode = .active
    try await waitForNativeFrame { collectionView.isEditing }
    try await Task.sleep(for: .milliseconds(80))
    for _ in 0..<5 { try await nextNativeFrame() }

    #expect(findFirstResponder(in: window) == nil)
    #expect(!targetField.isFirstResponder)

    // Reordering must not dismiss an unrelated editor elsewhere in the app.
    let otherEditor = UITextView(frame: CGRect(x: 0, y: 0, width: 160, height: 60))
    window.addSubview(otherEditor)
    #expect(otherEditor.becomeFirstResponder())
    for _ in 0..<3 { try await nextNativeFrame() }
    #expect(otherEditor.isFirstResponder)
    otherEditor.resignFirstResponder()
    otherEditor.removeFromSuperview()

    // Editors must reject focus while in edit/reorder mode (including after adding part 4 and
    // scrolling part 3 off-screen so part 4 and the empty-part footer come into view).
    _ = targetField.becomeFirstResponder()
    for _ in 0..<3 { try await nextNativeFrame() }
    #expect(findFirstResponder(in: window) == nil)
    let p4 = try #require(await model.add())
    #expect(model.group.items.last?.id == p4)
    for _ in 0..<5 { try await nextNativeFrame() }
    try await waitForNativeFrame {
      collectionView.layoutIfNeeded()
      let bottomOffsetY = max(
        -collectionView.adjustedContentInset.top,
        collectionView.contentSize.height - collectionView.bounds.height
          + collectionView.adjustedContentInset.bottom)
      if abs(collectionView.contentOffset.y - bottomOffsetY) > 1.0 {
        collectionView.setContentOffset(CGPoint(x: 0, y: bottomOffsetY), animated: false)
        return false
      }
      return box.frames["thread-text-" + p4.uuidString]?.first != nil
        && box.frames["thread-empty-part"]?.first != nil
    }
    for _ in 0..<5 { try await nextNativeFrame() }
    collectionView.layoutIfNeeded()
    let settledBottomY = max(
      -collectionView.adjustedContentInset.top,
      collectionView.contentSize.height - collectionView.bounds.height
        + collectionView.adjustedContentInset.bottom)
    if abs(collectionView.contentOffset.y - settledBottomY) > 1.0 {
      collectionView.setContentOffset(CGPoint(x: 0, y: settledBottomY), animated: false)
      for _ in 0..<3 { try await nextNativeFrame() }
    }
    let p4Frame = try #require(box.frames["thread-text-" + p4.uuidString]?.first)
    let footerFrame = try #require(box.frames["thread-empty-part"]?.first)
    let toolsFrame = try #require(box.frames["thread-tools"]?.first)
    #expect(p4Frame.maxY <= toolsFrame.minY + 1.0)
    #expect(footerFrame.maxY <= toolsFrame.minY + 1.0)
    #expect(findFirstResponder(in: window) == nil)

    // Exit edit/reorder mode: editors become editable and focusable again.
    editState.editMode = .inactive
    try await waitForNativeFrame { !collectionView.isEditing }
    try await Task.sleep(for: .milliseconds(80))
    for _ in 0..<5 { try await nextNativeFrame() }

    let editableField = try #require(findTextViews(in: window).last)
    #expect(editableField.isEditable)
    #expect(editableField.becomeFirstResponder())
    try await waitForNativeFrame { findFirstResponder(in: window) === editableField }
  }
}

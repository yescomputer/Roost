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

@MainActor private struct ThreadHostView: View {
  let model: ThreadComposerModel
  let onFrames: ([String: [CGRect]]) -> Void

  var body: some View {
    ThreadComposerView(model: model)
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

  @Test @MainActor func markedTextBlocksPostingDelayAndScheduling() async throws {
    let owner = AccountRef(id: AccountID(userID: "composing"), sessionGeneration: 1)
    let drafts = DraftStore(persistence: try await PersistenceActor.open(inMemory: true))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let files = AttachmentStore(root: root)
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: files,
      uploader: MediaUploader(
        commands: StubUploadCommands(), policy: try ProcessingWaitPolicy(), scratch: root),
      publisher: StubPublisher(), category: { _, _ in "tweet_image" })
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: files, publishing: publishing)
    model.text = "pin"
    #expect(model.canPost)
    model.hasMarkedText = true
    #expect(!model.canPost)
    #expect(!model.displayCanPost)
    model.requestPost(after: .five) { Issue.record("Submitted marked text") }
    #expect(!model.sendDelay.locksEditing)
    #expect(await model.post() == false)
    model.setScheduling(true)
    #expect(!model.canSchedule())
    model.text = "拼"
    model.hasMarkedText = false
    #expect(model.canSchedule())
    model.setScheduling(false)
    #expect(model.canPost)
    #expect(!model.sendDelay.locksEditing)
    #expect(await publishing.tasks(owner: owner).isEmpty)
  }

  @Test func threadPostAddFocusTargetRespectsEditableState() {
    let p1 = UUID()
    let p2 = UUID()
    let p3 = UUID()
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 1) == p3)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, canEdit: false, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: p3, canEdit: true, locksEditing: true,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: nil, canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.postAddFocusID(
        addedID: UUID(), canEdit: true, locksEditing: false,
        itemIDs: [p1, p2, p3], confirmedCount: 0) == nil)
    #expect(
      ThreadComposerScrollPolicy.resumedPartID(
        previousFocusedID: p3, itemIDs: [p1, p2, p3], confirmedCount: 0, canEdit: true)
        == p3)
    #expect(
      ThreadComposerScrollPolicy.resumedPartID(
        previousFocusedID: p3, itemIDs: [p1, p2, p3], confirmedCount: 1, canEdit: false)
        == nil)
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

    #expect(model.canPublish)
    model.setComposing(true, part: initial[1].id)
    #expect(!model.canPublish)
    model.requestStart(after: .five)
    #expect(!model.sendDelay.locksEditing)
    model.setComposing(false, part: initial[1].id)
    #expect(model.canPublish)
    #expect(!model.sendDelay.locksEditing)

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

  /// A continued post opens with the keyboard in its empty part. A part changed in its details
  /// editor shows that text in the list, and the next key adds to it instead of writing the
  /// list editor's old text over it.
  @Test(.timeLimit(.minutes(1))) @MainActor
  func aContinuedThreadFocusesItsEmptyPartAndKeepsTextChangedOutside() async throws {
    let owner = AccountRef(id: AccountID(userID: "thread-text-test"), sessionGeneration: 1)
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
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let attachments = AttachmentStore(root: root)
    let publisher = StubPublisher()
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: StubUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: publisher,
      category: { _, _ in "tweet_image" }, threadDrafts: threads, threadMediaPolicy: .ordinary)
    let parts = ["First part", ""].map { Draft(owner: owner.id, target: .newPost, text: $0) }
    let model = ThreadComposerModel(
      owner: owner, group: ThreadDraft(owner: owner.id, items: parts), threads: threads,
      drafts: drafts, attachments: attachments,
      coordinator: ThreadPublishCoordinator(
        threads: threads, drafts: drafts, publishing: publishing, verifier: publisher,
        mediaPolicy: .ordinary), publishingAvailable: true)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(
      rootView: ThreadHostView(model: model, onFrames: { _ in }))
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func editor(_ id: UUID, in view: UIView? = nil) -> UITextView? {
      let view = view ?? window
      if let text = view as? UITextView, text.accessibilityIdentifier == "thread-text-\(id)" {
        return text
      }
      return view.subviews.lazy.compactMap { editor(id, in: $0) }.first
    }

    try await waitForNativeFrame { editor(parts[1].id)?.isFirstResponder == true }
    let first = try #require(editor(parts[0].id))
    #expect(first.text == "First part")

    model[partText: parts[0].id] = "Rewritten in the details editor"
    try await waitForNativeFrame { first.text == "Rewritten in the details editor" }
    #expect(first.becomeFirstResponder())
    first.insertText("!")
    try await waitForNativeFrame {
      model.text(for: parts[0].id) == "Rewritten in the details editor!"
    }
    #expect(first.text == "Rewritten in the details editor!")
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

  /// The tools keep their place as the text nears the limit: the count's number appearing
  /// (within 20 of the limit) must not fold the regular tools into the "+" menu on a narrow
  /// phone (375 pt), nor unfold them.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [375.0, 402.0, 440.0], ["en", "zh-Hans"]) @MainActor
  func toolsKeepTheirLayoutWhenTheCountShowsItsNumber(width: Double, language: String)
    async throws
  {
    let owner = AccountRef(id: AccountID(userID: "tools-width-test"), sessionGeneration: 1)
    let database = try await PersistenceActor.open(inMemory: true)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let drafts = DraftStore(persistence: database)
    let attachments = AttachmentStore(root: root)
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: StubUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: StubPublisher(),
      category: { _, _ in "tweet_image" }, threadDrafts: ThreadDraftStore(persistence: database),
      threadMediaPolicy: .ordinary)
    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: publishing)
    model.text = String(repeating: "a", count: 100)

    let box = FrameCaptureBox()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ComposerView(model: model)
        .frame(width: width, height: 700)
        .fixedSize()
        .environment(\.locale, Locale(identifier: language))
        .environment(\.dynamicTypeSize, .large)
        .onPreferenceChange(ComposerRenderedFramesKey.self) { box.frames = $0 })
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame { box.frames["composer-insert-tools"]?.first != nil }
    for _ in 0..<6 { try await nextNativeFrame() }
    // Measured on iOS 27: none of these widths folds the tools, with or without the number.
    let folded = box.frames["composer-add-menu"]?.first != nil

    // 270 of 280: the count now shows "10" beside its ring.
    model.text = String(repeating: "a", count: 270)
    for _ in 0..<12 { try await nextNativeFrame() }
    #expect((box.frames["composer-add-menu"]?.first != nil) == folded)
    model.text = String(repeating: "a", count: 300)
    for _ in 0..<12 { try await nextNativeFrame() }
    #expect((box.frames["composer-add-menu"]?.first != nil) == folded)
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

  @Test(.timeLimit(.minutes(1))) @MainActor
  func threadAddingAPartFocusesItAboveToolsAndMenuMovesParts() async throws {
    let owner = AccountRef(id: AccountID(userID: "thread-add-focus-test"), sessionGeneration: 1)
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
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: ThreadHostView(model: model) { box.frames = $0 })
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    // Every part writes in the post editor's own text view, and none takes the keyboard on
    // its own when the thread opens.
    try await waitForNativeFrame { findTextViews(in: window).count >= 3 }
    #expect(findFirstResponder(in: window) == nil)
    let targetField = try #require(findTextViews(in: window).last)
    #expect(targetField.accessibilityIdentifier == "thread-text-" + p3.id.uuidString)
    #expect(targetField.becomeFirstResponder())
    try await waitForNativeFrame { findFirstResponder(in: window) === targetField }

    // "Add to thread…" adds part 4 and moves the keyboard into it; its editor and the empty-part
    // footer stay above the bottom tools.
    let added = try #require(await model.add())
    #expect(model.group.items.last?.id == added)
    // The keyboard moves into the new part, then the list settles above the tools.
    try await waitForNativeFrame(timeout: .seconds(10)) {
      guard let editor = box.frames["thread-text-" + added.uuidString]?.first,
        let footer = box.frames["thread-empty-part"]?.first,
        let tools = box.frames["thread-tools"]?.first
      else { return false }
      return editor.maxY <= tools.minY + 1 && footer.maxY <= tools.minY + 1
    }

    // The part menu's Move up and Move down use the model's move.
    await model.move(IndexSet(integer: 1), to: 0)
    #expect(model.group.items.map(\.id).prefix(2) == [p2.id, p1.id])
    await model.move(IndexSet(integer: 0), to: 2)
    #expect(model.group.items.map(\.id).prefix(2) == [p1.id, p2.id])
  }

  @Test func limitDurationFormatsFromCompiledAppCatalog() {
    let nbsp = "\u{00A0}"
    let en = Locale(identifier: "en")
    let zh = Locale(identifier: "zh-Hans")
    for (seconds, expectedEn, expectedZh): (Int64, String, String) in [
      (140, "2\(nbsp)min 20\(nbsp)sec", "2\(nbsp)分 20\(nbsp)秒"),
      (1_200, "20\(nbsp)min", "20\(nbsp)分钟"),
      (600, "10\(nbsp)min", "10\(nbsp)分钟"),
      (3_900, "1\(nbsp)hr 5\(nbsp)min", "1\(nbsp)小时 5\(nbsp)分"),
      (59, "59\(nbsp)sec", "59\(nbsp)秒"),
    ] {
      #expect(
        String(localized: ComposeLimitFormat.duration(.seconds(seconds), locale: en)) == expectedEn)
      #expect(
        String(localized: ComposeLimitFormat.duration(.seconds(seconds), locale: zh)) == expectedZh)
    }
  }

  @Test func remainingCountAccessibilityResolvesFromCompiledAppCatalog() {
    let nbsp = "\u{00A0}"
    let en = Locale(identifier: "en")
    let zh = Locale(identifier: "zh-Hans")
    func text(_ resource: LocalizedStringResource?) -> String? {
      resource.map { String(localized: $0) }
    }

    let zhButton = ComposerRemainingCountAccessibility.resolve(
      remaining: 280, opensLimits: true, locale: zh)
    #expect(zhButton.isInteractive)
    #expect(text(zhButton.label) == "账号权益")
    #expect(text(zhButton.value) == "剩余 280\(nbsp)个字符")
    #expect(text(zhButton.hint) == "显示账号权益。")

    let zhOver = ComposerRemainingCountAccessibility.resolve(
      remaining: -5, opensLimits: true, locale: zh)
    #expect(text(zhOver.label) == "账号权益")
    #expect(text(zhOver.value) == "超出 5\(nbsp)个字符")
    #expect(text(zhOver.hint) == "显示账号权益。")

    let enOneLeft = ComposerRemainingCountAccessibility.resolve(
      remaining: 1, opensLimits: true, locale: en)
    #expect(text(enOneLeft.label) == "Account limits")
    #expect(text(enOneLeft.value) == "1\(nbsp)character left")
    #expect(text(enOneLeft.hint) == "Shows account limits.")

    let enCounting = ComposerRemainingCountAccessibility.resolve(
      remaining: nil, opensLimits: true, locale: en)
    #expect(text(enCounting.value) == "Counting characters")

    let zhReadOnly = ComposerRemainingCountAccessibility.resolve(
      remaining: 280, opensLimits: false, locale: zh)
    #expect(!zhReadOnly.isInteractive)
    #expect(text(zhReadOnly.label) == "剩余 280\(nbsp)个字符")
    #expect(zhReadOnly.value == nil && zhReadOnly.hint == nil)

    let enReadOnlyOver = ComposerRemainingCountAccessibility.resolve(
      remaining: -3, opensLimits: false, locale: en)
    #expect(!enReadOnlyOver.isInteractive)
    #expect(text(enReadOnlyOver.label) == "3\(nbsp)characters over")
    #expect(enReadOnlyOver.value == nil && enReadOnlyOver.hint == nil)
  }
}

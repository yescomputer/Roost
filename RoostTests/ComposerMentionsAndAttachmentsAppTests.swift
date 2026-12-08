import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostNetworking
import RoostPersistence
import RoostPlatform
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor StubMentionSuggesting: MentionSuggesting, TypeaheadSearching {
  func mentionSuggestions(prefix: String, owner: AccountRef) async throws -> [MentionCandidate] {
    guard prefix.lowercased().hasPrefix("a") || prefix.isEmpty else { return [] }
    return [
      MentionCandidate(
        id: UserIdentity(userID: "u-alice"), name: "Alice Reader", username: "alice"),
      MentionCandidate(id: UserIdentity(userID: "u-alex"), name: "Alex Writer", username: "alex"),
    ].compactMap { $0 }
  }

  func typeahead(context: TypeaheadContext, text: String, owner: AccountRef) async throws
    -> TypeaheadResults
  {
    switch context {
    case .mention:
      return TypeaheadResults(context: .mention, query: text, users: [], topics: [])
    case .hashtag:
      guard text.lowercased().contains("sw"), let topic = TypeaheadTopic(topic: "#Swift") else {
        return TypeaheadResults(context: .hashtag, query: text, users: [], topics: [])
      }
      return TypeaheadResults(context: .hashtag, query: text, users: [], topics: [topic])
    default:
      return TypeaheadResults(context: context, query: text, users: [], topics: [])
    }
  }
}

private actor MultiAttachmentUploadFlow: MediaUploadCommands, PostCreating {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  private var failAttempt: Int?
  private(set) var initializeCount = 0
  private(set) var publishedMediaIDs: [[String]] = []

  init(failAttempt: Int? = nil) {
    self.failAttempt = failAttempt
  }

  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    initializeCount += 1
    if failAttempt == initializeCount {
      failAttempt = nil
      throw URLError(.networkConnectionLost)
    }
    return "media-\(initializeCount)"
  }

  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)?
  ) async throws {
    progress?(100)
  }

  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    .succeeded
  }

  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    .succeeded
  }

  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    guard case .standard(_, _, let mediaIDs, _) = request else {
      throw PublishingError.unavailable
    }
    try await beforeSend()
    onDispatched()
    publishedMediaIDs.append(mediaIDs)
    return PostIdentity(postID: "published-multi-1")
  }
}

@MainActor @Observable private final class ComposerHarnessState {
  var dynamicType: DynamicTypeSize = .large
  var confirmedPost: PostIdentity?
  var renderedFrames: [String: [CGRect]] = [:]
}

private struct HostedComposerHarness: View {
  let model: ComposerModel
  let state: ComposerHarnessState
  var body: some View {
    ComposerView(
      model: model,
      onConfirmed: { _, post in state.confirmedPost = post }
    )
    .frame(width: 390, height: 460)
    .environment(\.dynamicTypeSize, state.dynamicType)
    .onPreferenceChange(ComposerRenderedFramesKey.self) { state.renderedFrames = $0 }
  }
}

@MainActor @Observable private final class ReplacementEditorState {
  var text: String
  var selection: TextOffsets
  var isComposing = false
  var replacement: ComposerEditorReplacement?
  init(text: String, selection: TextOffsets) {
    self.text = text
    self.selection = selection
  }
}

private struct HostedReplacementEditor: View {
  let state: ReplacementEditorState
  var body: some View {
    @Bindable var bindable = state
    ComposerTextEditor(
      text: $bindable.text, selection: $bindable.selection, isComposing: $bindable.isComposing,
      replacement: state.replacement, maximumHeight: 200
    )
    .frame(width: 340)
  }
}

@Suite(.serialized) @MainActor struct ComposerMentionsAndAttachmentsAppTests {
  private let owner = AccountRef(id: AccountID(userID: "composer-user"), sessionGeneration: 1)

  private func findTextView(in view: UIView) -> UITextView? {
    if let tv = view as? UITextView { return tv }
    return view.subviews.lazy.compactMap(findTextView).first
  }

  private func waitStage(
    _ label: @autoclosure () -> String, timeout: Duration = .seconds(5),
    _ condition: @escaping @MainActor () -> Bool
  ) async throws {
    do {
      try await waitForNativeFrame(timeout: timeout, condition)
    } catch {
      Issue.record("Timed out at stage: \(label())")
      throw error
    }
  }

  private func writePNG(to url: URL) throws {
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16))
    let data = renderer.pngData { context in
      UIColor.systemBlue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    }
    try data.write(to: url)
  }

  private func makeAccountDatabase() async throws -> PersistenceActor {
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
    return database
  }

  @Test(.timeLimit(.minutes(1)))
  func
    mentionPopoverAnchorsNearMidBodyCaretRestoresInsertionPointPreservesIMEAndAccessibilityFallback()
    async throws
  {
    let database = try await makeAccountDatabase()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let mentionsSource = StubMentionSuggesting()
    let prefix = "Line 1 intro\nLine 2 context\nLine 3 middle @al"
    let suffix = "\nLine 4 trailing\nLine 5 more\nLine 6 end\nLine 7 extra\nLine 8 finish"
    let initialText = prefix + suffix
    let draft = Draft(owner: owner.id, target: .newPost, text: initialText)
    let model = ComposerModel(
      owner: owner, draft: draft, drafts: DraftStore(persistence: database),
      attachments: AttachmentStore(root: root), mentionSource: mentionsSource,
      typeaheadSource: mentionsSource)
    let state = ComposerHarnessState()

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: HostedComposerHarness(model: model, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    try await waitStage("find text view") {
      host.view.layoutIfNeeded()
      return self.findTextView(in: host.view) != nil
    }
    let textView = try #require(findTextView(in: host.view))

    // Move caret to end of "@al" in the middle of the long body.
    let caretLocation = (prefix as NSString).length
    textView.selectedRange = NSRange(location: caretLocation, length: 0)
    textView.delegate?.textViewDidChangeSelection?(textView)

    try await waitStage("mention popover appears (keys=\(state.renderedFrames.keys.sorted()))") {
      host.view.layoutIfNeeded()
      return !(state.renderedFrames["composer-suggestions-popover"] ?? []).isEmpty
        && !(state.renderedFrames["composer-suggestion-mention-u-alice"] ?? []).isEmpty
    }

    // Only the anchored popover exists; no duplicate inline suggestion list or duplicate items.
    let popovers = state.renderedFrames["composer-suggestions-popover"] ?? []
    #expect(popovers.count == 1)
    #expect((state.renderedFrames["composer-suggestions-inline"] ?? []).isEmpty)
    #expect((state.renderedFrames["composer-suggestion-mention-u-alice"] ?? []).count == 1)

    // Popover sits close to the editing line and strictly within the keyboard-free viewport.
    let popoverFrame = popovers[0]
    let hostFrame = host.view.convert(host.view.bounds, to: window)
    let caretPos = try #require(textView.selectedTextRange?.end)
    let caretRectInWindow = textView.convert(textView.caretRect(for: caretPos), to: window)
    #expect(
      popoverFrame.minY >= caretRectInWindow.maxY - 2
        || popoverFrame.maxY <= caretRectInWindow.minY + 2)
    #expect(popoverFrame.maxY <= hostFrame.maxY + 2)

    // Switch to accessibility Dynamic Type: inline fallback replaces popover, zero duplicates.
    state.dynamicType = .accessibility5
    try await waitStage("accessibility inline fallback") {
      host.view.layoutIfNeeded()
      return !(state.renderedFrames["composer-suggestions-inline"] ?? []).isEmpty
        && (state.renderedFrames["composer-suggestions-popover"] ?? []).isEmpty
    }
    let axRows = state.renderedFrames["composer-suggestion-mention-u-alice"] ?? []
    #expect(axRows.count == 1)
    #expect(axRows[0].height >= 44)

    // Return to standard Dynamic Type and verify Chinese IME marked text is NOT interrupted and suppresses suggestions.
    state.dynamicType = .large
    try await waitStage("return to popover") {
      host.view.layoutIfNeeded()
      return !(state.renderedFrames["composer-suggestions-popover"] ?? []).isEmpty
    }
    _ = textView.becomeFirstResponder()
    textView.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
    textView.delegate?.textViewDidChange?(textView)
    try await waitStage("marked text suppresses suggestions") {
      host.view.layoutIfNeeded()
      return (state.renderedFrames["composer-suggestions-popover"] ?? []).isEmpty
        && (state.renderedFrames["composer-suggestions-inline"] ?? []).isEmpty
    }
    #expect(textView.markedTextRange != nil)
    textView.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
    textView.unmarkText()
    textView.delegate?.textViewDidChange?(textView)

    // Verify # hashtag completion continues working after IME ends.
    let endOfLine3 = ("Line 1 intro\nLine 2 context\nLine 3 middle @al" as NSString).length
    textView.selectedRange = NSRange(location: endOfLine3, length: 0)
    textView.insertText(" #sw")
    textView.delegate?.textViewDidChange?(textView)
    try await waitStage("hashtag suggestion appears") {
      host.view.layoutIfNeeded()
      return !(state.renderedFrames["composer-suggestion-topic-#Swift"] ?? []).isEmpty
    }
    #expect((state.renderedFrames["composer-suggestion-topic-#Swift"] ?? []).count == 1)

    // Verify suggestion selection via ComposerEditorReplacement(restoreFocus: true) replaces only
    // the active token, keeps trailing text, restores insertion point and regains editor focus.
    let replacementState = ReplacementEditorState(
      text: initialText, selection: TextOffsets(caretLocation, caretLocation))
    let editorHost = UIHostingController(rootView: HostedReplacementEditor(state: replacementState))
    window.rootViewController = editorHost
    window.makeKeyAndVisible()
    try await waitStage("replacement editor ready") {
      editorHost.view.layoutIfNeeded()
      return self.findTextView(in: editorHost.view) != nil
    }
    let replacementTV = try #require(findTextView(in: editorHost.view))
    replacementTV.resignFirstResponder()
    #expect(!replacementTV.isFirstResponder)

    let mentionQuery = try #require(
      ComposerText.mentionQuery(
        in: initialText, selection: TextOffsets(caretLocation, caretLocation)))
    let edit = try #require(
      ComposerText.completing(
        mentionQuery, username: "alice", in: initialText,
        selection: TextOffsets(caretLocation, caretLocation)))
    replacementState.text = edit.text
    replacementState.selection = edit.selection
    replacementState.replacement = ComposerEditorReplacement(
      text: edit.text, selection: edit.selection, restoreFocus: true)
    let expectedAfterMention =
      ("Line 1 intro\nLine 2 context\nLine 3 middle @alice" as NSString).length
    try await waitStage(
      "replacement restores text, caret, and focus (range=\(replacementTV.selectedRange), expected=\(expectedAfterMention), firstResponder=\(replacementTV.isFirstResponder))"
    ) {
      editorHost.view.layoutIfNeeded()
      return replacementTV.text == edit.text
        && replacementTV.selectedRange == NSRange(location: expectedAfterMention, length: 0)
        && replacementTV.isFirstResponder
    }
    #expect(replacementTV.text.contains("@alice\n"))
    #expect(replacementTV.text.hasSuffix(suffix))
    replacementTV.insertText(" next")
    #expect(replacementTV.text.contains("@alice next"))
    #expect(replacementTV.text.hasSuffix(suffix))
  }

  @Test(.timeLimit(.minutes(1)))
  func multiAttachmentFailureShowsPerThumbnailStateAndRetryReusesConfirmedReceipt() async throws {
    let database = try await makeAccountDatabase()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let photo1 = root.appendingPathComponent("p1.png")
    let photo2 = root.appendingPathComponent("p2.png")
    try writePNG(to: photo1)
    try writePNG(to: photo2)

    let drafts = DraftStore(persistence: database)
    let attachments = AttachmentStore(root: root)
    let flow = MultiAttachmentUploadFlow(failAttempt: 2)
    let uploader = MediaUploader(
      commands: flow, policy: try ProcessingWaitPolicy(),
      scratch: root.appendingPathComponent("scratch", isDirectory: true),
      manifests: UploadManifestStore(persistence: database))
    let coordinator = PublishCoordinator(
      drafts: drafts, attachments: attachments, uploader: uploader, publisher: flow,
      category: { _, _ in "tweet_image" },
      photoPreparationDirectory: root.appendingPathComponent("prep", isDirectory: true))

    let model = ComposerModel(
      owner: owner, drafts: drafts, attachments: attachments, publishing: coordinator)
    model.text = "Two photos with partial failure"
    await model.addAttachments([
      ComposerPickedAttachment(url: photo1, contentType: "image/png"),
      ComposerPickedAttachment(url: photo2, contentType: "image/png"),
    ])
    #expect(model.attachments.count == 2)
    let firstID = model.attachments[0].id
    let secondID = model.attachments[1].id

    // Local draft editing starts zero uploads; both thumbnails remain idle.
    #expect(await flow.initializeCount == 0)
    #expect(model.attachmentUploadState(for: model.attachments[0]) == .idle)
    #expect(model.attachmentUploadState(for: model.attachments[1]) == .idle)

    let state = ComposerHarnessState()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: HostedComposerHarness(model: model, state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    try await waitStage(
      "attachment thumbnails laid out (keys=\(state.renderedFrames.keys.sorted()))"
    ) {
      host.view.layoutIfNeeded()
      return !(state.renderedFrames["composer-attachment-details-" + firstID.uuidString] ?? [])
        .isEmpty
    }

    // Attempt 1: attachment 0 succeeds, attachment 1 fails.
    let firstResult = await model.post()
    #expect(!firstResult)
    try await waitStage("per-attachment succeeded and failed retry controls visible") {
      host.view.layoutIfNeeded()
      return model.attachmentUploadState(for: model.attachments[0]) == .uploaded
        && model.attachmentUploadState(for: model.attachments[1]) == .failed(canRetry: true)
        && !(state.renderedFrames["composer-attachment-retry-" + secondID.uuidString] ?? []).isEmpty
    }
    #expect((state.renderedFrames["composer-attachment-retry-" + firstID.uuidString] ?? []).isEmpty)
    let retryRect = try #require(
      state.renderedFrames["composer-attachment-retry-" + secondID.uuidString]?.first)
    #expect(retryRect.height >= 44)
    #expect(await flow.initializeCount == 2)

    // Verify accessibility text size keeps status and retry control >= 44 pt.
    state.dynamicType = .accessibility5
    try await waitStage("accessibility retry control >= 44pt") {
      host.view.layoutIfNeeded()
      guard
        let axRetry = state.renderedFrames["composer-attachment-retry-" + secondID.uuidString]?
          .first
      else { return false }
      return axRetry.height >= 44
    }

    // Retry reuses attachment 0's confirmed receipt and uploads only attachment 1.
    let retryResult = await model.post()
    #expect(retryResult)
    #expect(await flow.initializeCount == 3)
    #expect(await flow.publishedMediaIDs == [["media-1", "media-3"]])
  }
}

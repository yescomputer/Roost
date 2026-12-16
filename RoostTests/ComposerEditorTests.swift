import Foundation
import Observation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import RoostPersistence
import RoostPlatform
import RoostProtocol
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

private actor ComposerLayoutTestUploadCommands: MediaUploadCommands {
  func initialize(totalBytes: Int, mediaType: String, category: String, owner: AccountRef)
    async throws -> String
  {
    throw PublishingError.unavailable
  }
  func append(
    mediaID: String, segmentIndex: Int, segment: URL, owner: AccountRef,
    progress: (@Sendable (Int) -> Void)?
  ) async throws {
    throw PublishingError.unavailable
  }
  func finalize(mediaID: String, originalMD5: String, owner: AccountRef) async throws
    -> ProcessingState
  {
    throw PublishingError.unavailable
  }
  func status(mediaID: String, owner: AccountRef) async throws -> ProcessingState {
    throw PublishingError.unavailable
  }
}

private actor ComposerLayoutTestPublisher: PostCreating, ThreadPostVerifying, UnsentPostServing {
  nonisolated var capabilities: PostCreationCapabilities { [.standard] }
  func create(
    _ request: PostCreation, owner: AccountRef,
    beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> PostIdentity {
    throw PublishingError.unavailable
  }
  func detail(_ post: PostIdentity, owner: AccountRef) async throws -> ThreadPostDetail {
    throw PublishingError.unavailable
  }
  func list(_ kind: UnsentKind, owner: AccountRef) async throws -> [UnsentPost] { [] }
  func write(
    _ operation: UnsentOperation, content: UnsentContent, expected: [UnsentPost],
    owner: AccountRef, beforeSend: @escaping @Sendable () async throws -> Void,
    onDispatched: @escaping @Sendable () -> Void
  ) async throws -> String? {
    throw UnsentError.unavailable
  }
}

@Suite(.serialized) @MainActor struct ComposerEditorTests {
  @Test func schedulingExplanationsNameSchedulingInsteadOfSavingToDrafts() {
    for reason in [UnsentEligibility.mediaMetadata, .mediaIntent, .replyAudience, .poll] {
      #expect(reason.explanation(scheduling: true) != reason.explanation())
    }
  }
  @MainActor @Observable final class EditorText {
    var text = "Short"
    var replacement: ComposerEditorReplacement?
    var height: CGFloat = 0
  }
  private struct SizingEditor: View {
    let state: EditorText
    var body: some View {
      VStack {
        ComposerTextEditor(
          text: Binding(get: { state.text }, set: { state.text = $0 }),
          selection: .constant(TextOffsets(0, 0)), isComposing: .constant(false),
          replacement: state.replacement, maximumHeight: 180
        )
        .frame(width: 280)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { state.height = $0 }
        Spacer()
      }
    }
  }
  @Test func textEditorGrowsWithContentAndShrinksWithoutAFixedBlankArea() async throws {
    let state = EditorText()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: SizingEditor(state: state))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    try await waitForNativeFrame { state.height >= 44 }
    #expect(state.height < 80)
    for text in [
      String(repeating: "A line of text\n", count: 25),
      String(repeating: "中文长文测试 👨‍👩‍👧‍👦 https://example.invalid/long/link\n", count: 120),
    ] {
      state.text = text
      state.replacement = ComposerEditorReplacement(text: state.text, selection: TextOffsets(0, 0))
      try await waitForNativeFrame { state.height >= 179 }
      #expect(state.height <= 180)
      state.text = "Short again"
      state.replacement = ComposerEditorReplacement(text: state.text, selection: TextOffsets(0, 0))
      try await waitForNativeFrame { state.height < 80 }
      #expect(state.height >= 44)
    }
  }
  @Test func unsentReasonsUseUserLanguageForEveryUnsupportedCase() {
    for reason in [
      UnsentEligibility.poll, .mediaIntent, .replyAudience, .mediaMetadata,
      .unsupportedTarget, .incomplete, .scheduleTarget,
    ] {
      #expect(!reason.explanation().isEmpty)
      #expect(!reason.explanation().localizedCaseInsensitiveContains("verified"))
      #expect(!reason.explanation().contains("验证"))
    }
    #expect(UnsentEligibility.supported.explanation().isEmpty)
    // Both editors display the same X weighted count, including links and CJK.
    let text = "中文 https://example.invalid/a/long/link 🐦"
    #expect(PostLength.remaining(text) == 249)
  }
  @Test func singleObjectDeletionUsesItsSpecificKindAndMultipleObjectsStayPlural() {
    #expect(UnsentDeletion.title(count: 1, kind: .scheduled) == "Delete this scheduled post?")
    #expect(UnsentDeletion.title(count: 1, kind: .draft) == "Delete this X draft?")
    #expect(
      UnsentDeletion.title(count: 2, kind: .draft) == "Delete these X drafts or scheduled posts?")
  }

  @Test func editorFocusesOnFirstPresentationAndDoesNotStealFocusAfterReattachment() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: ComposerTextEditor(
        text: .constant("An existing draft"), selection: .constant(TextOffsets(3, 3)),
        isComposing: .constant(false)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    func find(_ view: UIView) -> UITextView? {
      if let editor = view as? UITextView { return editor }
      return view.subviews.lazy.compactMap { find($0) }.first
    }
    try await waitForNativeFrame(timeout: .seconds(3)) { find(host.view)?.isFirstResponder == true }
    let editor = try #require(find(host.view))
    #expect(editor.isFirstResponder)
    #expect(editor.text == "An existing draft")
    #expect(editor.selectedRange == NSRange(location: 3, length: 0))
    editor.resignFirstResponder()
    let parent = try #require(editor.superview)
    editor.removeFromSuperview()
    parent.addSubview(editor)
    #expect(!editor.isFirstResponder)
    #expect(editor.text == "An existing draft")
  }

  @Test func displayHighlightingPreservesNativeUndoAndRedo() throws {
    let editor = ComposerTextEditor(
      text: .constant(""), selection: .constant(TextOffsets(0, 0)),
      isComposing: .constant(false))
    let coordinator = editor.makeCoordinator()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let controller = UIViewController()
    window.rootViewController = controller
    let view = UITextView(frame: window.bounds)
    controller.view.addSubview(view)
    window.makeKeyAndVisible()
    defer {
      view.resignFirstResponder()
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }
    #expect(view.becomeFirstResponder())
    let undo = try #require(view.undoManager)
    undo.groupsByEvent = false
    undo.removeAllActions()
    undo.beginUndoGrouping()
    view.insertText("😀 @reader #中文 https://example.test")
    undo.endUndoGrouping()
    let inserted = view.text
    // SwiftUI can refresh display attributes in a later event than native typing.
    // Such a refresh must not become an attribute-only undo ahead of the text edit.
    coordinator.style(view)
    #expect(undo.isUndoRegistrationEnabled)
    #expect(undo.canUndo)
    undo.undo()
    coordinator.style(view)
    #expect(view.text.isEmpty && undo.canRedo)
    undo.redo()
    coordinator.style(view)
    #expect(view.text == inserted && undo.canUndo)
    // `effectiveRange` is an `NSRangePointer`; nil asks for no range to be written.
    let link = unsafe view.textStorage.attribute(.link, at: 4, effectiveRange: nil)
    #expect(link == nil)
    undo.disableUndoRegistration()
    coordinator.style(view)
    #expect(!undo.isUndoRegistrationEnabled && view.text == inserted)
    undo.enableUndoRegistration()
  }

  private static func fullMeasurement(
    _ view: UITextView, width: CGFloat, maximumHeight: CGFloat,
    dynamicTypeSize: DynamicTypeSize = .large
  ) -> (height: CGFloat, isScrollEnabled: Bool) {
    let line = ceil(
      ComposerTextEditor.font(dynamicTypeSize).lineHeight + view.textContainerInset.top
        + view.textContainerInset.bottom)
    let natural =
      view.text.isEmpty
      ? line
      : view.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
    let height = min(maximumHeight, max(44, natural, line))
    return (height, natural > height)
  }

  private static func makeMeasuredTextView(
    text: String, dynamicTypeSize: DynamicTypeSize = .large,
    lineSpacing: CGFloat = 0, writingDirection: NSWritingDirection = .natural
  ) -> UITextView {
    let view = UITextView()
    view.textContainer.lineFragmentPadding = 0
    let font = ComposerTextEditor.font(dynamicTypeSize)
    view.font = font
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineSpacing = lineSpacing
    paragraph.baseWritingDirection = writingDirection
    view.attributedText = NSAttributedString(
      string: text,
      attributes: [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph])
    return view
  }

  @Test func sizerShortCircuitsClearlyOverflowingLongDraftsAndMatchesFullUIKitMeasurement() {
    let cases = [
      (
        String(repeating: "中文草稿 👨‍👩‍👧‍👦 https://example.invalid/post/12345\n", count: 200),
        CGFloat(4)
      ),
      (
        String(repeating: "https://example.invalid/path/segment/alpha/beta ", count: 160),
        CGFloat(0)
      ),
      (String(repeating: "👨‍👩‍👧‍👦", count: 500), CGFloat(0)),
    ]
    for (text, spacing) in cases {
      let sizer = ComposerTextSizer()
      let view = Self.makeMeasuredTextView(text: text, lineSpacing: spacing)
      let selection = NSRange(location: view.textStorage.length, length: 0)
      view.selectedRange = selection
      let expected = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
      let first = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      let second = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      #expect(first.height == expected.height && first.isScrollEnabled == expected.isScrollEnabled)
      #expect(first.isScrollEnabled && first.usedPrefixShortCircuit)
      #expect(second == first)
      #expect(view.selectedRange == selection)

      for (location, insertion) in [(view.textStorage.length, " tail"), (0, "Head ")] {
        view.textStorage.replaceCharacters(
          in: NSRange(location: location, length: 0), with: insertion)
        let measured = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
        let reference = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
        #expect(measured.height == reference.height)
        #expect(measured.isScrollEnabled == reference.isScrollEnabled)
        #expect(measured.usedPrefixShortCircuit)
      }
    }
  }

  @Test func sizerFallsBackForShortInvisibleSpacesCombiningBiDiAndBorderlineDrafts() {
    let fallbackCases: [(String, NSWritingDirection)] = [
      ("", .natural),
      ("Short note 你好 😀", .natural),
      (String(repeating: "\u{200B}", count: 2500), .natural),
      (String(repeating: " ", count: 2500), .natural),
      ("a" + String(repeating: "\u{0301}", count: 1200), .natural),
      ("مرحبا hello " + String(repeating: "\u{200F}", count: 2000), .rightToLeft),
      (
        String(repeating: "Borderline line\n", count: 7)
          + String(repeating: "\u{200B}", count: 800),
        .natural
      ),
    ]
    for (text, direction) in fallbackCases {
      let sizer = ComposerTextSizer()
      let view = Self.makeMeasuredTextView(text: text, writingDirection: direction)
      let measured = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      let expected = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
      #expect(
        measured.height == expected.height && measured.isScrollEnabled == expected.isScrollEnabled)
      #expect(!measured.usedPrefixShortCircuit)
    }

    let longBiDi = Self.makeMeasuredTextView(
      text: String(repeating: "مرحبا بالعالم https://example.invalid/ar/123 ", count: 80),
      writingDirection: .rightToLeft)
    let biDiSizer = ComposerTextSizer()
    let biDiMeasured = biDiSizer.measure(
      longBiDi, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
    let biDiExpected = Self.fullMeasurement(longBiDi, width: 280, maximumHeight: 180)
    #expect(
      biDiMeasured.height == biDiExpected.height
        && biDiMeasured.isScrollEnabled == biDiExpected.isScrollEnabled
        && biDiMeasured.usedPrefixShortCircuit)
  }

  @Test func sizerInvalidatesAcrossWidthFontShrinkAndPreservesMarkedText() throws {
    let sizer = ComposerTextSizer()
    let text = String(repeating: "Long paragraph content with words. ", count: 35)
    let view = Self.makeMeasuredTextView(text: text, dynamicTypeSize: .large)

    let narrow = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
    let expectedNarrow = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
    #expect(
      narrow.height == expectedNarrow.height
        && narrow.isScrollEnabled == expectedNarrow.isScrollEnabled
        && narrow.usedPrefixShortCircuit)

    let wide = sizer.measure(view, width: 2400, maximumHeight: 180, dynamicTypeSize: .large)
    let expectedWide = Self.fullMeasurement(view, width: 2400, maximumHeight: 180)
    #expect(
      wide.height == expectedWide.height && wide.isScrollEnabled == expectedWide.isScrollEnabled)
    #expect(!wide.isScrollEnabled && !wide.usedPrefixShortCircuit && wide.height < 180)

    let fontCases: [(DynamicTypeSize, CGFloat)] = [(.accessibility3, 280), (.xSmall, 1400)]
    for (size, width) in fontCases {
      let font = ComposerTextEditor.font(size)
      view.font = font
      view.attributedText = NSAttributedString(
        string: text, attributes: [.font: font, .foregroundColor: UIColor.label])
      let measured = sizer.measure(view, width: width, maximumHeight: 180, dynamicTypeSize: size)
      let expected = Self.fullMeasurement(
        view, width: width, maximumHeight: 180, dynamicTypeSize: size)
      #expect(
        measured.height == expected.height && measured.isScrollEnabled == expected.isScrollEnabled)
    }

    let bodyFont = ComposerTextEditor.font(.large)
    view.font = bodyFont
    view.attributedText = NSAttributedString(
      string: text, attributes: [.font: bodyFont, .foregroundColor: UIColor.label])
    #expect(
      sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
        .usedPrefixShortCircuit)

    view.text = "Short"
    let shrunk = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
    let expectedShrunk = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
    #expect(
      shrunk.height == expectedShrunk.height
        && shrunk.isScrollEnabled == expectedShrunk.isScrollEnabled)
    #expect(!shrunk.isScrollEnabled && !shrunk.usedPrefixShortCircuit && shrunk.height < 80)

    view.text = String(repeating: "中文输入法测试内容 ", count: 200)
    view.selectedRange = NSRange(location: 4, length: 0)
    view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
    let markedBefore = try #require(view.markedTextRange)
    let markedStartBefore = view.offset(from: view.beginningOfDocument, to: markedBefore.start)
    let markedEndBefore = view.offset(from: view.beginningOfDocument, to: markedBefore.end)
    let selectionBefore = view.selectedRange
    let composing = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
    let expectedComposing = Self.fullMeasurement(view, width: 280, maximumHeight: 180)
    let markedAfter = try #require(view.markedTextRange)
    #expect(view.offset(from: view.beginningOfDocument, to: markedAfter.start) == markedStartBefore)
    #expect(view.offset(from: view.beginningOfDocument, to: markedAfter.end) == markedEndBefore)
    #expect(view.selectedRange == selectionBefore)
    #expect(
      composing.height == expectedComposing.height
        && composing.isScrollEnabled == expectedComposing.isScrollEnabled)
  }

  private func makeAccountDatabase(owner: AccountRef) async throws -> PersistenceActor {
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

  private func makeThreadModel(owner: AccountRef, texts: [String] = ["First part", ""]) async throws
    -> (ThreadComposerModel, URL)
  {
    let database = try await makeAccountDatabase(owner: owner)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let attachments = AttachmentStore(root: root)
    let publisherDouble = ComposerLayoutTestPublisher()
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: ComposerLayoutTestUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: publisherDouble,
      category: { _, _ in "tweet_image" }, threadDrafts: threads,
      threadMediaPolicy: .ordinary)
    let coordinator = ThreadPublishCoordinator(
      threads: threads, drafts: drafts, publishing: publishing, verifier: publisherDouble,
      mediaPolicy: .ordinary)
    let group = ThreadDraft(
      owner: owner.id,
      items: texts.map { Draft(owner: owner.id, target: .newPost, text: $0) })
    let model = ThreadComposerModel(
      owner: owner, group: group, threads: threads, drafts: drafts, attachments: attachments,
      coordinator: coordinator, publishingAvailable: true)
    await model.reload()
    return (model, root)
  }

  @MainActor @Observable final class RenderedFramesBox {
    var frames: [String: [CGRect]] = [:]
    var dynamicType: DynamicTypeSize = .large
  }

  private struct HostedThreadComposerHarness: View {
    let model: ThreadComposerModel
    let box: RenderedFramesBox
    let size: CGSize
    var body: some View {
      ThreadComposerView(model: model)
        .frame(width: size.width, height: size.height)
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.dynamicTypeSize, box.dynamicType)
        .onPreferenceChange(ComposerRenderedFramesKey.self) { box.frames = $0 }
    }
  }

  private func findTextViews(in root: UIView) -> [UITextView] {
    var result: [UITextView] = []
    if let textView = root as? UITextView { result.append(textView) }
    for subview in root.subviews { result.append(contentsOf: findTextViews(in: subview)) }
    return result
  }

  private func findFirstCollectionView(in root: UIView) -> UICollectionView? {
    if let collection = root as? UICollectionView { return collection }
    for subview in root.subviews {
      if let found = findFirstCollectionView(in: subview) { return found }
    }
    return nil
  }

  @Test func threadComposerKeepsFocusedPartAndRemainingCountAboveBottomTools() async throws {
    let owner = AccountRef(id: AccountID(userID: "thread-layout-user"), sessionGeneration: 1)
    let (model, root) = try await makeThreadModel(owner: owner, texts: ["First part", ""])
    defer { try? FileManager.default.removeItem(at: root) }
    let firstID = try #require(model.group.items.first?.id)
    let secondID = try #require(model.group.items.last?.id)

    let box = RenderedFramesBox()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    // Match the 440x956 simulator sheet space above keyboard+predictions (y 62..602 -> height 540).
    let host = UIHostingController(
      rootView: HostedThreadComposerHarness(
        model: model, box: box, size: CGSize(width: 440, height: 540)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.endEditing(true)
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    let secondTextKey = "thread-text-" + secondID.uuidString
    let secondRemainingKey = "thread-remaining-" + secondID.uuidString
    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return box.frames[secondTextKey]?.first != nil
        && box.frames["thread-tools"]?.first != nil
        && self.findTextViews(in: host.view).count >= 2
    }

    // Focus Part 2 and assert List stops above thread-tools and Part 2 input + count stay above it.
    let textViews = findTextViews(in: host.view)
      .sorted { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
    let secondTextView = try #require(textViews.last)
    _ = secondTextView.becomeFirstResponder()

    let collectionView = try #require(findFirstCollectionView(in: host.view))
    let toolsFrame = try #require(box.frames["thread-tools"]?.first)
    let listFrame = collectionView.convert(collectionView.bounds, to: nil)
    #expect(
      listFrame.maxY <= toolsFrame.minY + 1,
      "List \(listFrame) overlaps thread-tools \(toolsFrame)")

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let textFrame = box.frames[secondTextKey]?.first,
        let remainingFrame = box.frames[secondRemainingKey]?.first,
        let tools = box.frames["thread-tools"]?.first
      else { return false }
      return textFrame.maxY <= tools.minY + 1 && remainingFrame.maxY <= tools.minY + 1
    }
    let textFrame = try #require(box.frames[secondTextKey]?.first)
    let remainingFrame = try #require(box.frames[secondRemainingKey]?.first)
    let finalToolsFrame = try #require(box.frames["thread-tools"]?.first)
    #expect(
      textFrame.maxY <= finalToolsFrame.minY + 1,
      "Part 2 text \(textFrame) overlapped thread-tools \(finalToolsFrame)")
    #expect(
      remainingFrame.maxY <= finalToolsFrame.minY + 1,
      "Part 2 remaining \(remainingFrame) overlapped thread-tools \(finalToolsFrame)")

    // Largest accessibility size: Part 1 input + remaining count stay above thread-tools.
    box.dynamicType = .accessibility5
    let firstTextKey = "thread-text-" + firstID.uuidString
    let firstRemainingKey = "thread-remaining-" + firstID.uuidString
    if let firstTextView = findTextViews(in: host.view)
      .sorted(by: { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY })
      .first
    {
      _ = firstTextView.becomeFirstResponder()
    }
    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard let firstText = box.frames[firstTextKey]?.first,
        let firstRemaining = box.frames[firstRemainingKey]?.first,
        let tools = box.frames["thread-tools"]?.first
      else { return false }
      return firstText.maxY <= tools.minY + 1 && firstRemaining.maxY <= tools.minY + 1
    }
  }

  private struct HostedComposerLayoutHarness: View {
    let model: ComposerModel
    let box: RenderedFramesBox
    let size: CGSize
    var body: some View {
      ComposerView(model: model)
        .frame(width: size.width, height: size.height)
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.dynamicTypeSize, box.dynamicType)
        .onPreferenceChange(ComposerRenderedFramesKey.self) { box.frames = $0 }
    }
  }

  private func findFirstResponder(in root: UIView) -> UIView? {
    if root.isFirstResponder { return root }
    for subview in root.subviews {
      if let found = findFirstResponder(in: subview) { return found }
    }
    return nil
  }

  @Test(arguments: [false, true])
  func addingPollChoiceFocusesAndScrollsNewChoiceAboveToolsAndRemovalKeepsKeyboard(
    imagePoll: Bool
  ) async throws {
    let owner = AccountRef(id: AccountID(userID: "poll-layout-user"), sessionGeneration: 1)
    let database = try await makeAccountDatabase(owner: owner)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let draft = Draft(owner: owner.id, target: .newPost, text: "Poll question")
    let model = ComposerModel(
      owner: owner, draft: draft, drafts: DraftStore(persistence: database),
      attachments: AttachmentStore(root: root))
    model.addPoll()
    if imagePoll { model.usePollImages() }
    let choicesBefore = try #require(model.poll?.choices)
    model.setPollChoice("bb", for: choicesBefore[1].id)

    let box = RenderedFramesBox()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: HostedComposerLayoutHarness(
        model: model, box: box, size: CGSize(width: 440, height: 540)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.endEditing(true)
      window.isHidden = true
      window.rootViewController = nil
      oldKey?.makeKey()
    }

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return box.frames["composer-poll-choice-2"]?.first != nil
        && box.frames["composer-add-poll-choice"]?.first != nil
        && box.frames["composer-insert-tools"]?.first != nil
    }

    // Focus Choice 2 before tapping "Add choice".
    let textViewsBefore = findTextViews(in: host.view)
      .sorted { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
    let choice2Field = try #require(textViewsBefore.last)
    _ = choice2Field.becomeFirstResponder()
    try await waitForNativeFrame(timeout: .seconds(3)) { choice2Field.isFirstResponder }

    // Add Choice 3 while Choice 2 has focus: Choice 3 must take focus and scroll (along with
    // "Add choice") strictly above composer-insert-tools.
    let choice3ID = try #require(model.addPollChoice())

    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      guard model.poll?.choices.count == 3,
        let choice3Frame = box.frames["composer-poll-choice-3"]?.first,
        let addChoiceFrame = box.frames["composer-add-poll-choice"]?.first,
        let toolsFrame = box.frames["composer-insert-tools"]?.first,
        let responder = self.findFirstResponder(in: host.view)
      else { return false }
      let responderFrame = responder.convert(responder.bounds, to: nil)
      let choice3Focused = abs(responderFrame.minY - choice3Frame.minY) < 20
      return choice3Focused
        && choice3Frame.maxY <= toolsFrame.minY + 1
        && addChoiceFrame.maxY <= toolsFrame.minY + 1
    }
    let choice3Frame = try #require(box.frames["composer-poll-choice-3"]?.first)
    let addChoiceFrame = try #require(box.frames["composer-add-poll-choice"]?.first)
    let toolsFrame = try #require(box.frames["composer-insert-tools"]?.first)
    #expect(
      choice3Frame.maxY <= toolsFrame.minY + 1,
      "Choice 3 \(choice3Frame) below tools \(toolsFrame)")
    #expect(
      addChoiceFrame.maxY <= toolsFrame.minY + 1,
      "Add choice \(addChoiceFrame) below tools \(toolsFrame)")

    // Removing the focused Choice 3 moves focus to an adjacent choice instead of dropping keyboard.
    model.removePollChoice(choice3ID)
    try await waitForNativeFrame(timeout: .seconds(5)) {
      host.view.layoutIfNeeded()
      return model.poll?.choices.count == 2 && self.findFirstResponder(in: host.view) != nil
    }
    #expect(findFirstResponder(in: host.view) != nil)
  }

  private struct HostedUnsentEditorHarness: View {
    let model: UnsentPostsModel
    let kind: UnsentKind
    let box: RenderedFramesBox
    let size: CGSize
    var body: some View {
      UnsentEditorView(model: model, post: nil, local: nil, kind: kind)
        .frame(width: size.width, height: size.height)
        .environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.dynamicTypeSize, box.dynamicType)
        .onPreferenceChange(ComposerRenderedFramesKey.self) { box.frames = $0 }
    }
  }

  @Test func unsentEditorsKeepAddThreadDateAndTimezoneAboveBottomToolsOnFirstScreen() async throws {
    let owner = AccountRef(id: AccountID(userID: "unsent-layout-user"), sessionGeneration: 1)
    let database = try await makeAccountDatabase(owner: owner)
    let drafts = DraftStore(persistence: database)
    let threads = ThreadDraftStore(persistence: database)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let attachments = AttachmentStore(root: root)
    let serviceDouble = ComposerLayoutTestPublisher()
    let publishing = PublishCoordinator(
      drafts: drafts, attachments: attachments,
      uploader: MediaUploader(
        commands: ComposerLayoutTestUploadCommands(), policy: try ProcessingWaitPolicy(),
        scratch: root.appendingPathComponent("segments")),
      publisher: serviceDouble,
      category: { _, _ in "tweet_image" }, threadDrafts: threads,
      threadMediaPolicy: .ordinary)
    let journal = UnsentPublicationStore(persistence: database)
    let coordinator = UnsentCoordinator(
      service: serviceDouble, drafts: drafts, journal: journal,
      attachments: attachments, publisher: publishing, verifier: serviceDouble)
    let model = UnsentPostsModel(
      owner: owner, coordinator: coordinator, drafts: drafts, journal: journal,
      publisher: publishing)

    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let oldKey = scene.keyWindow

    // 1. New X draft: initial focus kept, Form stops above unsent-tools, "Add a post to the thread"
    // sits completely above unsent-tools on the first screen above the keyboard (440x530 sheet area).
    do {
      let box = RenderedFramesBox()
      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView: HostedUnsentEditorHarness(
          model: model, kind: .draft, box: box, size: CGSize(width: 440, height: 530)))
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.endEditing(true)
        window.isHidden = true
        window.rootViewController = nil
        oldKey?.makeKey()
      }

      try await waitForNativeFrame(timeout: .seconds(5)) {
        host.view.layoutIfNeeded()
        return box.frames["unsent-add-thread"]?.first != nil
          && box.frames["unsent-tools"]?.first != nil
          && self.findFirstResponder(in: host.view) != nil
      }
      let collectionView = try #require(findFirstCollectionView(in: host.view))
      let toolsFrame = try #require(box.frames["unsent-tools"]?.first)
      let addThreadFrame = try #require(box.frames["unsent-add-thread"]?.first)
      let formFrame = collectionView.convert(collectionView.bounds, to: nil)
      #expect(
        formFrame.maxY <= toolsFrame.minY + 1,
        "X draft form \(formFrame) overlaps unsent-tools \(toolsFrame)")
      #expect(
        addThreadFrame.maxY <= toolsFrame.minY + 1,
        "Add thread \(addThreadFrame) below unsent-tools \(toolsFrame)")
      #expect(findFirstResponder(in: host.view) != nil)
    }

    // 2. New scheduled post: initial focus kept, Form stops above unsent-tools, both DatePicker
    // (at least 44pt high) and timezone sit completely above unsent-tools on the first screen.
    do {
      let box = RenderedFramesBox()
      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView: HostedUnsentEditorHarness(
          model: model, kind: .scheduled, box: box, size: CGSize(width: 440, height: 530)))
      window.rootViewController = host
      window.makeKeyAndVisible()
      defer {
        window.endEditing(true)
        window.isHidden = true
        window.rootViewController = nil
        oldKey?.makeKey()
      }

      try await waitForNativeFrame(timeout: .seconds(5)) {
        host.view.layoutIfNeeded()
        return box.frames["unsent-schedule-date"]?.first != nil
          && box.frames["unsent-timezone"]?.first != nil
          && box.frames["unsent-tools"]?.first != nil
          && self.findFirstResponder(in: host.view) != nil
      }
      let collectionView = try #require(findFirstCollectionView(in: host.view))
      let toolsFrame = try #require(box.frames["unsent-tools"]?.first)
      let dateFrame = try #require(box.frames["unsent-schedule-date"]?.first)
      let timezoneFrame = try #require(box.frames["unsent-timezone"]?.first)
      let formFrame = collectionView.convert(collectionView.bounds, to: nil)
      #expect(
        formFrame.maxY <= toolsFrame.minY + 1,
        "Scheduled form \(formFrame) overlaps unsent-tools \(toolsFrame)")
      #expect(dateFrame.height >= 44, "Date picker target shrunk: \(dateFrame)")
      #expect(
        dateFrame.maxY <= toolsFrame.minY + 1,
        "Schedule date \(dateFrame) below unsent-tools \(toolsFrame)")
      #expect(
        timezoneFrame.maxY <= toolsFrame.minY + 1,
        "Timezone \(timezoneFrame) below unsent-tools \(toolsFrame)")
      #expect(findFirstResponder(in: host.view) != nil)
    }
  }
}

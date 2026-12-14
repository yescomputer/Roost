import Foundation
import Observation
import RoostDomain
import RoostProtocol
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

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
}

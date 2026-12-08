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
    state.text = String(repeating: "A line of text\n", count: 25)
    state.replacement = ComposerEditorReplacement(text: state.text, selection: TextOffsets(0, 0))
    try await waitForNativeFrame { state.height >= 179 }
    #expect(state.height <= 180)
    state.text = "Short again"
    state.replacement = ComposerEditorReplacement(text: state.text, selection: TextOffsets(0, 0))
    try await waitForNativeFrame { state.height < 80 }
    #expect(state.height >= 44)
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
}

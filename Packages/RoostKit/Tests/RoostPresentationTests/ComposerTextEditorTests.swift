#if canImport(UIKit)
  import Foundation
  import RoostText
  import SwiftUI
  import Testing
  import UIKit

  @testable import RoostUI

  @MainActor struct ComposerTextEditorTests {
    @Test func staleBindingUpdatesDoNotErasePendingNativeTextOrMoveItsCaret() {
      var text = ""
      var selection = TextOffsets(0, 0)
      let editor = ComposerTextEditor(
        text: Binding(get: { text }, set: { text = $0 }),
        selection: Binding(get: { selection }, set: { selection = $0 }),
        isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      let view = UITextView()
      view.text = "H"
      view.selectedRange = NSRange(location: 1, length: 0)
      coordinator.update(view, enabled: true)
      #expect(view.text == "H" && view.selectedRange.location == 1)
      #expect(text.isEmpty)
      coordinator.textViewDidChange(view)
      #expect(text == "H" && selection == TextOffsets(1, 1))
      view.text = "He"
      view.selectedRange = NSRange(location: 2, length: 0)
      coordinator.update(view, enabled: true)
      #expect(view.text == "He" && view.selectedRange.location == 2)
      coordinator.textViewDidChangeSelection(view)
      #expect(text == "H", "A caret callback must not publish provisional text")
      coordinator.textViewDidChange(view)
      #expect(text == "He")
      coordinator.parent = ComposerTextEditor(
        text: .constant("H"), selection: .constant(TextOffsets(1, 1)),
        isComposing: .constant(false))
      coordinator.update(view, enabled: true)
      #expect(
        view.text == "He" && view.selectedRange.location == 2,
        "A delayed SwiftUI render must not replay an earlier native edit")
      // Explicit external edits (such as mention completion) still update text and caret.
      text = "Hello. 你好，早安。"
      selection = TextOffsets(text.utf16.count, text.utf16.count)
      coordinator.parent = ComposerTextEditor(
        text: .constant(text), selection: .constant(selection), isComposing: .constant(false),
        replacement: ComposerEditorReplacement(text: text, selection: selection))
      coordinator.update(view, enabled: true)
      #expect(view.text == text && view.selectedRange.location == text.utf16.count)
    }

    @Test func markedTextSurvivesHighlightingUntilNativeCommit() throws {
      var text = "😀 "
      var selection = TextOffsets(3, 3)
      var composing = false
      let editor = ComposerTextEditor(
        text: Binding(get: { text }, set: { text = $0 }),
        selection: Binding(get: { selection }, set: { selection = $0 }),
        isComposing: Binding(get: { composing }, set: { composing = $0 }))
      let coordinator = editor.makeCoordinator()
      let view = UITextView()
      view.text = text
      view.selectedRange = NSRange(location: 3, length: 0)
      view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
      let marked = try #require(view.markedTextRange)
      let range = NSRange(
        location: view.offset(from: view.beginningOfDocument, to: marked.start),
        length: view.offset(from: marked.start, to: marked.end))
      view.textStorage.addAttribute(.foregroundColor, value: UIColor.systemPurple, range: range)
      let attributes = NSAttributedString(attributedString: view.attributedText)
      let nativeSelection = view.selectedRange
      coordinator.textViewDidChange(view)
      #expect(text == "😀 nihao" && composing)
      #expect(selection == TextOffsets(8, 8))
      #expect(view.markedTextRange != nil && view.selectedRange == nativeSelection)
      #expect(view.attributedText.isEqual(to: attributes))
      view.setMarkedText("你好", selectedRange: NSRange(location: 2, length: 0))
      view.unmarkText()
      coordinator.textViewDidChange(view)
      #expect(text == "😀 你好" && !composing)
      #expect(selection == TextOffsets(5, 5))
      #expect(view.markedTextRange == nil && view.text == text)
    }

    @Test func displayHighlightingPreservesNativeUndoAndRedo() throws {
      let editor = ComposerTextEditor(
        text: .constant(""), selection: .constant(TextOffsets(0, 0)),
        isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
      let controller = UIViewController()
      window.rootViewController = controller
      let view = UITextView(frame: window.bounds)
      controller.view.addSubview(view)
      window.makeKeyAndVisible()
      defer {
        view.resignFirstResponder()
        window.isHidden = true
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

    @Test func highlightingPreservesPlainTextAndSelectionWithoutMakingEditorLinks() {
      let text = "😀 @reader #中文 https://example.test"
      let editor = ComposerTextEditor(
        text: .constant(text), selection: .constant(TextOffsets(3, 10)),
        isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      let view = UITextView()
      view.text = text
      let selection = NSRange(location: 3, length: 7)
      view.selectedRange = selection
      coordinator.style(view)
      #expect(view.text == text)
      #expect(view.selectedRange == selection)
      let link = unsafe view.textStorage.attribute(.link, at: 4, effectiveRange: nil)
      let color = unsafe view.textStorage.attribute(.foregroundColor, at: 4, effectiveRange: nil)
      #expect(link == nil)
      #expect(color as? UIColor == view.tintColor)
    }

    @Test func delegatePublishesNativeUTF16SelectionAndContent() {
      var text = ""
      var selection = TextOffsets(0, 0)
      var composing = false
      let editor = ComposerTextEditor(
        text: Binding(get: { text }, set: { text = $0 }),
        selection: Binding(get: { selection }, set: { selection = $0 }),
        isComposing: Binding(get: { composing }, set: { composing = $0 }))
      let coordinator = editor.makeCoordinator()
      let view = UITextView()
      view.text = "😀 @r"
      view.selectedRange = NSRange(location: 5, length: 0)
      coordinator.textViewDidChange(view)
      #expect(text == "😀 @r")
      #expect(selection == TextOffsets(5, 5))
      #expect(!composing)
    }
  }
#endif

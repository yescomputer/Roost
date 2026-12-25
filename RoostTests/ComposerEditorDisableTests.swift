import Observation
import RoostText
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@MainActor @Observable private final class EditorDisableBox {
  var text = "A reply in progress"
  var selection = TextOffsets(0, 0)
  var isComposing = false
  var enabled = true
  var focusEvents: [Bool] = []
  /// Whether the editor gave up the keyboard from inside its SwiftUI update.
  var resignedInUpdate = false
}

@MainActor private struct EditorDisableHost: View {
  @Bindable var box: EditorDisableBox

  var body: some View {
    ComposerTextEditor(
      text: $box.text, selection: $box.selection, isComposing: $box.isComposing,
      focusChanged: { focused in
        if !focused, Thread.callStackSymbols.contains(where: { $0.contains("updateUIView") }) {
          box.resignedInUpdate = true
        }
        box.focusEvents.append(focused)
      },
      tracksCaret: false, maximumHeight: 240, focusesOnAppear: false
    )
    .disabled(!box.enabled)
    .frame(width: 400)
    .fixedSize()
  }
}

@Suite(.serialized)
@MainActor
struct ComposerEditorDisableTests {
  private func textView(in view: UIView) -> UITextView? {
    if let textView = view as? UITextView { return textView }
    for subview in view.subviews {
      if let found = textView(in: subview) { return found }
    }
    return nil
  }

  /// Sending after a wait disables the focused editor. Resigning inside SwiftUI's update
  /// re-entered the view graph (an AttributeGraph cycle; in the reply sheet the main thread spun
  /// for good and the reply was lost), so the editor only refuses edits during the update and
  /// gives up the keyboard after it.
  @Test(.timeLimit(.minutes(1)))
  func disablingFocusedEditorResignsAfterTheUpdateAndKeepsText() async throws {
    let box = EditorDisableBox()
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: EditorDisableHost(box: box))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }

    try await waitForNativeFrame { textView(in: window)?.window != nil }
    let editor = try #require(textView(in: window))
    let coordinator = try #require(editor.delegate as? ComposerTextEditor.Coordinator)
    #expect(editor.becomeFirstResponder())
    try await waitForNativeFrame { box.focusEvents == [true] }

    let originalText = box.text
    editor.selectedRange = NSRange(location: originalText.utf16.count, length: 0)
    editor.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0))
    #expect(box.isComposing)
    editor.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0))
    editor.unmarkText()
    #expect(!box.isComposing)
    #expect(box.text == originalText + "拼")
    editor.text = originalText
    coordinator.textViewDidChange(editor)
    box.enabled = false
    host.view.setNeedsLayout()
    host.view.layoutIfNeeded()
    // SwiftUI has applied the change: the editor refuses typing at once, and the keyboard goes
    // after the update, never from inside it.
    #expect(!coordinator.isEnabled)
    let end = NSRange(location: (editor.text as NSString).length, length: 0)
    #expect(coordinator.textView(editor, shouldChangeTextIn: end, replacementText: "x") == false)
    try await waitForNativeFrame { !editor.isFirstResponder && !editor.isEditable }
    #expect(!box.resignedInUpdate)
    #expect(box.focusEvents == [true, false])
    #expect(box.text == "A reply in progress")
    #expect(editor.text == "A reply in progress")

    // Enabling it again makes it editable without taking the keyboard back.
    box.enabled = true
    try await waitForNativeFrame { editor.isEditable }
    #expect(coordinator.textView(editor, shouldChangeTextIn: end, replacementText: "x"))
    #expect(!editor.isFirstResponder)
  }
}

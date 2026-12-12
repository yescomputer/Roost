#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostTestSupport
  import RoostText
  import SwiftUI
  import Synchronization
  import Testing
  import UIKit

  @testable import RoostUI

  private func currentThreadIsMain() -> Bool {
    Thread.isMainThread
  }

  private final class CaretCountingTextView: UITextView {
    var caretQueryCount = 0
    override func caretRect(for position: UITextPosition) -> CGRect {
      caretQueryCount += 1
      return super.caretRect(for: position)
    }
  }

  // Full rendering serves as the reference for both incremental paths.
  extension ComposerTextStyling {
    @MainActor
    fileprivate static func applyFullPlan(
      _ plan: ComposerTextStylePlan,
      to storage: NSTextStorage,
      font: UIFont,
      tint: UIColor,
      spacing: CGFloat
    ) {
      let base = baseAttributes(font: font, spacing: spacing)
      storage.beginEditing()
      storage.addAttributes(base, range: NSRange(location: 0, length: storage.length))
      if plan.hasRightToLeft {
        for span in plan.paragraphs {
          let range = NSRange(location: span.utf16Range.start, length: span.utf16Range.length)
          if range.location >= 0, range.length > 0, NSMaxRange(range) <= storage.length {
            storage.addAttribute(
              .paragraphStyle, value: paragraphStyle(direction: span.direction, spacing: spacing),
              range: range)
          }
        }
      }
      for entity in plan.entityRanges {
        let range = NSRange(location: entity.start, length: entity.length)
        if range.location >= 0, range.length > 0, NSMaxRange(range) <= storage.length {
          storage.addAttribute(.foregroundColor, value: tint, range: range)
        }
      }
      storage.endEditing()
    }
  }

  @MainActor private final class StorageEditRecorder: NSObject {
    var attributeEdits: [NSRange] = []

    func observe(_ storage: NSTextStorage) {
      NotificationCenter.default.addObserver(
        self, selector: #selector(storageDidProcessEditing(_:)),
        name: NSTextStorage.didProcessEditingNotification, object: storage)
    }

    func stop() {
      NotificationCenter.default.removeObserver(self)
    }

    @objc private func storageDidProcessEditing(_ notification: Notification) {
      guard let storage = notification.object as? NSTextStorage,
        storage.editedMask.contains(.editedAttributes)
      else { return }
      attributeEdits.append(storage.editedRange)
    }
  }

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

    @Test
    func caretIsNotQueriedWhileDisabledAndUpdatesOnDemandAcrossEventsAndLifecycle() async throws {
      var text = "Line 1\nLine 2\nLine 3 @al"
      var selection = TextOffsets(0, 0)
      var composing = false
      var reportedRects: [CGRect?] = []
      let tracking = ComposerCaretTracking()
      tracking.editorFrameInViewport = CGRect(x: 16, y: 80, width: 280, height: 180)

      func makeEditor(tracksCaret: Bool, token: UInt64) -> ComposerTextEditor {
        ComposerTextEditor(
          text: Binding(get: { text }, set: { text = $0 }),
          selection: Binding(get: { selection }, set: { selection = $0 }),
          isComposing: Binding(get: { composing }, set: { composing = $0 }),
          tracksCaret: tracksCaret,
          caretTrackingToken: token,
          caretRectChanged: { rect in
            if tracking.updateCaretRect(rect, token: token) {
              reportedRects.append(rect)
            }
          })
      }

      let coordinator = makeEditor(tracksCaret: false, token: 0).makeCoordinator()
      let view = CaretCountingTextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.text = text
      view.selectedRange = NSRange(location: text.utf16.count, length: 0)
      view.layoutIfNeeded()
      view.caretQueryCount = 0

      // While suggestions are absent/hidden, zero UIKit caret queries happen across all events,
      // yet text, selection and IME state still publish immediately.
      coordinator.textViewDidBeginEditing(view)
      coordinator.textViewDidChange(view)
      coordinator.textViewDidChangeSelection(view)
      coordinator.scrollViewDidScroll(view)
      coordinator.handleLayoutUpdate(view)
      coordinator.update(view, enabled: true)
      #expect(view.caretQueryCount == 0)

      view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0))
      let beforeIMEChange = view.caretQueryCount
      coordinator.textViewDidChange(view)
      #expect(composing)
      #expect(selection == TextOffsets(text.utf16.count, text.utf16.count))
      #expect(view.caretQueryCount == beforeIMEChange)
      view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
      view.unmarkText()
      let beforeIMECommit = view.caretQueryCount
      coordinator.textViewDidChange(view)
      #expect(!composing)
      #expect(view.caretQueryCount == beforeIMECommit)
      #expect(reportedRects.isEmpty)

      // Enabling tracking on demand immediately measures and delivers the current caret rect.
      view.caretQueryCount = 0
      let token1 = tracking.setTracking(true)
      coordinator.parent = makeEditor(tracksCaret: true, token: token1)
      coordinator.update(view, enabled: true)
      // Check the coordinator's synchronous query before UIKit's own selection timer can fire.
      #expect(view.caretQueryCount == 1)
      coordinator.update(view, enabled: true)
      #expect(view.caretQueryCount == 1)
      await coordinator.waitForPendingCaretPublish()
      let initialRect = try #require(reportedRects.last ?? nil)
      #expect(initialRect.height > 0)

      // Scrolling and layout updates deliver updated visible caret geometry.
      view.contentOffset = CGPoint(x: 0, y: 24)
      coordinator.scrollViewDidScroll(view)
      await coordinator.waitForPendingCaretPublish()
      let scrolledRect = try #require(reportedRects.last ?? nil)
      #expect(abs((initialRect.minY - scrolledRect.minY) - 24) <= 1)

      view.contentOffset = .zero
      coordinator.handleLayoutUpdate(view)
      await coordinator.waitForPendingCaretPublish()
      let restoredRect = try #require(reportedRects.last ?? nil)
      #expect(abs(restoredRect.minY - initialRect.minY) <= 1)

      // Disabling before an in-flight publish completes cancels the pending Task cleanly.
      let countBeforeCancel = reportedRects.count
      view.selectedRange = NSRange(location: 0, length: 0)
      coordinator.textViewDidChangeSelection(view)
      _ = tracking.setTracking(false)
      coordinator.parent = makeEditor(tracksCaret: false, token: 0)
      coordinator.update(view, enabled: true)
      await coordinator.waitForPendingCaretPublish()
      await Task.yield()
      await Task.yield()
      #expect(reportedRects.count == countBeforeCancel)
      #expect(tracking.measurement == .pending)

      // Re-enabling at the exact same caret position still delivers a fresh rect (no stale skip)
      // and rejects callbacks carrying an older tracking token.
      let token2 = tracking.setTracking(true)
      #expect(token2 != token1)
      #expect(!tracking.updateCaretRect(CGRect(x: 99, y: 99, width: 2, height: 20), token: token1))
      coordinator.parent = makeEditor(tracksCaret: true, token: token2)
      coordinator.update(view, enabled: true)
      await coordinator.waitForPendingCaretPublish()
      #expect(reportedRects.count == countBeforeCancel + 1)

      // Dismantling cancels any pending caret publish without invoking stale callbacks.
      let countBeforeDismantle = reportedRects.count
      view.selectedRange = NSRange(location: text.utf16.count, length: 0)
      coordinator.textViewDidChangeSelection(view)
      ComposerTextEditor.dismantleUIView(view, coordinator: coordinator)
      await coordinator.waitForPendingCaretPublish()
      await Task.yield()
      await Task.yield()
      #expect(reportedRects.count == countBeforeDismantle)
    }

    @Test func longTextStylesOffMainThreadAndAppliesTailPlainAppendIncrementally() async throws {
      let body =
        String(repeating: "普通中文测试 😀 https://example.org/a/1/ @alice #Swift $AAPL ", count: 90)
      #expect(body.utf8.count > ComposerTextStyling.asynchronousUTF8Threshold)

      let started = TestEvents<Bool>()
      let gate = TestSuspension()
      let analyzerCalls = Mutex(0)

      let editor = ComposerTextEditor(
        text: .constant(body), selection: .constant(TextOffsets(0, 0)),
        isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      coordinator.styleAnalyzer = { snapshot in
        let count = analyzerCalls.withLock { value -> Int in
          value += 1
          return value
        }
        started.send(currentThreadIsMain())
        if count == 1 { try await gate.wait() }
        return ComposerTextStyling.analyze(snapshot)
      }

      let view = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.tintColor = .systemBlue
      view.text = body
      coordinator.style(view)

      let ranOnMain = try await started.next()
      #expect(!ranOnMain)
      gate.release()
      await coordinator.waitForPendingStyling()

      let nsBody = body as NSString
      let urlRange = nsBody.range(of: "https://example.org/a/1/")
      let mentionRange = nsBody.range(of: "@alice")
      let hashtagRange = nsBody.range(of: "#Swift")
      let cashtagRange = nsBody.range(of: "$AAPL")
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: urlRange.location, effectiveRange: nil) as? UIColor == .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: mentionRange.location, effectiveRange: nil) as? UIColor
          == .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: hashtagRange.location, effectiveRange: nil) as? UIColor
          == .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: cashtagRange.location, effectiveRange: nil) as? UIColor
          == .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
          == .label)
      #expect(
        unsafe view.textStorage.attribute(.link, at: urlRange.location, effectiveRange: nil) == nil)
      #expect(analyzerCalls.withLock { $0 } == 1)

      // Tail plain-character append hits the incremental fast path with zero background re-scan.
      let appendStart = view.textStorage.length
      view.textStorage.replaceCharacters(
        in: NSRange(location: appendStart, length: 0), with: "plain")
      coordinator.style(view)
      #expect(analyzerCalls.withLock { $0 } == 1)
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: appendStart, effectiveRange: nil)
          as? UIColor == .label)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: mentionRange.location, effectiveRange: nil) as? UIColor
          == .systemBlue)

      // Tail entity append triggers background analysis and tints only the new entity.
      let entityAppendStart = view.textStorage.length
      view.textStorage.replaceCharacters(
        in: NSRange(location: entityAppendStart, length: 0), with: " @reader")
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      #expect(analyzerCalls.withLock { $0 } == 2)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: entityAppendStart + 1, effectiveRange: nil) as? UIColor
          == .systemBlue)

      // Deleting `@` clears the broken entity's tint back to `.label`.
      view.textStorage.replaceCharacters(
        in: NSRange(location: entityAppendStart + 1, length: 1), with: "")
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      #expect(analyzerCalls.withLock { $0 } == 3)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: entityAppendStart + 1, effectiveRange: nil) as? UIColor == .label)
    }

    @Test
    func longTextGuardsStaleNFCVariantMarkedTextRTLStyleChangesDismantleAndShortFastPath()
      async throws
    {
      let backgroundCalls = Mutex(0)
      let editor = ComposerTextEditor(
        text: .constant(""), selection: .constant(TextOffsets(0, 0)), isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      let view = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.tintColor = .systemBlue

      // 1. Short text at the exact 4096 UTF-8 boundary stays synchronous with zero background calls.
      coordinator.styleAnalyzer = { snapshot in
        backgroundCalls.withLock { $0 += 1 }
        return ComposerTextStyling.analyze(snapshot)
      }
      let boundaryText =
        String(repeating: "a", count: ComposerTextStyling.asynchronousUTF8Threshold - 7) + " @alice"
      #expect(boundaryText.utf8.count == ComposerTextStyling.asynchronousUTF8Threshold)
      view.text = boundaryText
      coordinator.style(view)
      #expect(backgroundCalls.withLock { $0 } == 0)
      let boundaryMention = (boundaryText as NSString).range(of: "@alice").location
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: boundaryMention, effectiveRange: nil) as? UIColor == .systemBlue)

      // 2. Canonically equal NFC/NFD strings with different UTF-16 ranges never cross-apply.
      let pad = String(repeating: "abcdefgh ", count: 520)
      let nfdText = "e\u{0301} " + pad + "@alice"
      let nfcText = "\u{00E9} " + pad + "@alice"
      #expect(nfdText == nfcText)
      #expect(nfdText.utf16.count != nfcText.utf16.count)

      let nfdStarted = TestEvents<Void>()
      let nfdGate = TestSuspension()
      coordinator.styleAnalyzer = { snapshot in
        nfdStarted.send(())
        try await nfdGate.wait()
        return ComposerTextStyling.analyze(snapshot)
      }
      view.text = nfdText
      coordinator.style(view)
      try await nfdStarted.next()

      // Swap to NFC while NFD analysis is still in flight; stale NFD result must be discarded.
      view.text = nfcText
      nfdGate.release()
      await coordinator.waitForPendingStyling()
      let nfcMentionStart = (nfcText as NSString).range(of: "@alice").location
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart, effectiveRange: nil) as? UIColor != .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart + 1, effectiveRange: nil) as? UIColor
          != .systemBlue)

      coordinator.styleAnalyzer = { ComposerTextStyling.analyze($0) }
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart - 1, effectiveRange: nil) as? UIColor == .label)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart, effectiveRange: nil) as? UIColor == .systemBlue)

      // 3. Theme tint, font and line-spacing changes reapply cleanly without unnecessary re-scans.
      let tintScanCount = Mutex(0)
      coordinator.styleAnalyzer = { snapshot in
        tintScanCount.withLock { $0 += 1 }
        return ComposerTextStyling.analyze(snapshot)
      }
      view.tintColor = .systemGreen
      coordinator.style(view)
      #expect(tintScanCount.withLock { $0 } == 0)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart, effectiveRange: nil) as? UIColor == .systemGreen)
      let nfcPlan = ComposerTextStyling.analyze(nfcText)
      let largerFont = ComposerTextEditor.font(.accessibility2)
      let layoutChanged = ComposerTextStyling.applyPlanDifferentially(
        nfcPlan, to: view.textStorage, font: largerFont, tint: .systemGreen, spacing: 6)
      #expect(layoutChanged)
      #expect(
        unsafe view.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
          == largerFont)
      let updatedParagraph =
        unsafe view.textStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
        as? NSParagraphStyle
      #expect(updatedParagraph?.lineSpacing == 6)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: nfcMentionStart, effectiveRange: nil) as? UIColor == .systemGreen)
      #expect(
        !ComposerTextStyling.applyPlanDifferentially(
          nfcPlan, to: view.textStorage, font: largerFont, tint: .systemGreen, spacing: 6))

      // 4. Marked text survives an in-flight background completion untouched.
      let markedStarted = TestEvents<Void>()
      let markedGate = TestSuspension()
      coordinator.styleAnalyzer = { snapshot in
        markedStarted.send(())
        try await markedGate.wait()
        return ComposerTextStyling.analyze(snapshot)
      }
      let imeLong = String(repeating: "中文输入法测试 ", count: 300) + "@reader"
      view.text = imeLong
      coordinator.style(view)
      try await markedStarted.next()

      view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
      view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
      let marked = try #require(view.markedTextRange)
      let markedRange = NSRange(
        location: view.offset(from: view.beginningOfDocument, to: marked.start),
        length: view.offset(from: marked.start, to: marked.end))
      view.textStorage.addAttribute(
        .foregroundColor, value: UIColor.systemPurple, range: markedRange)
      let markedBefore = NSAttributedString(attributedString: view.attributedText)
      markedGate.release()
      await coordinator.waitForPendingStyling()
      #expect(view.markedTextRange != nil)
      #expect(view.attributedText.isEqual(to: markedBefore))

      view.setMarkedText("你好", selectedRange: NSRange(location: 2, length: 0))
      view.unmarkText()
      coordinator.styleAnalyzer = { ComposerTextStyling.analyze($0) }
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      let readerStart = ((view.text ?? "") as NSString).range(of: "@reader").location
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: readerStart, effectiveRange: nil)
          as? UIColor == .systemGreen)

      // 5. RTL paragraph direction applies per paragraph and resets to `.natural` when RTL is removed.
      let ltrParagraph = String(repeating: "English paragraph text. ", count: 200)
      let rtlParagraph = "مرحبا بالعالم @alice"
      let mixedText = ltrParagraph + "\n" + rtlParagraph
      view.text = mixedText
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      let rtlStart = (ltrParagraph as NSString).length + 1
      let ltrStyle =
        unsafe view.textStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
        as? NSParagraphStyle
      let rtlStyle =
        unsafe view.textStorage.attribute(.paragraphStyle, at: rtlStart, effectiveRange: nil)
        as? NSParagraphStyle
      #expect(ltrStyle?.baseWritingDirection == .leftToRight)
      #expect(rtlStyle?.baseWritingDirection == .rightToLeft)

      view.textStorage.replaceCharacters(
        in: NSRange(
          location: (ltrParagraph as NSString).length,
          length: (rtlParagraph as NSString).length + 1),
        with: "")
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      let resetStyle =
        unsafe view.textStorage.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
        as? NSParagraphStyle
      #expect(resetStyle?.baseWritingDirection == .natural)

      // 6. Dismantling cancels in-flight background styling and leaves no residual mutations.
      let dismantleStarted = TestEvents<Void>()
      let dismantleGate = TestSuspension()
      coordinator.styleAnalyzer = { snapshot in
        dismantleStarted.send(())
        try await dismantleGate.wait()
        return ComposerTextStyling.analyze(snapshot)
      }
      let closingText = String(repeating: "Closing long draft ", count: 260) + "@closing"
      view.text = closingText
      coordinator.style(view)
      try await dismantleStarted.next()
      ComposerTextEditor.dismantleUIView(view, coordinator: coordinator)
      dismantleGate.release()
      await coordinator.waitForPendingStyling()
      let closingMention = (closingText as NSString).range(of: "@closing").location
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: closingMention, effectiveRange: nil)
          as? UIColor == .label)
    }

    @Test func incrementalStylingMatchesFullRenderingAcrossEntityAndDirectionBoundaries() async {
      let editor = ComposerTextEditor(
        text: .constant(""), selection: .constant(TextOffsets(0, 0)), isComposing: .constant(false))
      let coordinator = editor.makeCoordinator()
      let view = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.tintColor = .systemBlue
      view.text = String(repeating: "A mixed line of text with #Swift and @reader\n", count: 96)
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      defer { ComposerTextEditor.dismantleUIView(view, coordinator: coordinator) }
      let storage = view.textStorage
      let font = ComposerTextEditor.font(.large)
      // A standalone NSTextStorage substitutes fallback fonts differently from UITextView.
      // Use the same text system on both sides and apply the full plan after every edit.
      let referenceView = UITextView(frame: view.frame)
      for suffix in [
        "Hello ", "中文", " #topic", "\u{301}", " and @person", "2", " ",
        "https://example.com/", "post", ".", " ", "👨🏽", "\u{200D}", "👩🏻",
        "\nالعربية ", "hello", " #عنوان", "\r", "\n", "…", "ع", "\u{2029}",
        "More text", " $AAPL", "2", " end",
      ] {
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: suffix)
        coordinator.style(view)
        await coordinator.waitForPendingStyling()
        let text = storage.string
        let reference = referenceView.textStorage
        reference.setAttributedString(storage)
        let spacing = ReadingLineHeight.standard.spacing(size: Double(font.pointSize), text: text)
        ComposerTextStyling.applyFullPlan(
          ComposerTextStyling.analyze(text), to: reference, font: font, tint: .systemBlue,
          spacing: CGFloat(spacing))
        let identical = storage.isEqual(to: reference)
        #expect(identical, "Unexpected styling after suffix \(suffix.debugDescription)")
      }
    }

    @Test func plainAppendAndIMECommitAvoidRedundantStorageAttributeInvalidations() async {
      let body = String(repeating: "普通中文测试 😀 https://example.org/a/1/ @alice ", count: 95)
      #expect(body.utf8.count > ComposerTextStyling.asynchronousUTF8Threshold)
      let editor = ComposerTextEditor(
        text: .constant(body), selection: .constant(TextOffsets(0, 0)),
        isComposing: .constant(false)
      )
      let coordinator = editor.makeCoordinator()
      let view = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.tintColor = .systemBlue
      view.text = body
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      defer { ComposerTextEditor.dismantleUIView(view, coordinator: coordinator) }

      let recorder = StorageEditRecorder()
      recorder.observe(view.textStorage)
      defer { recorder.stop() }

      // Long-text plain tail append with matching attributes performs zero storage attribute edits.
      let tailStart = view.textStorage.length
      view.textStorage.replaceCharacters(in: NSRange(location: tailStart, length: 0), with: "x")
      recorder.attributeEdits.removeAll()
      coordinator.style(view)
      #expect(recorder.attributeEdits.isEmpty)

      // Plain space appended immediately after a tinted entity still clears inherited tint.
      let entityStart = view.textStorage.length
      view.textStorage.replaceCharacters(
        in: NSRange(location: entityStart, length: 0), with: " @bob")
      coordinator.style(view)
      await coordinator.waitForPendingStyling()
      let spaceLocation = view.textStorage.length
      view.textStorage.replaceCharacters(
        in: NSRange(location: spaceLocation, length: 0), with: " ")
      recorder.attributeEdits.removeAll()
      coordinator.style(view)
      #expect(!recorder.attributeEdits.isEmpty)
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: spaceLocation, effectiveRange: nil)
          as? UIColor == .label)

      // IME composition and commit in long text never wipes full-document attributes or tints.
      let aliceLocation = ((view.text ?? "") as NSString).range(of: "@alice").location
      view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
      view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
      coordinator.textViewDidChange(view)
      coordinator.style(view)
      view.setMarkedText("你好", selectedRange: NSRange(location: 2, length: 0))
      view.unmarkText()
      recorder.attributeEdits.removeAll()
      coordinator.style(view)
      #expect(recorder.attributeEdits.isEmpty)
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: aliceLocation, effectiveRange: nil)
          as? UIColor == .systemBlue)
      await coordinator.waitForPendingStyling()
      #expect(
        unsafe view.textStorage.attribute(.foregroundColor, at: aliceLocation, effectiveRange: nil)
          as? UIColor == .systemBlue)
      #expect(
        unsafe view.textStorage.attribute(
          .foregroundColor, at: view.textStorage.length - 1, effectiveRange: nil) as? UIColor
          == .label)

      // Short-text plain append also skips redundant storage attribute writes when unchanged.
      let shortCoordinator = ComposerTextEditor(
        text: .constant("Hello @alice "), selection: .constant(TextOffsets(0, 0)),
        isComposing: .constant(false)
      ).makeCoordinator()
      let shortView = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      shortView.tintColor = .systemBlue
      shortView.text = "Hello @alice "
      shortCoordinator.style(shortView)
      defer { ComposerTextEditor.dismantleUIView(shortView, coordinator: shortCoordinator) }
      let shortRecorder = StorageEditRecorder()
      shortRecorder.observe(shortView.textStorage)
      defer { shortRecorder.stop() }
      shortView.textStorage.replaceCharacters(
        in: NSRange(location: shortView.textStorage.length, length: 0), with: "w")
      shortRecorder.attributeEdits.removeAll()
      shortCoordinator.style(shortView)
      #expect(shortRecorder.attributeEdits.isEmpty)
    }

    @Test func sizerShortCircuitsWhenIMEMarkedTextIsAfterPrefixAndFallsBackInsidePrefix() throws {
      let sizer = ComposerTextSizer()
      let view = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 180))
      view.textContainer.lineFragmentPadding = 0
      let font = ComposerTextEditor.font(.large)
      view.font = font
      let text = String(repeating: "中文输入法测试内容 ", count: 200)
      view.attributedText = NSAttributedString(
        string: text, attributes: [.font: font, .foregroundColor: UIColor.label])

      let initial = sizer.measure(view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      #expect(initial.usedPrefixShortCircuit && initial.isScrollEnabled && initial.height == 180)

      view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
      view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
      let markedBefore = try #require(view.markedTextRange)
      let startBefore = view.offset(from: view.beginningOfDocument, to: markedBefore.start)
      let endBefore = view.offset(from: view.beginningOfDocument, to: markedBefore.end)
      let selectionBefore = view.selectedRange

      let tailComposing = sizer.measure(
        view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      let markedAfter = try #require(view.markedTextRange)
      #expect(tailComposing.usedPrefixShortCircuit)
      #expect(tailComposing.height == 180 && tailComposing.isScrollEnabled)
      #expect(view.offset(from: view.beginningOfDocument, to: markedAfter.start) == startBefore)
      #expect(view.offset(from: view.beginningOfDocument, to: markedAfter.end) == endBefore)
      #expect(view.selectedRange == selectionBefore)

      view.unmarkText()
      view.selectedRange = NSRange(location: 4, length: 0)
      view.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
      let headComposing = sizer.measure(
        view, width: 280, maximumHeight: 180, dynamicTypeSize: .large)
      #expect(!headComposing.usedPrefixShortCircuit)
      #expect(headComposing.height == 180 && headComposing.isScrollEnabled)
    }
  }
#endif

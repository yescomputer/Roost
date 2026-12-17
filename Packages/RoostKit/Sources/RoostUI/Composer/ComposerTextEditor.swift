#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostText
  import SwiftUI
  import UIKit
  import UniformTypeIdentifiers

  private final class ComposerNativeTextView: UITextView {
    var attached: ((UITextView) -> Void)?
    var layoutUpdated: ((UITextView) -> Void)?
    private var previousSize = CGSize.zero
    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil { attached?(self) }
    }
    override func layoutSubviews() {
      super.layoutSubviews()
      if bounds.size != previousSize {
        previousSize = bounds.size
        if isFirstResponder { scrollRangeToVisible(selectedRange) }
      }
      layoutUpdated?(self)
    }
  }

  /// Explicit editing intent, distinct from a delayed echo of native input through SwiftUI.
  struct ComposerEditorReplacement {
    let id = UUID()
    let text: String
    let selection: TextOffsets
    /// Keeps focus on the editor and scrolls the new insertion point into view (e.g. after
    /// completing a mention or hashtag).
    var restoreFocus: Bool = false
  }

  /// A plain-text editor with display-only entity colors. Attribute updates preserve the text,
  /// selection and native editing machinery; marked text is left entirely to the keyboard.
  @MainActor
  struct ComposerTextEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: TextOffsets
    @Binding var isComposing: Bool
    var replacement: ComposerEditorReplacement? = nil
    var focusChanged: ((Bool) -> Void)? = nil
    var tracksCaret: Bool = true
    var caretTrackingToken: UInt64 = 0
    var caretRectChanged: ((CGRect?) -> Void)? = nil
    var maximumHeight: CGFloat? = nil
    var canImportImages: (() -> Bool)? = nil
    var onImportImages: (([NSItemProvider]) -> Void)? = nil
    /// The post editor takes the keyboard when it first appears; a thread's parts do not, since
    /// only one of several editors can.
    var focusesOnAppear = true
    /// Raised to move the keyboard into this editor, now or as soon as it is on screen.
    var focusRequest: UInt64 = 0
    var identifier = "composer-text"
    @Environment(\.isEnabled) private var enabled
    @Environment(\.readingDisplay.typography) private var typography
    @Environment(\.readingDisplay.lineHeight) private var lineHeight

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
      let view = ComposerNativeTextView()
      view.attached = { [weak coordinator = context.coordinator] view in
        coordinator?.focusFirstPresentation(view)
      }
      view.layoutUpdated = { [weak coordinator = context.coordinator] view in
        coordinator?.handleLayoutUpdate(view)
      }
      view.isEditable = enabled
      view.backgroundColor = .clear
      // Text starts at the column's edge, like the avatar, media and poll around it.
      view.textContainer.lineFragmentPadding = 0
      // The post text size: Dynamic Type times the in-app size, as the post will read.
      view.font = Self.font(typography.bodySize)
      view.adjustsFontForContentSizeCategory = false
      view.allowsEditingTextAttributes = false
      view.text = text
      if TextCoordinates.utf16(selection, in: text, unit: .utf16) != nil {
        view.selectedRange = NSRange(location: selection.start, length: selection.length)
      }
      view.delegate = context.coordinator
      context.coordinator.installImagePasteHandler(on: view)
      view.accessibilityIdentifier = identifier
      context.coordinator.style(view)
      return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
      _ = typography
      _ = lineHeight
      let coordinator = context.coordinator
      coordinator.parent = self
      coordinator.update(view, enabled: enabled)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize?
    {
      guard let maximumHeight, let width = proposal.width, width > 0 else { return nil }
      let measured = context.coordinator.sizer.measure(
        uiView, width: width, maximumHeight: maximumHeight,
        bodySize: context.environment.readingDisplay.typography.bodySize)
      if uiView.isScrollEnabled != measured.isScrollEnabled {
        uiView.isScrollEnabled = measured.isScrollEnabled
      }
      return CGSize(width: width, height: measured.height)
    }
    /// The editor writes at the post text size (`ReadingTypography.bodySize`), so a draft reads
    /// as large as the post it becomes.
    static func font(_ size: CGFloat) -> UIFont { .systemFont(ofSize: size) }
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
      coordinator.tearDown()
      view.delegate = nil
      view.pasteDelegate = nil
      view.textDropDelegate = nil
      view.pasteConfiguration = nil
      (view as? ComposerNativeTextView)?.attached = nil
      (view as? ComposerNativeTextView)?.layoutUpdated = nil
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
      private enum PendingStorageEdit: Equatable {
        case clean
        case tailAppend(fromUTF16: Int, currentUTF16: Int)
        case localEdit
        case needsFullBaseSync
      }

      private struct CaretQuerySignature: Equatable {
        let textLength: Int
        let selectedRange: NSRange
        let contentOffset: CGPoint
        let boundsSize: CGSize
      }

      var parent: ComposerTextEditor
      let sizer = ComposerTextSizer()
      var applying = false
      var styleAnalyzer: (@Sendable (String) async throws -> ComposerTextStylePlan)?
      private var applyingStyleAttributes = false
      private var isTornDown = false
      private var focusedOnce = false
      private var handledFocusRequest: UInt64 = 0
      private var appliedReplacement: UUID?
      private weak var observedView: UITextView?
      private var observedStorageID: ObjectIdentifier?
      private var trackedStorageLength = 0
      private var pendingEdit: PendingStorageEdit = .needsFullBaseSync
      private var styledText: String?
      private var styledPlan: ComposerTextStylePlan?
      private var styledComplete = false
      private var styledFont: UIFont?
      private var styledTint: UIColor?
      private var styledSpacing: CGFloat?
      private var styledLineHeight: ReadingLineHeight?
      private var appliedBaseFont: UIFont?
      private var appliedBaseSpacing: CGFloat?
      private var stylingGeneration: UInt64 = 0
      private var stylingTask: Task<Void, Never>?
      private var pendingSnapshotText: String?
      private var activeCaretTrackingToken: UInt64?
      private var lastCaret: ComposerCaretTracking.Measurement = .pending
      private var caretPublishTask: Task<Void, Never>?
      private var lastCaretQuery: CaretQuerySignature?
      private var imagePasteHandler: ComposeImagePasteHandler?
      init(_ parent: ComposerTextEditor) {
        self.parent = parent
        appliedReplacement = parent.replacement?.id
      }
      deinit {
        caretPublishTask?.cancel()
        stylingTask?.cancel()
      }
      private var isTrackingCaret: Bool {
        !isTornDown && parent.tracksCaret && parent.caretRectChanged != nil
      }
      func tearDown() {
        isTornDown = true
        sizer.reset()
        stopCaretTracking()
        cancelPendingStyling()
        NotificationCenter.default.removeObserver(
          self, name: NSTextStorage.didProcessEditingNotification, object: nil)
        observedStorageID = nil
        observedView = nil
      }
      func waitForPendingStyling() async {
        await stylingTask?.value
      }
      func waitForPendingCaretPublish() async {
        await caretPublishTask?.value
      }
      func installImagePasteHandler(on view: UITextView) {
        guard parent.onImportImages != nil else { return }
        let configuration = UIPasteConfiguration(forAccepting: NSString.self)
        configuration.addAcceptableTypeIdentifiers([UTType.image.identifier])
        view.pasteConfiguration = configuration
        let handler = ComposeImagePasteHandler(
          canImport: { [weak self] in
            guard let self else { return false }
            return self.parent.enabled && (self.parent.canImportImages?() ?? true)
          },
          onImages: { [weak self] providers in
            self?.parent.onImportImages?(providers)
          })
        imagePasteHandler = handler
        view.pasteDelegate = handler
        view.textDropDelegate = handler
      }
      func update(_ view: UITextView, enabled: Bool) {
        guard !isTornDown else { return }
        attachStorageObserverIfNeeded(to: view)
        if view.isEditable != enabled { view.isEditable = enabled }
        guard view.markedTextRange == nil else {
          markComposingEdit()
          publishCaretRect(view)
          return
        }
        applying = true
        defer { applying = false }
        var didReplace = false
        var scrollSelection: NSRange?
        // Bindings publish native text and caret positions. Their SwiftUI render can lag
        // behind several input events, so neither is an instruction to replay it into UIKit.
        // Initial values are installed in makeUIView; deliberate edits carry an explicit ID.
        if let edit = parent.replacement, edit.id != appliedReplacement,
          TextCoordinates.utf16(edit.selection, in: edit.text, unit: .utf16) != nil
        {
          didReplace = true
          if edit.restoreFocus, !view.isFirstResponder, enabled, view.window != nil {
            _ = view.becomeFirstResponder()
          }
          if !ComposerTextStyling.sameCodeUnits(view.text ?? "", edit.text) {
            if let range = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) {
              view.replace(range, withText: edit.text)
            }
            if !ComposerTextStyling.sameCodeUnits(view.text ?? "", edit.text) {
              view.text = edit.text
            }
            pendingEdit = .needsFullBaseSync
            styledComplete = false
            cancelPendingStyling()
          }
          let selected = NSRange(location: edit.selection.start, length: edit.selection.length)
          if view.selectedRange != selected { view.selectedRange = selected }
          if edit.restoreFocus { scrollSelection = selected }
          appliedReplacement = edit.id
        }
        if parent.focusRequest != 0, parent.focusRequest != handledFocusRequest, enabled,
          view.window != nil
        {
          handledFocusRequest = parent.focusRequest
          // Not inside SwiftUI's update: taking focus reports it back to the view's state.
          Task { @MainActor [weak view] in
            guard let view, !view.isFirstResponder, view.window != nil else { return }
            _ = view.becomeFirstResponder()
          }
        }
        if !styleIsCurrent(in: view),
          ComposerTextStyling.sameCodeUnits(view.text ?? "", parent.text)
        {
          style(view)
        }
        if let scrollSelection { view.scrollRangeToVisible(scrollSelection) }
        publishCaretRect(view, force: didReplace)
      }
      func textViewDidBeginEditing(_ textView: UITextView) {
        parent.focusChanged?(true)
        if isTrackingCaret {
          lastCaretQuery = nil
          publishCaretRect(textView)
        }
      }
      func textViewDidEndEditing(_ textView: UITextView) { parent.focusChanged?(false) }
      func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard isTrackingCaret, let textView = scrollView as? UITextView else { return }
        publishCaretRect(textView)
      }
      func handleLayoutUpdate(_ view: UITextView) {
        guard isTrackingCaret else { return }
        lastCaretQuery = nil
        publishCaretRect(view)
      }
      func focusFirstPresentation(_ view: UITextView) {
        guard parent.enabled, view.window != nil else { return }
        if parent.focusRequest != 0, parent.focusRequest != handledFocusRequest {
          handledFocusRequest = parent.focusRequest
          focusedOnce = true
          Task { @MainActor [weak view] in
            guard let view, !view.isFirstResponder, view.window != nil else { return }
            _ = view.becomeFirstResponder()
          }
          return
        }
        guard parent.focusesOnAppear, !focusedOnce,
          view.window?.windowScene?.activationState == .foregroundActive
        else { return }
        focusedOnce = view.becomeFirstResponder()
      }
      func textViewDidChange(_ textView: UITextView) {
        guard !applying else { return }
        let text = textView.text ?? ""
        if !ComposerTextStyling.sameCodeUnits(parent.text, text) { parent.text = text }
        lastCaretQuery = nil
        publishSelection(textView)
      }
      func textViewDidChangeSelection(_ textView: UITextView) {
        guard !applying else { return }
        publishSelection(textView)
      }
      private func publishSelection(_ view: UITextView) {
        let range = view.selectedRange
        if range.location != NSNotFound, range.length <= Int.max - range.location {
          let selection = TextOffsets(range.location, range.location + range.length)
          if parent.selection != selection { parent.selection = selection }
        }
        let composing = view.markedTextRange != nil
        if parent.isComposing != composing { parent.isComposing = composing }
        if composing { markComposingEdit() }
        if isTrackingCaret { publishCaretRect(view) }
      }
      private func stopCaretTracking() {
        activeCaretTrackingToken = nil
        lastCaret = .pending
        lastCaretQuery = nil
        caretPublishTask?.cancel()
        caretPublishTask = nil
      }

      func publishCaretRect(_ view: UITextView, force: Bool = false) {
        guard isTrackingCaret else {
          if activeCaretTrackingToken != nil { stopCaretTracking() }
          return
        }
        if activeCaretTrackingToken != parent.caretTrackingToken {
          stopCaretTracking()
          activeCaretTrackingToken = parent.caretTrackingToken
        }
        let signature = CaretQuerySignature(
          textLength: view.textStorage.length,
          selectedRange: view.selectedRange,
          contentOffset: view.contentOffset,
          boundsSize: view.bounds.size)
        if !force && lastCaretQuery == signature { return }
        lastCaretQuery = signature

        guard let position = view.selectedTextRange?.end else {
          scheduleCaretReport(nil)
          return
        }
        let raw = view.caretRect(for: position)
        guard raw.origin.x.isFinite, raw.origin.y.isFinite, raw.size.height.isFinite,
          raw.size.height > 0
        else {
          lastCaretQuery = nil
          scheduleCaretReport(nil)
          return
        }
        let visible = CGRect(
          x: raw.minX - view.contentOffset.x,
          y: raw.minY - view.contentOffset.y,
          width: max(1, raw.width),
          height: raw.height)
        scheduleCaretReport(visible)
      }

      private func scheduleCaretReport(_ next: CGRect?) {
        if case .resolved(let previous) = lastCaret,
          ComposerCaretTracking.rectsClose(previous, next)
        {
          return
        }
        lastCaret = .resolved(next)
        let token = parent.caretTrackingToken
        caretPublishTask?.cancel()
        caretPublishTask = Task { @MainActor [weak self] in
          guard let self, !Task.isCancelled, self.isTrackingCaret,
            self.parent.caretTrackingToken == token
          else { return }
          self.caretPublishTask = nil
          self.parent.caretRectChanged?(next)
        }
      }
      // Every change to the native storage invalidates the completed style. When SwiftUI
      // only updates selection or focus we can avoid bridging and comparing the full string.
      private func styleIsCurrent(in view: UITextView) -> Bool {
        guard styledComplete, pendingEdit == .clean, observedView === view,
          styledLineHeight == parent.lineHeight, styledTint == view.tintColor,
          let font = styledFont
        else { return false }
        return view.font == font && ComposerTextEditor.font(parent.typography.bodySize) == font
      }

      func style(_ view: UITextView) {
        guard !isTornDown else { return }
        attachStorageObserverIfNeeded(to: view)
        guard view.markedTextRange == nil else {
          markComposingEdit()
          return
        }
        guard !styleIsCurrent(in: view) else { return }
        let previous = applying
        applying = true
        defer { applying = previous }
        let text = view.text ?? ""
        // The size comes from SwiftUI's environment: when the text size changes with the editor
        // open, SwiftUI measures before UIKit has given the view its new traits, and a font
        // from those traits left the editor one old line tall under larger text.
        let font = ComposerTextEditor.font(parent.typography.bodySize)
        if view.font != font { view.font = font }
        let tint = view.tintColor ?? UIColor.systemBlue
        // The editor uses the reading line spacing, so a draft looks as it will read.
        let spacing = CGFloat(
          parent.lineHeight.spacing(size: Double(font.pointSize), text: text))
        let storage = view.textStorage

        if text.utf8.count <= ComposerTextStyling.asynchronousUTF8Threshold {
          cancelPendingStyling()
          if styledComplete, pendingEdit == .clean,
            let previousText = styledText,
            ComposerTextStyling.sameCodeUnits(previousText, text),
            styledFont == font, styledTint == tint, styledSpacing == spacing
          {
            return
          }
          let plan = ComposerTextStyling.analyze(text)
          applyCompletedPlan(plan, text: text, to: view, font: font, tint: tint, spacing: spacing)
          return
        }

        if styledComplete, pendingEdit == .clean,
          let previousText = styledText, let plan = styledPlan,
          plan.utf16Length == storage.length,
          ComposerTextStyling.sameCodeUnits(previousText, text)
        {
          guard styledFont != font || styledTint != tint || styledSpacing != spacing else { return }
          applyCompletedPlan(plan, text: text, to: view, font: font, tint: tint, spacing: spacing)
          return
        }

        if styledComplete,
          case .tailAppend(let fromUTF16, let currentUTF16) = pendingEdit,
          let previousText = styledText, var plan = styledPlan,
          fromUTF16 == plan.utf16Length,
          currentUTF16 == storage.length,
          styledFont == font, styledTint == tint, styledSpacing == spacing,
          let tailDirection = ComposerTextStyling.tailPlainAppendDirection(
            previousText: previousText, newText: text, previousPlan: plan,
            appendedUTF16Count: currentUTF16 - fromUTF16)
        {
          plan.utf16Length = currentUTF16
          if plan.hasRightToLeft, let lastIndex = plan.paragraphs.indices.last {
            let last = plan.paragraphs[lastIndex]
            plan.paragraphs[lastIndex] = ParagraphDirectionSpan(
              utf16Range: TextOffsets(last.utf16Range.start, currentUTF16),
              direction: last.direction)
          }
          applyCompletedPlan(
            plan, text: text, to: view, font: font, tint: tint, spacing: spacing,
            plainTailStart: fromUTF16, direction: tailDirection)
          return
        }

        if pendingEdit == .needsFullBaseSync {
          if storage.length > 0 {
            let baseAttributes = ComposerTextStyling.baseAttributes(font: font, spacing: spacing)
            applyingStyleAttributes = true
            storage.beginEditing()
            storage.addAttributes(
              baseAttributes, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
            applyingStyleAttributes = false
          }
          appliedBaseFont = font
          appliedBaseSpacing = spacing
          pendingEdit = .clean
          lastCaretQuery = nil
        } else if appliedBaseFont != font || appliedBaseSpacing != spacing {
          if storage.length > 0 {
            applyingStyleAttributes = true
            storage.beginEditing()
            if appliedBaseFont != font {
              storage.addAttribute(
                .font, value: font, range: NSRange(location: 0, length: storage.length))
            }
            if appliedBaseSpacing != spacing, styledPlan?.hasRightToLeft != true {
              storage.addAttribute(
                .paragraphStyle,
                value: ComposerTextStyling.paragraphStyle(direction: .natural, spacing: spacing),
                range: NSRange(location: 0, length: storage.length))
            }
            storage.endEditing()
            applyingStyleAttributes = false
          }
          appliedBaseFont = font
          appliedBaseSpacing = spacing
          lastCaretQuery = nil
        }
        Self.syncTypingAttributesIfNeeded(on: view, font: font, spacing: spacing)
        styledComplete = false

        if stylingTask != nil, let snapshot = pendingSnapshotText,
          ComposerTextStyling.sameCodeUnits(snapshot, text)
        {
          return
        }
        scheduleLongTextStyling(for: text, in: view)
      }
      private func scheduleLongTextStyling(for snapshotText: String, in view: UITextView) {
        cancelPendingStyling()
        let generation = stylingGeneration
        pendingSnapshotText = snapshotText
        observedView = view
        let analyzer = styleAnalyzer ?? ComposerTextStyling.defaultAnalyze
        stylingTask = Task { @MainActor [weak self] in
          let plan: ComposerTextStylePlan
          do {
            plan = try await ComposerTextStyling.prepareInBackground(
              text: snapshotText, using: analyzer)
          } catch {
            if let self, self.stylingGeneration == generation {
              self.stylingTask = nil
              self.pendingSnapshotText = nil
            }
            return
          }
          guard let self, !Task.isCancelled, !self.isTornDown, self.stylingGeneration == generation
          else { return }
          self.stylingTask = nil
          self.pendingSnapshotText = nil
          guard let view = self.observedView, view.markedTextRange == nil else {
            self.markComposingEdit()
            return
          }
          let currentText = view.text ?? ""
          let storage = view.textStorage
          guard storage.length == plan.utf16Length,
            ComposerTextStyling.sameCodeUnits(currentText, snapshotText)
          else { return }

          let previous = self.applying
          self.applying = true
          defer { self.applying = previous }

          let font = ComposerTextEditor.font(self.parent.typography.bodySize)
          if view.font != font { view.font = font }
          let tint = view.tintColor ?? UIColor.systemBlue
          let spacing = CGFloat(
            self.parent.lineHeight.spacing(size: Double(font.pointSize), text: currentText))

          let layoutChanged = self.applyCompletedPlan(
            plan, text: currentText, to: view, font: font, tint: tint, spacing: spacing)
          if layoutChanged, self.isTrackingCaret {
            self.publishCaretRect(view, force: true)
          }
        }
      }
      @discardableResult
      private func applyCompletedPlan(
        _ plan: ComposerTextStylePlan, text: String, to view: UITextView, font: UIFont,
        tint: UIColor, spacing: CGFloat, plainTailStart: Int? = nil,
        direction: ParagraphWritingDirection = .natural
      ) -> Bool {
        let storage = view.textStorage
        applyingStyleAttributes = true
        let layoutChanged = ComposerTextStyling.applyPlanDifferentially(
          plan, to: storage, font: font, tint: tint, spacing: spacing,
          plainTailStart: plainTailStart)
        applyingStyleAttributes = false
        Self.syncTypingAttributesIfNeeded(
          on: view, font: font, spacing: spacing, direction: direction)
        recordCompletedStyle(
          text: text, plan: plan, font: font, tint: tint, spacing: spacing,
          storageLength: storage.length, layoutAffected: layoutChanged)
        return layoutChanged
      }
      private func markComposingEdit() {
        if pendingEdit != .needsFullBaseSync { pendingEdit = .localEdit }
        styledComplete = false
        cancelPendingStyling()
      }
      private static func syncTypingAttributesIfNeeded(
        on view: UITextView, font: UIFont, spacing: CGFloat,
        direction: ParagraphWritingDirection = .natural
      ) {
        let style = ComposerTextStyling.paragraphStyle(direction: direction, spacing: spacing)
        let current = view.typingAttributes
        guard
          current.count != 3 || (current[.font] as? UIFont) != font
            || (current[.foregroundColor] as? UIColor) != .label
            || (current[.paragraphStyle] as? NSParagraphStyle) != style
        else { return }
        view.typingAttributes = [
          .font: font, .foregroundColor: UIColor.label, .paragraphStyle: style,
        ]
      }
      private func cancelPendingStyling() {
        stylingGeneration &+= 1
        stylingTask?.cancel()
        stylingTask = nil
        pendingSnapshotText = nil
      }
      private func recordCompletedStyle(
        text: String, plan: ComposerTextStylePlan, font: UIFont, tint: UIColor, spacing: CGFloat,
        storageLength: Int, layoutAffected: Bool
      ) {
        styledText = text
        styledPlan = plan
        styledComplete = true
        styledFont = font
        styledTint = tint
        styledSpacing = spacing
        styledLineHeight = parent.lineHeight
        appliedBaseFont = font
        appliedBaseSpacing = spacing
        trackedStorageLength = storageLength
        pendingEdit = .clean
        if layoutAffected { lastCaretQuery = nil }
      }
      private func attachStorageObserverIfNeeded(to view: UITextView) {
        observedView = view
        let storage = view.textStorage
        let storageID = ObjectIdentifier(storage)
        guard observedStorageID != storageID else { return }
        NotificationCenter.default.removeObserver(
          self, name: NSTextStorage.didProcessEditingNotification, object: nil)
        NotificationCenter.default.addObserver(
          self, selector: #selector(textStorageDidProcessEditing(_:)),
          name: NSTextStorage.didProcessEditingNotification, object: storage)
        observedStorageID = storageID
        trackedStorageLength = storage.length
        pendingEdit = .needsFullBaseSync
        styledComplete = false
        styledPlan = nil
        styledText = nil
        appliedBaseFont = nil
        appliedBaseSpacing = nil
        lastCaretQuery = nil
        cancelPendingStyling()
      }
      @objc private func textStorageDidProcessEditing(_ notification: Notification) {
        guard !applyingStyleAttributes, !isTornDown,
          let storage = notification.object as? NSTextStorage,
          observedStorageID == ObjectIdentifier(storage)
        else { return }
        recordStorageEdit(storage)
      }
      private func recordStorageEdit(_ storage: NSTextStorage) {
        let previousLength = trackedStorageLength
        let newLength = storage.length
        trackedStorageLength = newLength
        if observedView?.markedTextRange != nil {
          markComposingEdit()
          return
        }
        let mask = storage.editedMask
        let range = storage.editedRange
        let delta = storage.changeInLength
        if mask.contains(.editedCharacters) {
          lastCaretQuery = nil
          if range.location == previousLength, delta > 0, range.length == delta,
            previousLength + delta == newLength
          {
            switch pendingEdit {
            case .clean:
              pendingEdit = .tailAppend(fromUTF16: previousLength, currentUTF16: newLength)
            case .tailAppend(let start, _):
              pendingEdit = .tailAppend(fromUTF16: start, currentUTF16: newLength)
            case .localEdit, .needsFullBaseSync:
              break
            }
          } else if range.location == 0 && range.length == newLength {
            pendingEdit = .needsFullBaseSync
            styledComplete = false
          } else {
            if pendingEdit != .needsFullBaseSync { pendingEdit = .localEdit }
            styledComplete = false
          }
        } else if mask.contains(.editedAttributes) {
          if pendingEdit != .needsFullBaseSync { pendingEdit = .localEdit }
          styledComplete = false
        }
      }
    }
  }

  nonisolated struct ComposerTextMeasurement: Sendable, Equatable {
    let height: CGFloat
    let isScrollEnabled: Bool
    let usedPrefixShortCircuit: Bool
  }

  /// Measures a composer text view, short-circuiting long drafts only when a composed-sequence-safe
  /// prefix already proves the full text exceeds `maximumHeight` with margin.
  @MainActor final class ComposerTextSizer {
    private struct LayoutConfiguration: Equatable {
      let viewID: ObjectIdentifier
      let width: CGFloat
      let line: CGFloat
      let font: UIFont?
      let textContainerInset: UIEdgeInsets
      let lineFragmentPadding: CGFloat
      let lineBreakMode: NSLineBreakMode
      let semanticContentAttribute: UISemanticContentAttribute
      let textAlignment: NSTextAlignment
      let legibilityWeight: UILegibilityWeight
    }

    private struct Overflow {
      let layout: LayoutConfiguration
      let prefix: NSAttributedString
      let height: CGFloat
    }

    private var probe: UITextView?
    private var overflow: Overflow?

    func reset() {
      overflow = nil
      probe = nil
    }

    func measure(
      _ view: UITextView, width: CGFloat, maximumHeight: CGFloat, bodySize: CGFloat
    ) -> ComposerTextMeasurement {
      // UIKit may still have the previous font when SwiftUI proposes a new text size.
      let environmentFont = ComposerTextEditor.font(bodySize)
      let line = ceil(
        environmentFont.lineHeight + view.textContainerInset.top + view.textContainerInset.bottom)
      let length = view.textStorage.length
      let size = CGSize(width: width, height: .greatestFiniteMagnitude)
      let prefixLimit =
        view.markedTextRange.map {
          max(0, view.offset(from: view.beginningOfDocument, to: $0.start))
        } ?? length
      if length >= 768, prefixLimit >= 512, width.isFinite, maximumHeight.isFinite,
        maximumHeight > 0, view.textContainer.maximumNumberOfLines == 0,
        view.textContainer.exclusionPaths.isEmpty,
        exceedsLimit(
          view, size: size, line: line, font: environmentFont, maximumHeight: maximumHeight,
          prefixLimit: prefixLimit)
      {
        return ComposerTextMeasurement(
          height: maximumHeight, isScrollEnabled: true, usedPrefixShortCircuit: true)
      }

      overflow = nil
      let natural = length == 0 ? line : view.sizeThatFits(size).height
      let height = min(maximumHeight, max(44, natural, line))
      return ComposerTextMeasurement(
        height: height, isScrollEnabled: natural > height, usedPrefixShortCircuit: false)
    }

    private func exceedsLimit(
      _ view: UITextView, size: CGSize, line: CGFloat, font: UIFont, maximumHeight: CGFloat,
      prefixLimit: Int
    ) -> Bool {
      let storage = view.textStorage
      // Do not rely on the last line of a truncated paragraph to decide overflow.
      let threshold =
        maximumHeight + max(44, ceil(max(font.lineHeight, view.font?.lineHeight ?? 0) * 2))
      let configuration = LayoutConfiguration(
        viewID: ObjectIdentifier(view),
        width: size.width,
        line: line,
        font: view.font,
        textContainerInset: view.textContainerInset,
        lineFragmentPadding: view.textContainer.lineFragmentPadding,
        lineBreakMode: view.textContainer.lineBreakMode,
        semanticContentAttribute: Self.resolvedSemanticContentAttribute(for: view),
        textAlignment: view.textAlignment,
        legibilityWeight: view.traitCollection.legibilityWeight)

      if let cached = overflow, configuration == cached.layout, cached.height > threshold,
        cached.prefix.length <= prefixLimit, cached.prefix.length < storage.length
      {
        let range = NSRange(location: 0, length: cached.prefix.length)
        if storage.mutableString.rangeOfComposedCharacterSequences(for: range) == range,
          storage.attributedSubstring(from: range).isEqual(to: cached.prefix)
        {
          return true
        }
      }

      // A wide editor or a run of emoji can fit many UTF-16 units on one line.
      // The second probe is only worth doing when it still avoids at least half the text.
      for length in [512, 2048]
      where (length == 512 || storage.length >= 4096) && length <= prefixLimit {
        let range = storage.mutableString.rangeOfComposedCharacterSequences(
          for: NSRange(location: 0, length: length))
        guard range.length <= prefixLimit, range.length < storage.length,
          range.length <= length + 256
        else { continue }
        let prefix = storage.attributedSubstring(from: range)
        let scratch = probe ?? UITextView()
        probe = scratch
        scratch.adjustsFontForContentSizeCategory = false
        scratch.textContainerInset = configuration.textContainerInset
        scratch.textContainer.lineFragmentPadding = configuration.lineFragmentPadding
        scratch.textContainer.lineBreakMode = configuration.lineBreakMode
        scratch.semanticContentAttribute = configuration.semanticContentAttribute
        scratch.textAlignment = configuration.textAlignment
        scratch.font = configuration.font
        scratch.attributedText = prefix
        let height = scratch.sizeThatFits(size).height
        if height.isFinite, height > threshold {
          overflow = Overflow(layout: configuration, prefix: prefix, height: height)
          return true
        }
      }
      return false
    }

    private static func resolvedSemanticContentAttribute(for view: UITextView)
      -> UISemanticContentAttribute
    {
      if view.semanticContentAttribute != .unspecified {
        return view.semanticContentAttribute
      }
      return view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        ? .forceRightToLeft : .forceLeftToRight
    }
  }
#endif

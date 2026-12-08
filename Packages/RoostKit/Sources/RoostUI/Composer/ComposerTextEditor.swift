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
    var caretRectChanged: ((CGRect?) -> Void)? = nil
    var maximumHeight: CGFloat? = nil
    var canImportImages: (() -> Bool)? = nil
    var onImportImages: (([NSItemProvider]) -> Void)? = nil
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.readingDisplay.lineHeight) private var lineHeight

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
      let view = ComposerNativeTextView()
      view.attached = { [weak coordinator = context.coordinator] view in
        coordinator?.focusFirstPresentation(view)
      }
      view.layoutUpdated = { [weak coordinator = context.coordinator] view in
        coordinator?.publishCaretRect(view)
      }
      view.isEditable = enabled
      view.backgroundColor = .clear
      // Text starts at the column's edge, like the avatar, media and poll around it.
      view.textContainer.lineFragmentPadding = 0
      view.font = .preferredFont(forTextStyle: .body)
      view.adjustsFontForContentSizeCategory = true
      view.allowsEditingTextAttributes = false
      view.text = text
      if TextCoordinates.utf16(selection, in: text, unit: .utf16) != nil {
        view.selectedRange = NSRange(location: selection.start, length: selection.length)
      }
      view.delegate = context.coordinator
      context.coordinator.installImagePasteHandler(on: view)
      view.accessibilityIdentifier = "composer-text"
      context.coordinator.style(view)
      return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
      _ = dynamicType
      _ = lineHeight
      let coordinator = context.coordinator
      coordinator.parent = self
      coordinator.update(view, enabled: enabled)
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize?
    {
      guard let maximumHeight, let width = proposal.width, width > 0 else { return nil }
      // An empty editor is one line of the environment's text size: after the size changes
      // with the editor open, UIKit keeps measuring its empty line at the old size.
      let line = ceil(
        Self.font(context.environment.dynamicTypeSize).lineHeight + uiView.textContainerInset.top
          + uiView.textContainerInset.bottom)
      let natural =
        uiView.text.isEmpty
        ? line
        : uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
      let height = min(maximumHeight, max(44, natural, line))
      uiView.isScrollEnabled = natural > height
      return CGSize(width: width, height: height)
    }
    static func font(_ size: DynamicTypeSize) -> UIFont {
      UIFont.preferredFont(
        forTextStyle: .body,
        compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(size))
      )
    }
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
      view.delegate = nil
      view.pasteDelegate = nil
      view.textDropDelegate = nil
      view.pasteConfiguration = nil
      (view as? ComposerNativeTextView)?.attached = nil
      (view as? ComposerNativeTextView)?.layoutUpdated = nil
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
      var parent: ComposerTextEditor
      var applying = false
      private var focusedOnce = false
      private var appliedReplacement: UUID?
      private var styledText: String?
      private var styledFont: UIFont?
      private var styledTint: UIColor?
      private var styledSpacing: CGFloat?
      private var reportedCaretRect: CGRect?
      private var imagePasteHandler: ComposeImagePasteHandler?
      init(_ parent: ComposerTextEditor) {
        self.parent = parent
        appliedReplacement = parent.replacement?.id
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
        if view.isEditable != enabled { view.isEditable = enabled }
        guard view.markedTextRange == nil else { return }
        applying = true
        defer { applying = false }
        // Bindings publish native text and caret positions. Their SwiftUI render can lag
        // behind several input events, so neither is an instruction to replay it into UIKit.
        // Initial values are installed in makeUIView; deliberate edits carry an explicit ID.
        if let edit = parent.replacement, edit.id != appliedReplacement,
          TextCoordinates.utf16(edit.selection, in: edit.text, unit: .utf16) != nil
        {
          if edit.restoreFocus, !view.isFirstResponder, enabled, view.window != nil {
            _ = view.becomeFirstResponder()
          }
          if view.text != edit.text {
            if let range = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) {
              view.replace(range, withText: edit.text)
            }
            if view.text != edit.text {
              view.text = edit.text
            }
          }
          let selected = NSRange(location: edit.selection.start, length: edit.selection.length)
          if view.selectedRange != selected { view.selectedRange = selected }
          if edit.restoreFocus {
            view.scrollRangeToVisible(selected)
          }
          appliedReplacement = edit.id
        }
        if view.text == parent.text { style(view) }
        publishCaretRect(view)
      }
      func textViewDidBeginEditing(_ textView: UITextView) {
        parent.focusChanged?(true)
        publishCaretRect(textView)
      }
      func textViewDidEndEditing(_ textView: UITextView) { parent.focusChanged?(false) }
      func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let textView = scrollView as? UITextView else { return }
        publishCaretRect(textView)
      }
      func focusFirstPresentation(_ view: UITextView) {
        guard !focusedOnce, parent.enabled, view.window != nil,
          view.window?.windowScene?.activationState == .foregroundActive
        else { return }
        focusedOnce = view.becomeFirstResponder()
      }
      func textViewDidChange(_ textView: UITextView) {
        guard !applying else { return }
        let text = textView.text ?? ""
        if parent.text != text { parent.text = text }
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
        publishCaretRect(view)
      }
      func publishCaretRect(_ view: UITextView) {
        guard parent.caretRectChanged != nil else { return }
        guard let position = view.selectedTextRange?.end else {
          if reportedCaretRect != nil {
            reportedCaretRect = nil
            Task { @MainActor [weak self] in
              guard let self, self.reportedCaretRect == nil else { return }
              self.parent.caretRectChanged?(nil)
            }
          }
          return
        }
        let raw = view.caretRect(for: position)
        guard raw.origin.x.isFinite, raw.origin.y.isFinite, raw.size.height.isFinite,
          raw.size.height > 0
        else { return }
        let visible = CGRect(
          x: raw.minX - view.contentOffset.x,
          y: raw.minY - view.contentOffset.y,
          width: max(1, raw.width),
          height: raw.height)
        if let previous = reportedCaretRect,
          abs(previous.minX - visible.minX) <= 0.5,
          abs(previous.minY - visible.minY) <= 0.5,
          abs(previous.height - visible.height) <= 0.5
        {
          return
        }
        reportedCaretRect = visible
        Task { @MainActor [weak self] in
          guard let self, self.reportedCaretRect == visible else { return }
          self.parent.caretRectChanged?(visible)
        }
      }
      func style(_ view: UITextView) {
        guard view.markedTextRange == nil else { return }
        let previous = applying
        applying = true
        defer { applying = previous }
        let text = view.text ?? ""
        // The size comes from SwiftUI's environment: when the text size changes with the editor
        // open, SwiftUI measures before UIKit has given the view its new traits, and a font
        // from those traits left the editor one old line tall under larger text.
        let font = ComposerTextEditor.font(parent.dynamicType)
        if view.font != font { view.font = font }
        let tint = view.tintColor ?? UIColor.systemBlue
        // The editor uses the reading line spacing, so a draft looks as it will read.
        let spacing = CGFloat(
          parent.lineHeight.spacing(size: Double(font.pointSize), text: text))
        guard
          styledText != text || styledFont != font || styledTint != tint
            || styledSpacing != spacing
        else { return }
        let typing = NSMutableParagraphStyle()
        typing.lineSpacing = spacing
        let attributes: [NSAttributedString.Key: Any] = [
          .font: font, .foregroundColor: UIColor.label, .paragraphStyle: typing,
        ]
        let storage = view.textStorage
        storage.beginEditing()
        storage.addAttributes(attributes, range: NSRange(location: 0, length: storage.length))
        // Without a right-to-left letter every paragraph takes the natural direction the base
        // style already gives it; only mixed-direction text needs a style per paragraph.
        let paragraphs =
          ParagraphDirection.containsRightToLeft(text)
          ? ParagraphDirection.paragraphs(in: text) : []
        for span in paragraphs {
          let style = NSMutableParagraphStyle()
          style.lineSpacing = spacing
          switch span.direction {
          case .rightToLeft: style.baseWritingDirection = .rightToLeft
          case .leftToRight: style.baseWritingDirection = .leftToRight
          case .natural: style.baseWritingDirection = .natural
          }
          let range = NSRange(location: span.utf16Range.start, length: span.utf16Range.length)
          if NSMaxRange(range) <= storage.length {
            storage.addAttribute(.paragraphStyle, value: style, range: range)
          }
        }
        let document = TextDocument(rawText: text, textRevision: "editor", indexUnit: .utf16)
        // Links, mentions, hashtags and cashtags each need one of these characters; a draft
        // without them has nothing to tint.
        let runs =
          text.unicodeScalars.contains(where: composerEntityMarkers.contains)
          ? TextRenderer.render(document).runs : []
        for run in runs where [.url, .mention, .hashtag, .cashtag].contains(run.kind) {
          storage.addAttribute(
            .foregroundColor, value: tint,
            range: NSRange(location: run.utf16Range.start, length: run.utf16Range.length))
        }
        storage.endEditing()
        view.typingAttributes = attributes
        styledText = text
        styledFont = font
        styledTint = tint
        styledSpacing = spacing
      }
    }
  }

  /// Every recognized link has `:`, and mentions, hashtags and cashtags their sign.
  private let composerEntityMarkers: Set<Unicode.Scalar> = [":", "@", "＠", "#", "＃", "$", "＄"]
#endif

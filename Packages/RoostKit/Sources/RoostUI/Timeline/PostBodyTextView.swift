import CoreGraphics
import Foundation
import RoostDomain
import SwiftUI

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// Unified TextKit-backed post body & quote body renderer used across hosted collection cells,
/// long-press previews, appearance settings preview, long-image export (`ImageRenderer`), and
/// macOS host tests.
///
/// - Uses a pre-computed `PostTextLayout` from `PostTextLayoutCache` (single-pass height, lines,
///   truncation, tail placement, and link hit rects).
/// - Renders non-selectable text via pure SwiftUI `Canvas` (`PostTextCanvas`) so `ImageRenderer`
///   produces identical line breaks and rendering on both iOS and macOS.
/// - Attaches a lightweight `UIControl` link hit overlay only when interactive and the text
///   actually contains clickable links (zero `UIView` overhead for plain-text rows).
/// - Renders selectable text (detail focal post & edit history) via read-only `UITextView`
///   sharing the exact same `PostTextAttributedStringBuilder` typography and BiDi rules.
struct PostBodyTextView: View {
  let layout: PostTextLayout
  let attributed: AttributedString
  let showMoreTitle: String?
  let showMoreIdentifier: String?
  let onExpand: (() -> Void)?
  let selectable: Bool
  let interactive: Bool
  let accessibilityIdentifier: String
  var explicitInkColor: Color? = nil
  var explicitLinkColor: Color? = nil

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.readingDisplay.link) private var readingLink
  @Environment(\.openURL) private var openURL

  init(
    layout: PostTextLayout,
    attributed: AttributedString,
    showMoreTitle: String? = nil,
    showMoreIdentifier: String? = nil,
    onExpand: (() -> Void)? = nil,
    selectable: Bool = false,
    interactive: Bool = true,
    accessibilityIdentifier: String,
    explicitInkColor: Color? = nil,
    explicitLinkColor: Color? = nil
  ) {
    self.layout = layout
    self.attributed = attributed
    self.showMoreTitle = showMoreTitle
    self.showMoreIdentifier = showMoreIdentifier
    self.onExpand = onExpand
    self.selectable = selectable
    self.interactive = interactive
    self.accessibilityIdentifier = accessibilityIdentifier
    self.explicitInkColor = explicitInkColor
    self.explicitLinkColor = explicitLinkColor
  }

  /// Convenience initializer that resolves a cached `PostTextLayout` directly for non-collapsible
  /// callers (bilingual translation blocks, long-image export).
  init(
    text: AttributedString,
    script: TextScript,
    width: CGFloat,
    fontSize: CGFloat,
    lineHeight: ReadingLineHeight,
    lineLimit: Int? = nil,
    selectable: Bool = false,
    interactive: Bool = true,
    accessibilityIdentifier: String,
    explicitInkColor: Color? = nil,
    explicitLinkColor: Color? = nil,
    cache: PostTextLayoutCache = .shared
  ) {
    let spacing = CGFloat(lineHeight.spacing(size: Double(fontSize), cjk: script.cjk))
    let resolved = cache.layout(
      attributed: text,
      width: max(1, width),
      fontSize: fontSize,
      lineSpacing: spacing,
      lineLimit: lineLimit,
      defaultRightToLeft: script.rightToLeft,
      tailMetrics: nil)
    self.init(
      layout: resolved,
      attributed: text,
      selectable: selectable,
      interactive: interactive,
      accessibilityIdentifier: accessibilityIdentifier,
      explicitInkColor: explicitInkColor,
      explicitLinkColor: explicitLinkColor)
  }

  /// Set after `init`, by a row whose tap opens the post.
  var onTap: (() -> Void)? = nil

  func onTextTap(_ action: (() -> Void)?) -> Self {
    var view = self
    view.onTap = action
    return view
  }

  var body: some View {
    let resolvedInk = resolvedPlatformInkColor
    let resolvedLink = resolvedPlatformLinkColor

    #if canImport(UIKit)
      if selectable && interactive {
        SelectablePostTextView(
          layout: layout,
          attributed: attributed,
          inkColor: resolvedInk,
          linkColor: resolvedLink,
          accessibilityIdentifier: accessibilityIdentifier,
          onOpenURL: { url in openURL(url) }
        )
        .frame(
          minWidth: 0, maxWidth: .infinity, minHeight: layout.height, maxHeight: layout.height,
          alignment: layout.defaultRightToLeft ? .topTrailing : .topLeading)
      } else {
        canvasContent(inkColor: resolvedInk, linkColor: resolvedLink)
      }
    #else
      canvasContent(inkColor: resolvedInk, linkColor: resolvedLink)
    #endif
  }

  @ViewBuilder
  private func canvasContent(
    inkColor: PostTextPlatformColor,
    linkColor: PostTextPlatformColor
  ) -> some View {
    PostTextCanvas(layout: layout, inkColor: inkColor, linkColor: linkColor)
      .frame(
        minWidth: 0, maxWidth: .infinity, minHeight: layout.height, maxHeight: layout.height,
        alignment: .topLeading
      )
      .accessibilityElement(children: .ignore)
      .accessibilityAddTraits(.isStaticText)
      .accessibilityLabel(Text(verbatim: layout.plainText))
      .accessibilityIdentifier(accessibilityIdentifier)
      .modifier(PostTextLinkAccessibilityActions(links: layout.links, openURL: openURL))
      .modifier(PostTextTap(action: interactive ? onTap : nil))
      .overlay(alignment: .topLeading) {
        #if canImport(UIKit)
          if interactive && !layout.links.isEmpty {
            PostTextLinkHitView(
              layout: layout, tint: resolvedPlatformLinkColor, onOpenURL: { url in openURL(url) })
          }
        #endif
      }
      .overlay(alignment: .topLeading) {
        if layout.isTruncated,
          let placement = layout.tailPlacement,
          let showMoreTitle,
          let showMoreIdentifier,
          let onExpand
        {
          ReadingActionButton(
            title: showMoreTitle, identifier: showMoreIdentifier, titleSize: layout.fontSize
          ) { onExpand() }
          .frame(width: 0, height: 0, alignment: .leading)
          .position(x: placement.tail.link, y: placement.lastLineMidY)
          .environment(\.layoutDirection, .leftToRight)
          .transition(.identity)
        }
      }
  }

  private var resolvedPlatformInkColor: PostTextPlatformColor {
    #if canImport(UIKit)
      let traits = UITraitCollection(
        userInterfaceStyle: colorScheme == .dark ? .dark : .light)
      if let explicitInkColor {
        return UIColor(explicitInkColor).resolvedColor(with: traits)
      }
      return UIColor.label.resolvedColor(with: traits)
    #elseif canImport(AppKit)
      if let explicitInkColor {
        return NSColor(explicitInkColor)
      }
      return colorScheme == .dark ? .white : .black
    #endif
  }

  private var resolvedPlatformLinkColor: PostTextPlatformColor {
    #if canImport(UIKit)
      let traits = UITraitCollection(
        userInterfaceStyle: colorScheme == .dark ? .dark : .light)
      let color = explicitLinkColor ?? readingLink
      return UIColor(color).resolvedColor(with: traits)
    #elseif canImport(AppKit)
      return NSColor(explicitLinkColor ?? readingLink)
    #endif
  }
}

/// Pure SwiftUI `Canvas` drawing a cached `PostTextLayout`. Works identically in live cells,
/// previews, macOS host tests, and `ImageRenderer` long-image export.
struct PostTextCanvas: View {
  let layout: PostTextLayout
  let inkColor: PostTextPlatformColor
  let linkColor: PostTextPlatformColor

  var body: some View {
    Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, _ in
      context.withCGContext { cgContext in
        layout.draw(in: cgContext, inkColor: inkColor, linkColor: linkColor)
      }
    }
  }
}

/// A tap on the words does what the row's own tap does. The system reaches out for a small
/// button near a touch, and the author's name right above took taps on a post's first line.
private struct PostTextTap: ViewModifier {
  let action: (() -> Void)?
  func body(content: Content) -> some View {
    if let action {
      content.contentShape(Rectangle()).onTapGesture(perform: action)
    } else {
      content
    }
  }
}

/// Exposes visible inline links as VoiceOver custom actions on the body text element without
/// replacing the `staticText` accessibility identity expected by UI tests.
private struct PostTextLinkAccessibilityActions: ViewModifier {
  let links: [PostTextLinkTarget]
  let openURL: OpenURLAction

  func body(content: Content) -> some View {
    if links.isEmpty {
      content
    } else {
      content.accessibilityActions {
        ForEach(Array(links.enumerated()), id: \.offset) { _, target in
          Button(target.displayText) {
            openURL(target.url)
          }
        }
      }
    }
  }
}

#if canImport(UIKit)
  /// Transparent `UIControl` overlay that intercepts touches ONLY inside visible link bounding
  /// rects and returns `nil` from `hitTest` everywhere else so non-link taps pass straight
  /// through to `TimelinePostView` / `TimelineQuoteCard` row tap gestures.
  struct PostTextLinkHitView: UIViewRepresentable {
    @Environment(\.readingServices.preferences) private var preferences
    let layout: PostTextLayout
    let tint: UIColor
    let onOpenURL: @MainActor (URL) -> Void

    func makeUIView(context: Context) -> PostTextLinkHitControl {
      PostTextLinkHitControl()
    }

    func updateUIView(_ view: PostTextLinkHitControl, context: Context) {
      view.layout = layout
      view.tintColor = tint
      view.preferences = preferences
      view.onOpenURL = onOpenURL
    }

    static func dismantleUIView(_ view: PostTextLinkHitControl, coordinator: ()) {
      view.onOpenURL = nil
      view.layout = nil
    }
  }

  @MainActor final class PostTextLinkHitControl: UIControl, UIDragInteractionDelegate {
    weak var preferences: PreferencesModel?
    var layout: PostTextLayout?
    var onOpenURL: (@MainActor (URL) -> Void)?
    private var activeTarget: PostTextLinkTarget?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isOpaque = false
      isAccessibilityElement = false
      accessibilityElementsHidden = true
      isContextMenuInteractionEnabled = true
      let drag = UIDragInteraction(delegate: self)
      drag.isEnabled = true
      addInteraction(drag)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else {
        return nil
      }
      return layout?.link(at: point) != nil ? self : nil
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
      let point = touch.location(in: self)
      activeTarget = layout?.linkTarget(at: point)
      if activeTarget != nil { setNeedsDisplay() }
      return activeTarget != nil
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
      guard let activeTarget else { return false }
      let point = touch.location(in: self)
      let stillInside = activeTarget.rects.contains { $0.insetBy(dx: -8, dy: -8).contains(point) }
      if !stillInside {
        self.activeTarget = nil
        setNeedsDisplay()
        return false
      }
      return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
      defer {
        activeTarget = nil
        setNeedsDisplay()
      }
      guard let activeTarget, let point = touch?.location(in: self) else { return }
      if activeTarget.rects.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(point) }) {
        onOpenURL?(activeTarget.url)
      }
    }

    override func cancelTracking(with event: UIEvent?) {
      activeTarget = nil
      setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
      guard let activeTarget, let cg = UIGraphicsGetCurrentContext() else { return }
      cg.setFillColor(
        tintColor.withAlphaComponent(LinkPressHighlight.opacity).cgColor)
      for linkRect in activeTarget.rects {
        let path = UIBezierPath(
          roundedRect: linkRect.insetBy(
            dx: -LinkPressHighlight.outset.width, dy: -LinkPressHighlight.outset.height),
          cornerRadius: LinkPressHighlight.cornerRadius)
        cg.addPath(path.cgPath)
      }
      cg.fillPath()
    }

    override func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let link = layout?.link(at: location) else { return nil }
      let url = preferences?.outgoingLink(link) ?? link
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
        let open = UIAction(
          title: String(localized: "Open link"),
          image: UIImage(systemName: "arrow.up.right.square")
        ) { _ in
          self?.onOpenURL?(url)
        }
        let copy = UIAction(
          title: String(localized: "Copy link"),
          image: UIImage(systemName: "doc.on.doc")
        ) { _ in
          ReadingClipboard.copy(url.absoluteString)
        }
        let share = UIAction(
          title: String(localized: "Share via…"), image: UIImage(systemName: "square.and.arrow.up")
        ) { [weak self] _ in
          guard let self, self.window != nil else { return }
          var responder: UIResponder? = self
          while let current = responder, !(current is UIViewController) {
            responder = current.next
          }
          guard let presenter = responder as? UIViewController else { return }
          let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
          sheet.popoverPresentationController?.sourceView = self
          sheet.popoverPresentationController?.sourceRect = CGRect(origin: location, size: .zero)
          presenter.present(sheet, animated: true)
        }
        return UIMenu(title: url.absoluteString, children: [open, copy, share])
      }
    }

    func dragInteraction(
      _ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession
    ) -> [UIDragItem] {
      let location = session.location(in: self)
      guard let link = layout?.link(at: location) else { return [] }
      let url = preferences?.outgoingLink(link) ?? link
      return [UIDragItem(itemProvider: NSItemProvider(object: url as NSURL))]
    }
  }

  /// Read-only, non-scrolling TextKit 1 `UITextView` for detail focal posts and edit history
  /// versions where native text selection and copy are enabled. Shares exact typography, line
  /// spacing, and per-paragraph BiDi rules with `PostTextLayout`.
  struct SelectablePostTextView: UIViewRepresentable {
    @Environment(\.readingServices.preferences) private var preferences
    let layout: PostTextLayout
    let attributed: AttributedString
    let inkColor: UIColor
    let linkColor: UIColor
    let accessibilityIdentifier: String
    let onOpenURL: @MainActor (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOpenURL: onOpenURL) }

    func makeUIView(context: Context) -> UITextView {
      let view = ReadingBodyTextView(usingTextLayoutManager: false)
      view.isEditable = false
      view.isSelectable = true
      view.isScrollEnabled = false
      view.backgroundColor = .clear
      view.textContainerInset = .zero
      view.textContainer.lineFragmentPadding = 0
      view.textContainer.lineBreakMode = .byWordWrapping
      view.layoutManager.usesFontLeading = false
      view.dataDetectorTypes = []
      view.adjustsFontForContentSizeCategory = false
      view.delegate = context.coordinator
      view.accessibilityTraits = .staticText
      return view
    }

    func sizeThatFits(
      _ proposal: ProposedViewSize, uiView: UITextView, context: Context
    ) -> CGSize? {
      CGSize(width: proposal.width ?? layout.width, height: layout.height)
    }

    func updateUIView(_ view: UITextView, context: Context) {
      context.coordinator.onOpenURL = onOpenURL
      let signature = Coordinator.Signature(
        plainText: layout.plainText,
        fontSize: layout.fontSize,
        lineSpacing: layout.lineSpacing,
        defaultRightToLeft: layout.defaultRightToLeft,
        inkCG: inkColor.cgColor,
        linkCG: linkColor.cgColor,
        links: layout.links.map { preferences?.outgoingLink($0.url) ?? $0.url })
      if context.coordinator.lastSignature != signature {
        let (plain, runs) = PostTextAttributedStringBuilder.extract(attributed)
        let built = PostTextAttributedStringBuilder.makeNSAttributedString(
          plainText: plain,
          runs: runs,
          fontSize: layout.fontSize,
          lineSpacing: layout.lineSpacing,
          defaultRightToLeft: layout.defaultRightToLeft,
          inkColor: inkColor,
          linkColor: linkColor,
          includeLinkAttribute: true)
        for run in runs {
          guard let link = run.link, let cleaned = preferences?.outgoingLink(link),
            link != cleaned
          else { continue }
          built.attributed.addAttribute(
            .link, value: cleaned,
            range: NSRange(location: run.utf16Location, length: run.utf16Length))
        }
        view.attributedText = built.attributed
        view.linkTextAttributes = [.foregroundColor: linkColor]
        context.coordinator.lastSignature = signature
      }
      view.accessibilityIdentifier = accessibilityIdentifier
      view.accessibilityLabel = layout.plainText
      if let body = view as? ReadingBodyTextView {
        body.readingLayout = layout
        body.registerInRow()
      }
    }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
      view.delegate = nil
      coordinator.onOpenURL = nil
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
      struct Signature: Equatable {
        let plainText: String
        let fontSize: CGFloat
        let lineSpacing: CGFloat
        let defaultRightToLeft: Bool
        let inkCG: CGColor
        let linkCG: CGColor
        let links: [URL]
      }

      var onOpenURL: (@MainActor (URL) -> Void)?
      var lastSignature: Signature?

      init(onOpenURL: @escaping @MainActor (URL) -> Void) {
        self.onOpenURL = onOpenURL
      }

      func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
      ) -> UIAction? {
        guard case .link(let url) = textItem.content else { return defaultAction }
        return UIAction { [weak self] _ in
          self?.onOpenURL?(url)
        }
      }
    }
  }
#endif

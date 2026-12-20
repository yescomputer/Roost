#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import SwiftUI
  import UIKit

  /// Direct CoreGraphics renderer for a cached `PostTextLayout` (zero SwiftUI `Canvas` backing
  /// store allocation), exposing exact `staticText` accessibility identity and VoiceOver link
  /// custom actions matching `PostBodyTextView`.
  @MainActor final class NativePostTextView: UIView {
    private(set) var layout: PostTextLayout?
    private var inkColor: UIColor = .label
    private var linkColor: UIColor = .tintColor
    private var onOpenURL: (@MainActor (URL) -> Void)?

    private let linkHitControl = PostTextLinkHitControl()
    private let showMoreControl = BoundedPostControl()
    private var hasShowMore = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      isOpaque = false
      contentMode = .redraw
      isAccessibilityElement = true
      accessibilityTraits = .staticText

      linkHitControl.isHidden = true
      addSubview(linkHitControl)

      showMoreControl.contentStyle = .reading
      showMoreControl.isHidden = true
      addSubview(showMoreControl)

      registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
        (view: NativePostTextView, _: UITraitCollection) in
        view.setNeedsDisplay()
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      layout: PostTextLayout,
      inkColor: UIColor,
      linkColor: UIColor,
      tint: Color,
      accessibilityIdentifier: String,
      showMoreTitle: String? = nil,
      showMoreIdentifier: String? = nil,
      onExpand: (() -> Void)? = nil,
      preferences: PreferencesModel? = nil,
      onOpenURL: (@MainActor (URL) -> Void)?
    ) {
      let needsRedraw =
        self.layout !== layout
        || self.inkColor != inkColor
        || self.linkColor != linkColor
      self.layout = layout
      self.inkColor = inkColor
      self.linkColor = linkColor
      self.onOpenURL = onOpenURL
      linkHitControl.preferences = preferences

      self.accessibilityIdentifier = accessibilityIdentifier
      self.accessibilityLabel = layout.plainText
      if layout.links.isEmpty {
        accessibilityCustomActions = nil
        linkHitControl.isHidden = true
        linkHitControl.layout = nil
        linkHitControl.onOpenURL = nil
      } else {
        accessibilityCustomActions = layout.links.map { target in
          UIAccessibilityCustomAction(name: target.displayText) { [weak self] _ in
            self?.onOpenURL?(target.url)
            return true
          }
        }
        linkHitControl.isHidden = false
        linkHitControl.tintColor = linkColor
        linkHitControl.layout = layout
        linkHitControl.onOpenURL = onOpenURL
      }

      if layout.isTruncated,
        let placement = layout.tailPlacement,
        let showMoreTitle,
        let showMoreIdentifier,
        let onExpand
      {
        hasShowMore = true
        showMoreControl.isHidden = false
        showMoreControl.onPress = onExpand
        showMoreControl.titleSize = layout.fontSize
        _ = showMoreControl.setSymbol(nil, emphasized: false)
        if showMoreControl.title(for: .normal) != showMoreTitle {
          showMoreControl.setTitle(showMoreTitle, for: .normal)
          showMoreControl.invalidateIntrinsicContentSize()
        }
        showMoreControl.setTint(tint)
        showMoreControl.accessibilityIdentifier = showMoreIdentifier
        showMoreControl.accessibilityLabel = showMoreTitle
        let size = showMoreControl.intrinsicContentSize
        showMoreControl.frame = CGRect(
          x: placement.tail.link,
          y: placement.lastLineMidY - size.height / 2,
          width: size.width,
          height: size.height)
      } else {
        hasShowMore = false
        showMoreControl.isHidden = true
        showMoreControl.onPress = nil
        showMoreControl.accessibilityIdentifier = nil
      }

      if needsRedraw {
        setNeedsDisplay()
      }
      setNeedsLayout()
    }

    func prepareForReuse() {
      layout = nil
      onOpenURL = nil
      accessibilityCustomActions = nil
      linkHitControl.isHidden = true
      linkHitControl.layout = nil
      linkHitControl.onOpenURL = nil
      hasShowMore = false
      showMoreControl.prepareForReuse()
      showMoreControl.isHidden = true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      if !linkHitControl.isHidden {
        linkHitControl.frame = bounds
      }
      if hasShowMore, let placement = layout?.tailPlacement {
        let size = showMoreControl.intrinsicContentSize
        showMoreControl.frame = CGRect(
          x: placement.tail.link,
          y: placement.lastLineMidY - size.height / 2,
          width: size.width,
          height: size.height)
      }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      if hasShowMore, !showMoreControl.isHidden {
        let local = convert(point, to: showMoreControl)
        if showMoreControl.point(inside: local, with: event) {
          return showMoreControl
        }
      }
      if !linkHitControl.isHidden {
        let local = convert(point, to: linkHitControl)
        if let hit = linkHitControl.hitTest(local, with: event) {
          return hit
        }
      }
      return nil
    }

    override func draw(_ rect: CGRect) {
      guard let layout, let cgContext = UIGraphicsGetCurrentContext() else { return }
      let resolvedInk = inkColor.resolvedColor(with: traitCollection)
      let resolvedLink = linkColor.resolvedColor(with: traitCollection)
      layout.draw(in: cgContext, inkColor: resolvedInk, linkColor: resolvedLink)
    }
  }

  /// Native UIKit translation status & toggle row shared by both `TimelineNativePostCell` and
  /// `NativePostQuoteCardView`. Shares every state branch, localized string, error message, and
  /// accessibility identifier with SwiftUI `TimelinePostViewSections` and `TimelineQuoteCard`.
  @MainActor final class NativePostTranslationRowView: UIView {
    struct Style {
      /// The row's text size: a post's metadata step, a quote's caption step.
      let size: KeyPath<ReadingTypography, CGFloat>
      let unavailableID: String
      let failedID: String
      let settingsID: String
      let retryID: String
      let translationID: String
      let toggleID: String

      static let post = Style(
        size: \.metadataSize,
        unavailableID: "post-translation-unavailable",
        failedID: "post-translation-failed",
        settingsID: "post-translation-settings",
        retryID: "post-translation-retry",
        translationID: "post-translation",
        toggleID: "preview-translate")

      static let quote = Style(
        size: \.captionSize,
        unavailableID: "quote-translation-unavailable",
        failedID: "quote-translation-failed",
        settingsID: "quote-translation-settings",
        retryID: "quote-translation-retry",
        translationID: "quote-translation",
        toggleID: "quote-translate")
    }

    private let style: Style
    private let statusLabel = UILabel()
    private let dotLabel = UILabel()
    private let actionButton = BoundedPostControl()
    private var isRTL = false
    private var showsStatus = false
    private var showsDot = false
    private var showsAction = false
    private var onRetranslate: (() -> Void)?

    init(style: Style = .post) {
      self.style = style
      super.init(frame: .zero)
      backgroundColor = .clear

      let initialFont = UIFont.systemFont(ofSize: ReadingTypography()[keyPath: style.size])
      statusLabel.font = initialFont
      statusLabel.textColor = .secondaryLabel
      statusLabel.numberOfLines = 1
      statusLabel.lineBreakMode = .byTruncatingTail
      statusLabel.isHidden = true
      addSubview(statusLabel)

      dotLabel.font = initialFont
      dotLabel.textColor = .secondaryLabel
      dotLabel.text = "·"
      dotLabel.isAccessibilityElement = false
      dotLabel.isHidden = true
      addSubview(dotLabel)

      actionButton.contentStyle = .reading
      actionButton.isHidden = true
      addSubview(actionButton)

      addInteraction(UIContextMenuInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      snapshot: PostTranslationSnapshot,
      typography: ReadingTypography,
      tint: Color,
      locale: Locale,
      isRTL: Bool,
      onToggle: @escaping () -> Void,
      onRetry: @escaping () -> Void,
      onOpenSettings: @escaping () -> Void
    ) {
      configure(
        displayState: snapshot.displayState,
        isUsingCloudTranslation: snapshot.isUsingCloudTranslation,
        failureReason: snapshot.failureReason,
        shownTranslation: snapshot.shownTranslation,
        canTranslate: snapshot.canTranslate,
        typography: typography,
        tint: tint,
        locale: locale,
        isRTL: isRTL,
        onToggle: onToggle,
        onRetry: onRetry,
        onOpenSettings: onOpenSettings,
        onRetranslate: nil)
    }

    func configure(
      quoteSnapshot: QuoteTranslationSnapshot,
      typography: ReadingTypography,
      tint: Color,
      locale: Locale,
      isRTL: Bool,
      onToggle: @escaping () -> Void,
      onRetry: @escaping () -> Void,
      onOpenSettings: @escaping () -> Void,
      onRetranslate: @escaping () -> Void
    ) {
      configure(
        displayState: quoteSnapshot.displayState,
        isUsingCloudTranslation: quoteSnapshot.isUsingCloudTranslation,
        failureReason: quoteSnapshot.failureReason,
        shownTranslation: quoteSnapshot.shownTranslation,
        canTranslate: quoteSnapshot.canTranslate,
        typography: typography,
        tint: tint,
        locale: locale,
        isRTL: isRTL,
        onToggle: onToggle,
        onRetry: onRetry,
        onOpenSettings: onOpenSettings,
        onRetranslate: quoteSnapshot.shownTranslation != nil ? onRetranslate : nil)
    }

    private func configure(
      displayState: PostTranslationState,
      isUsingCloudTranslation: Bool,
      failureReason: PostTranslationError?,
      shownTranslation: RoostDomain.Translation?,
      canTranslate: Bool,
      typography: ReadingTypography,
      tint: Color,
      locale: Locale,
      isRTL: Bool,
      onToggle: @escaping () -> Void,
      onRetry: @escaping () -> Void,
      onOpenSettings: @escaping () -> Void,
      onRetranslate: (() -> Void)?
    ) {
      self.isRTL = isRTL
      self.onRetranslate = onRetranslate
      let buttonTitleSize = typography[keyPath: style.size]
      let font = UIFont.systemFont(ofSize: buttonTitleSize)
      statusLabel.font = font
      dotLabel.font = font
      accessibilityIdentifier = nil
      statusLabel.accessibilityIdentifier = nil

      showsStatus = false
      showsDot = false
      showsAction = false

      switch displayState {
      case .translating:
        showsStatus = true
        statusLabel.text = String(localized: "Translating…")
      case .unavailable:
        showsStatus = true
        statusLabel.text =
          isUsingCloudTranslation
          ? String(localized: "The selected translation service isn't available.")
          : String(localized: "X translation isn't available for this post right now.")
        statusLabel.accessibilityIdentifier = style.unavailableID
      case .failed:
        let reason = failureReason ?? .failed
        showsStatus = true
        statusLabel.text = translationErrorMessageString(reason)
        accessibilityIdentifier = style.failedID
        showsAction = true
        if reason == .unauthorized || reason == .missingAPIKey {
          configureButton(
            title: String(localized: "Settings"),
            identifier: style.settingsID,
            titleSize: buttonTitleSize,
            tint: tint,
            onPress: onOpenSettings)
        } else {
          configureButton(
            title: String(localized: "Retry"),
            identifier: style.retryID,
            titleSize: buttonTitleSize,
            tint: tint,
            onPress: onRetry)
        }
      case .idle, .translated:
        if let result = shownTranslation {
          showsStatus = true
          showsDot = true
          showsAction = true
          statusLabel.text = TimelinePostView.translatedByString(result, locale: locale)
          statusLabel.accessibilityIdentifier = style.translationID
          configureButton(
            title: String(localized: "Show original"),
            identifier: style.toggleID,
            titleSize: buttonTitleSize,
            tint: tint,
            onPress: onToggle)
        } else if canTranslate {
          showsAction = true
          configureButton(
            title: String(localized: "Show translation"),
            identifier: style.toggleID,
            titleSize: buttonTitleSize,
            tint: tint,
            onPress: onToggle)
        }
      }

      statusLabel.isHidden = !showsStatus
      dotLabel.isHidden = !showsDot
      actionButton.isHidden = !showsAction
      if !showsAction {
        actionButton.onPress = nil
        actionButton.accessibilityIdentifier = nil
      }
      setNeedsLayout()
    }

    private func configureButton(
      title: String,
      identifier: String,
      titleSize: CGFloat,
      tint: Color,
      onPress: @escaping () -> Void
    ) {
      actionButton.onPress = onPress
      actionButton.titleSize = titleSize
      _ = actionButton.setSymbol(nil, emphasized: false)
      if actionButton.title(for: .normal) != title {
        actionButton.setTitle(title, for: .normal)
        actionButton.invalidateIntrinsicContentSize()
      }
      actionButton.setTint(tint)
      actionButton.accessibilityIdentifier = identifier
      actionButton.accessibilityLabel = title
    }

    func prepareForReuse() {
      showsStatus = false
      showsDot = false
      showsAction = false
      onRetranslate = nil
      statusLabel.text = nil
      statusLabel.isHidden = true
      dotLabel.isHidden = true
      actionButton.prepareForReuse()
      actionButton.isHidden = true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let w = bounds.width
      let h = bounds.height
      let gap: CGFloat = showsDot ? 4 : ReadingStyle.componentSpacing

      let actionSize = showsAction ? actionButton.intrinsicContentSize : .zero
      let dotSize = showsDot ? dotLabel.sizeThatFits(CGSize(width: 20, height: h)) : .zero
      let statusMaxW = max(
        0,
        w - (showsAction ? actionSize.width + gap : 0)
          - (showsDot ? dotSize.width + gap : 0))
      let statusSize =
        showsStatus
        ? CGSize(
          width: min(
            statusMaxW, ceil(statusLabel.sizeThatFits(CGSize(width: statusMaxW, height: h)).width)),
          height: ceil(statusLabel.font.lineHeight))
        : .zero

      var x: CGFloat = 0
      if showsStatus {
        statusLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: x, y: (h - statusSize.height) / 2,
          width: statusSize.width, height: statusSize.height,
          containerWidth: w, isRTL: isRTL)
        x += statusSize.width + gap
      }
      if showsDot {
        dotLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: x, y: (h - dotSize.height) / 2,
          width: dotSize.width, height: dotSize.height,
          containerWidth: w, isRTL: isRTL)
        x += dotSize.width + gap
      }
      if showsAction {
        actionButton.frame = PostRowMetrics.mirroredRect(
          leadingX: x, y: (h - actionSize.height) / 2,
          width: actionSize.width, height: actionSize.height,
          containerWidth: w, isRTL: isRTL)
      }
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      if showsAction, !actionButton.isHidden {
        let local = convert(point, to: actionButton)
        if actionButton.point(inside: local, with: event) {
          return actionButton
        }
      }
      if onRetranslate != nil, bounds.contains(point) {
        return self
      }
      return nil
    }
  }

  extension NativePostTranslationRowView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let onRetranslate else { return nil }
      return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
        let action = UIAction(
          title: String(localized: "Retranslate"),
          image: UIImage(systemName: "arrow.clockwise")
        ) { _ in
          onRetranslate()
        }
        action.accessibilityIdentifier = "quote-retranslate"
        return UIMenu(children: [action])
      }
    }
  }
#endif

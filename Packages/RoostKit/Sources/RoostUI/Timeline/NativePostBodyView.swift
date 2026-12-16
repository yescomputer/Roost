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
      accent: Color,
      accessibilityIdentifier: String,
      showMoreTitle: String? = nil,
      showMoreIdentifier: String? = nil,
      onExpand: (() -> Void)? = nil,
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
        showMoreControl.setTint(accent)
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

  /// Native UIKit translation status & toggle row matching `TimelinePostView.translationRow`.
  /// Shares every state branch, localized string, error message, and accessibility identifier with
  /// SwiftUI `TimelinePostViewSections.translationLine`.
  @MainActor final class NativePostTranslationRowView: UIView {
    private let statusLabel = UILabel()
    private let dotLabel = UILabel()
    private let actionButton = BoundedPostControl()
    private var isRTL = false
    private var showsStatus = false
    private var showsDot = false
    private var showsAction = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear

      statusLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
      statusLabel.textColor = .secondaryLabel
      statusLabel.numberOfLines = 1
      statusLabel.lineBreakMode = .byTruncatingTail
      statusLabel.isHidden = true
      addSubview(statusLabel)

      dotLabel.font = UIFont.preferredFont(forTextStyle: .footnote)
      dotLabel.textColor = .secondaryLabel
      dotLabel.text = "·"
      dotLabel.isAccessibilityElement = false
      dotLabel.isHidden = true
      addSubview(dotLabel)

      actionButton.contentStyle = .reading
      actionButton.isHidden = true
      addSubview(actionButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      snapshot: PostTranslationSnapshot,
      accent: Color,
      locale: Locale,
      isRTL: Bool,
      onToggle: @escaping () -> Void,
      onRetry: @escaping () -> Void,
      onOpenSettings: @escaping () -> Void
    ) {
      self.isRTL = isRTL
      let footnoteFont = UIFont.preferredFont(
        forTextStyle: .footnote, compatibleWith: traitCollection)
      statusLabel.font = footnoteFont
      dotLabel.font = footnoteFont
      accessibilityIdentifier = nil
      statusLabel.accessibilityIdentifier = nil

      showsStatus = false
      showsDot = false
      showsAction = false

      switch snapshot.displayState {
      case .translating:
        showsStatus = true
        statusLabel.text = String(localized: "Translating…")
      case .unavailable:
        showsStatus = true
        statusLabel.text =
          snapshot.isUsingCloudTranslation
          ? String(localized: "The selected translation service isn't available.")
          : String(localized: "X translation isn't available for this post right now.")
        statusLabel.accessibilityIdentifier = "post-translation-unavailable"
      case .failed:
        let reason = snapshot.failureReason ?? .failed
        showsStatus = true
        statusLabel.text = translationErrorMessageString(reason)
        accessibilityIdentifier = "post-translation-failed"
        showsAction = true
        if reason == .unauthorized || reason == .missingAPIKey {
          configureButton(
            title: String(localized: "Settings"),
            identifier: "post-translation-settings",
            accent: accent,
            onPress: onOpenSettings)
        } else {
          configureButton(
            title: String(localized: "Retry"),
            identifier: "post-translation-retry",
            accent: accent,
            onPress: onRetry)
        }
      case .idle, .translated:
        if let result = snapshot.shownTranslation {
          showsStatus = true
          showsDot = true
          showsAction = true
          statusLabel.text = TimelinePostView.translatedByString(result, locale: locale)
          statusLabel.accessibilityIdentifier = "post-translation"
          configureButton(
            title: String(localized: "Show original"),
            identifier: "preview-translate",
            accent: accent,
            onPress: onToggle)
        } else if snapshot.canTranslate {
          showsAction = true
          configureButton(
            title: String(localized: "Show translation"),
            identifier: "preview-translate",
            accent: accent,
            onPress: onToggle)
        }
      }

      statusLabel.isHidden = !showsStatus
      dotLabel.isHidden = !showsDot
      actionButton.isHidden = !showsAction
      if !showsAction { actionButton.onPress = nil }
      setNeedsLayout()
    }

    private func configureButton(
      title: String, identifier: String, accent: Color, onPress: @escaping () -> Void
    ) {
      actionButton.onPress = onPress
      actionButton.titleSize = nil
      _ = actionButton.setSymbol(nil, emphasized: false)
      if actionButton.title(for: .normal) != title {
        actionButton.setTitle(title, for: .normal)
        actionButton.invalidateIntrinsicContentSize()
      }
      actionButton.setTint(accent)
      actionButton.accessibilityIdentifier = identifier
      actionButton.accessibilityLabel = title
    }

    func prepareForReuse() {
      showsStatus = false
      showsDot = false
      showsAction = false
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
      return nil
    }
  }
#endif

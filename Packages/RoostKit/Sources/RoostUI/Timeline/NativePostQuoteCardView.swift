#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Still media preview shown inside `NativePostQuoteCardView` (side thumbnail or full-width
  /// preview). Shares `TimelineImageRequestPlanner.quoteMediaRequest`, concentric corner radius,
  /// hairline stroke, video play badge, and `+N` count pill with SwiftUI `TimelineQuoteCard`.
  @MainActor final class NativeQuoteMediaPreviewView: UIView {
    private let imageView = UIImageView()
    private let hairlineLayer = CAShapeLayer()
    private let playBadgeView = UIView()
    private let playIconView = UIImageView()
    private let countBadgeView = UIView()
    private let countLabel = UILabel()

    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var currentRequestIdentity: ImageRequest.Identity?
    private var isRTL = false
    private var showsPlayBadge = false
    private var showsCountBadge = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      isUserInteractionEnabled = false
      isAccessibilityElement = true
      accessibilityIdentifier = "quote-media-preview"
      backgroundColor = .quaternarySystemFill
      clipsToBounds = true
      layer.cornerRadius = ReadingStyle.concentric()
      layer.cornerCurve = .continuous

      imageView.contentMode = .scaleAspectFill
      imageView.clipsToBounds = true
      imageView.backgroundColor = .clear
      addSubview(imageView)

      hairlineLayer.fillColor = UIColor.clear.cgColor
      hairlineLayer.lineWidth = 0.5
      layer.addSublayer(hairlineLayer)

      playBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.68)
      playBadgeView.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
      playBadgeView.layer.borderWidth = 0.5
      playBadgeView.isHidden = true
      playIconView.image = UIImage(systemName: "play.fill")?
        .withConfiguration(UIImage.SymbolConfiguration(textStyle: .caption1))
      playIconView.tintColor = .white
      playIconView.contentMode = .center
      playBadgeView.addSubview(playIconView)
      addSubview(playBadgeView)

      countBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.68)
      countBadgeView.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
      countBadgeView.layer.borderWidth = 0.5
      countBadgeView.isHidden = true
      countLabel.textColor = .white
      countLabel.textAlignment = .center
      countBadgeView.addSubview(countLabel)
      addSubview(countBadgeView)

      updateColors()
      registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
        (view: NativeQuoteMediaPreviewView, _: UITraitCollection) in
        view.updateColors()
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    deinit {
      loadTask?.cancel()
    }

    private func updateColors() {
      hairlineLayer.strokeColor =
        UIColor.separator.resolvedColor(with: traitCollection)
        .withAlphaComponent(0.3).cgColor
    }

    func configure(
      media: Media,
      count: Int,
      hasSideThumbnail: Bool,
      columnWidth: CGFloat,
      owner: AccountRef,
      imageQuality: ImageQualityPreference,
      mediaEnvironment: MediaEnvironment,
      images: any ImageLoading,
      scale: CGFloat,
      isRTL: Bool
    ) {
      self.isRTL = isRTL
      accessibilityLabel = media.alt ?? String(localized: "Post media")

      showsPlayBadge = media.kind == .video || media.kind == .animatedGIF
      playBadgeView.isHidden = !showsPlayBadge
      if showsPlayBadge {
        playIconView.image = UIImage(systemName: "play.fill")?
          .withConfiguration(
            UIImage.SymbolConfiguration(
              font: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)))
      }

      showsCountBadge = count > 1
      countBadgeView.isHidden = !showsCountBadge
      if showsCountBadge {
        let base = UIFont.preferredFont(forTextStyle: .caption2, compatibleWith: traitCollection)
        let desc = base.fontDescriptor.addingAttributes([
          .featureSettings: [
            [
              UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
              UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
            ]
          ]
        ])
        let mono = UIFont(descriptor: desc, size: base.pointSize)
        countLabel.font = UIFont.systemFont(ofSize: mono.pointSize, weight: .semibold)
        countLabel.text = "+\(count - 1)"
      } else {
        countLabel.text = nil
      }

      let request = TimelineImageRequestPlanner.quoteMediaRequest(
        media: media,
        hasSideThumbnail: hasSideThumbnail,
        columnWidth: columnWidth,
        owner: owner,
        imageQuality: imageQuality,
        environment: mediaEnvironment,
        scale: scale)
      loadImage(request: request, images: images)
      setNeedsLayout()
    }

    private func loadImage(request: ImageRequest?, images: any ImageLoading) {
      guard let request else {
        loadTask?.cancel()
        loadTask = nil
        loadGeneration &+= 1
        currentRequestIdentity = nil
        imageView.image = nil
        return
      }
      if currentRequestIdentity == request.identity,
        imageView.image != nil || loadTask != nil
      {
        return
      }
      loadTask?.cancel()
      loadTask = nil
      loadGeneration &+= 1
      let token = loadGeneration
      currentRequestIdentity = request.identity
      imageView.image = nil

      let expectedIdentity = request.identity
      loadTask = Task { @MainActor [weak self, images] in
        var satisfied = false
        if let preview = try? await images.preview(request) {
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          self.imageView.image = UIImage(cgImage: preview.decoded.image)
          if ImagePresentation.satisfies(preview, request) {
            satisfied = true
          }
        }
        guard !satisfied, !Task.isCancelled else {
          if let self, self.loadGeneration == token { self.loadTask = nil }
          return
        }
        do {
          let loaded = try await images.load(
            request, afterPreviewMiss: self?.imageView.image == nil)
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          let image = UIImage(cgImage: loaded.decoded.image)
          let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
          if loaded.source == .network, !reduceMotion, self.imageView.image == nil {
            self.imageView.alpha = 0
            self.imageView.image = image
            UIView.animate(withDuration: 0.18) { self.imageView.alpha = 1 }
          } else {
            self.imageView.alpha = 1
            self.imageView.image = image
          }
          self.loadTask = nil
        } catch {
          if let self, self.loadGeneration == token { self.loadTask = nil }
        }
      }
    }

    func prepareForReuse() {
      loadTask?.cancel()
      loadTask = nil
      loadGeneration &+= 1
      currentRequestIdentity = nil
      imageView.image = nil
      imageView.alpha = 1
      showsPlayBadge = false
      showsCountBadge = false
      playBadgeView.isHidden = true
      countBadgeView.isHidden = true
      countLabel.text = nil
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      imageView.frame = bounds
      hairlineLayer.frame = bounds
      hairlineLayer.path =
        UIBezierPath(
          roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25),
          cornerRadius: layer.cornerRadius
        ).cgPath

      if showsPlayBadge {
        let iconSize = playIconView.sizeThatFits(CGSize(width: 24, height: 24))
        let side = max(ceil(iconSize.width), ceil(iconSize.height)) + 12
        playBadgeView.frame = CGRect(
          x: (bounds.width - side) / 2,
          y: (bounds.height - side) / 2,
          width: side, height: side)
        playBadgeView.layer.cornerRadius = side / 2
        playIconView.frame = playBadgeView.bounds
      }

      if showsCountBadge {
        let textSize = countLabel.sizeThatFits(CGSize(width: 80, height: 24))
        let badgeW = ceil(textSize.width) + 10
        let badgeH = ceil(textSize.height) + 4
        let trailingX = bounds.width - badgeW - 4
        let x = isRTL ? 4 : trailingX
        countBadgeView.frame = CGRect(
          x: x, y: bounds.height - badgeH - 4, width: badgeW, height: badgeH)
        countBadgeView.layer.cornerRadius = badgeH / 2
        countLabel.frame = CGRect(
          x: 5, y: 2, width: ceil(textSize.width), height: ceil(textSize.height))
      }
    }
  }

  /// Native UIKit quote card matching `TimelineQuoteCard` and consuming `PostRowLayout.QuoteLayout`
  /// directly. Supports independent in-place expand/collapse, quote translation & bilingual block,
  /// sensitive content warning, side-thumbnail & full-width still previews, RTL, and Dark Mode.
  @MainActor final class NativePostQuoteCardView: UIView {
    struct Callbacks {
      let openQuote: (PostIdentity) -> Void
      let openURL: @MainActor @Sendable (URL) -> Void
      let toggleExpand: () -> Void
      let toggleTranslation: () -> Void
      let retryTranslation: () -> Void
      let retranslate: () -> Void
      let openTranslationSettings: () -> Void
    }

    private let avatarView = NativeAvatarButton()
    private let authorLabel = UILabel()
    private let usernameLabel = UILabel()
    private let dateLabel = UILabel()
    private let unavailableLabel = UILabel()
    private let translationRowView = NativePostTranslationRowView(style: .quote)
    private let bodyTextView = NativePostTextView()
    private let collapseButton = BoundedPostControl()
    private let bilingualBarView = UIView()
    private let bilingualTextView = NativePostTextView()
    private let mediaWarningLabel = UILabel()
    private let mediaPreviewView = NativeQuoteMediaPreviewView()

    private var quoteID: PostIdentity?
    private var createdAt: Date?
    private var currentLocale: Locale = .current
    private var hasAvatar = false
    private var isRTL = false
    private var currentQuoteLayout: PostRowLayout.QuoteLayout?
    private var callbacks: Callbacks?
    private var tapGesture: UITapGestureRecognizer?

    override init(frame: CGRect) {
      super.init(frame: frame)
      layer.cornerRadius = ReadingStyle.cardRadius
      layer.cornerCurve = .continuous
      layer.borderWidth = 1

      avatarView.isUserInteractionEnabled = false
      avatarView.isAccessibilityElement = false
      avatarView.isHidden = true
      addSubview(avatarView)

      authorLabel.textColor = .label
      authorLabel.numberOfLines = 1
      authorLabel.lineBreakMode = .byTruncatingTail
      authorLabel.isHidden = true
      addSubview(authorLabel)

      usernameLabel.textColor = .secondaryLabel
      usernameLabel.numberOfLines = 1
      usernameLabel.lineBreakMode = .byTruncatingTail
      usernameLabel.isHidden = true
      addSubview(usernameLabel)

      dateLabel.textColor = .secondaryLabel
      dateLabel.numberOfLines = 1
      dateLabel.lineBreakMode = .byTruncatingTail
      dateLabel.isHidden = true
      addSubview(dateLabel)

      unavailableLabel.text = String(localized: "Quoted post unavailable")
      unavailableLabel.textColor = .secondaryLabel
      unavailableLabel.numberOfLines = 1
      unavailableLabel.isHidden = true
      addSubview(unavailableLabel)

      translationRowView.isHidden = true
      addSubview(translationRowView)

      bodyTextView.isHidden = true
      addSubview(bodyTextView)

      collapseButton.contentStyle = .reading
      collapseButton.isHidden = true
      addSubview(collapseButton)

      bilingualBarView.layer.cornerRadius = 1.5
      bilingualBarView.isUserInteractionEnabled = false
      bilingualBarView.isHidden = true
      addSubview(bilingualBarView)

      bilingualTextView.isHidden = true
      addSubview(bilingualTextView)

      mediaWarningLabel.textColor = .secondaryLabel
      mediaWarningLabel.numberOfLines = 1
      mediaWarningLabel.accessibilityIdentifier = "quote-media-warning"
      mediaWarningLabel.isHidden = true
      addSubview(mediaWarningLabel)

      mediaPreviewView.isHidden = true
      addSubview(mediaPreviewView)

      let tap = UITapGestureRecognizer(target: self, action: #selector(handleCardTap))
      tap.delegate = self
      addGestureRecognizer(tap)
      self.tapGesture = tap

      addInteraction(UIPointerInteraction(delegate: self))
      updateCardColors()
      registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
        (view: NativePostQuoteCardView, _: UITraitCollection) in
        view.updateCardColors()
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    private func updateCardColors() {
      let quat = UIColor.quaternaryLabel.resolvedColor(with: traitCollection)
      backgroundColor = quat.withAlphaComponent(quat.cgColor.alpha * 0.3)
      layer.borderColor = quat.cgColor
    }

    @objc private func handleCardTap() {
      guard let quoteID else { return }
      callbacks?.openQuote(quoteID)
    }

    func refreshRelativeDate() {
      guard let createdAt, !dateLabel.isHidden else { return }
      let now = Date.now
      let next: String
      if ReadingDateFormat.style(for: createdAt, now: now) == .relative {
        next = ReadingDateFormat.narrowRelative(min(createdAt, now), locale: currentLocale)
          .format(now)
      } else {
        next = ReadingDateFormat.absolute(
          createdAt, now: now, includesTime: false, alwaysYear: false, locale: currentLocale)
      }
      if dateLabel.text != next {
        dateLabel.text = next
        setNeedsLayout()
      }
    }

    func configure(
      quote: QuoteRowModel,
      owner: AccountRef,
      quoteLayout: PostRowLayout.QuoteLayout,
      translationSnapshot: QuoteTranslationSnapshot?,
      mediaAllowed: Bool,
      mediaWarningMasked: Bool,
      availableWidth: CGFloat,
      scale: CGFloat,
      isRTL: Bool,
      locale: Locale,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment,
      callbacks: Callbacks
    ) {
      self.quoteID = quote.id
      self.createdAt = quote.createdAt
      self.currentLocale = locale
      self.isRTL = isRTL
      self.callbacks = callbacks
      self.currentQuoteLayout = quoteLayout

      accessibilityIdentifier = quote.id != nil ? "view-quoted-post" : nil
      tapGesture?.isEnabled = quote.id != nil

      let display = environment.readingDisplay
      let typography = display.typography
      let accentUI = UIColor(display.accent)

      // 1. Header
      hasAvatar = quote.available && (quote.author != nil || quote.authorAvatar != nil)
      if hasAvatar {
        avatarView.isHidden = false
        avatarView.configure(
          url: quote.authorAvatar,
          accessibilityLabel: "",
          owner: owner,
          images: dependencies.images,
          environment: dependencies.mediaEnvironment,
          scale: scale,
          diameter: PostQuoteGeometry.avatar,
          onTap: nil)
      } else {
        avatarView.prepareForReuse()
        avatarView.isHidden = true
      }

      if let author = quote.author {
        authorLabel.isHidden = false
        authorLabel.font = UIFont.systemFont(ofSize: typography.nameSize, weight: .semibold)
        authorLabel.text = author
      } else {
        authorLabel.isHidden = true
        authorLabel.text = nil
      }

      if let username = quote.username {
        usernameLabel.isHidden = false
        usernameLabel.font = UIFont.systemFont(ofSize: typography.metadataSize, weight: .regular)
        usernameLabel.text = "@" + username
      } else {
        usernameLabel.isHidden = true
        usernameLabel.text = nil
      }

      if quote.createdAt != nil {
        dateLabel.isHidden = false
        dateLabel.font = UIFont.systemFont(ofSize: typography.metadataSize, weight: .regular)
        refreshRelativeDate()
      } else {
        dateLabel.isHidden = true
        dateLabel.text = nil
      }

      // 2. Body / Unavailable / Translation / Bilingual
      let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
      if bodyKind == .unavailable {
        unavailableLabel.isHidden = false
        unavailableLabel.font = UIFont.systemFont(ofSize: typography.bodySize, weight: .regular)
        translationRowView.isHidden = true
        bodyTextView.isHidden = true
        collapseButton.isHidden = true
        collapseButton.onPress = nil
        collapseButton.accessibilityIdentifier = nil
        bilingualBarView.isHidden = true
        bilingualTextView.isHidden = true
      } else {
        unavailableLabel.isHidden = true

        if let translationSnapshot, translationSnapshot.hasTranslationControls,
          quoteLayout.translationRect != nil
        {
          translationRowView.isHidden = false
          translationRowView.configure(
            quoteSnapshot: translationSnapshot,
            accent: display.accent,
            locale: locale,
            isRTL: isRTL,
            onToggle: callbacks.toggleTranslation,
            onRetry: callbacks.retryTranslation,
            onOpenSettings: callbacks.openTranslationSettings,
            onRetranslate: callbacks.retranslate)
        } else {
          translationRowView.isHidden = true
        }

        if let bodyLayout = quoteLayout.bodyLayout {
          bodyTextView.isHidden = false
          bodyTextView.configure(
            layout: bodyLayout,
            inkColor: .label,
            linkColor: accentUI,
            accent: display.accent,
            accessibilityIdentifier: "quote-post-text",
            showMoreTitle: bodyLayout.isTruncated ? String(localized: "Show more") : nil,
            showMoreIdentifier: bodyLayout.isTruncated ? "quote-expand" : nil,
            onExpand: bodyLayout.isTruncated ? callbacks.toggleExpand : nil,
            onOpenURL: callbacks.openURL)
        } else {
          bodyTextView.isHidden = true
        }

        if quoteLayout.collapseButtonRect != nil {
          collapseButton.isHidden = false
          let title = String(localized: "Show less")
          collapseButton.titleSize = typography.nameSize
          collapseButton.onPress = callbacks.toggleExpand
          _ = collapseButton.setSymbol(nil, emphasized: false)
          if collapseButton.title(for: .normal) != title {
            collapseButton.setTitle(title, for: .normal)
            collapseButton.invalidateIntrinsicContentSize()
          }
          collapseButton.setTint(display.accent)
          collapseButton.accessibilityIdentifier = "quote-expand"
          collapseButton.accessibilityLabel = title
        } else {
          collapseButton.isHidden = true
          collapseButton.onPress = nil
          collapseButton.accessibilityIdentifier = nil
        }

        if let biLayout = quoteLayout.bilingualLayout {
          bilingualBarView.isHidden = false
          bilingualBarView.backgroundColor = accentUI.withAlphaComponent(0.45)
          bilingualTextView.isHidden = false
          bilingualTextView.configure(
            layout: biLayout,
            inkColor: .label,
            linkColor: accentUI,
            accent: display.accent,
            accessibilityIdentifier: "quote-bilingual-translation",
            onOpenURL: callbacks.openURL)
        } else {
          bilingualBarView.isHidden = true
          bilingualTextView.isHidden = true
        }
      }

      // 3. Sensitive media warning
      if quote.available, mediaWarningMasked, !quote.media.isEmpty,
        quoteLayout.mediaWarningRect != nil
      {
        mediaWarningLabel.isHidden = false
        let font = UIFont.systemFont(ofSize: typography.metadataSize, weight: .regular)
        let attachment = NSTextAttachment()
        attachment.image = PostMenuUIKitBuilder.symbolImage("eye.slash")?
          .withConfiguration(UIImage.SymbolConfiguration(font: font))
          .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
        let attributed = NSMutableAttributedString(attachment: attachment)
        attributed.append(
          NSAttributedString(
            string: " " + String(localized: "Content warning"),
            attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel]))
        mediaWarningLabel.attributedText = attributed
      } else {
        mediaWarningLabel.isHidden = true
        mediaWarningLabel.attributedText = nil
      }

      // 4. Still media preview
      if quote.available, mediaAllowed, let previewMedia = quote.media.first,
        quoteLayout.mediaRect != nil
      {
        mediaPreviewView.isHidden = false
        mediaPreviewView.configure(
          media: previewMedia,
          count: quote.media.count,
          hasSideThumbnail: quoteLayout.hasSideThumbnail,
          columnWidth: availableWidth,
          owner: owner,
          imageQuality: display.imageQuality,
          mediaEnvironment: dependencies.mediaEnvironment,
          images: dependencies.images,
          scale: scale,
          isRTL: isRTL)
      } else {
        mediaPreviewView.prepareForReuse()
        mediaPreviewView.isHidden = true
      }

      setNeedsLayout()
    }

    func applyLayout(_ quoteLayout: PostRowLayout.QuoteLayout) {
      self.currentQuoteLayout = quoteLayout
      setNeedsLayout()
    }

    func prepareForReuse() {
      quoteID = nil
      createdAt = nil
      hasAvatar = false
      currentQuoteLayout = nil
      callbacks = nil
      accessibilityIdentifier = nil
      avatarView.prepareForReuse()
      avatarView.isHidden = true
      authorLabel.text = nil
      authorLabel.isHidden = true
      usernameLabel.text = nil
      usernameLabel.isHidden = true
      dateLabel.text = nil
      dateLabel.isHidden = true
      unavailableLabel.isHidden = true
      translationRowView.prepareForReuse()
      translationRowView.isHidden = true
      bodyTextView.prepareForReuse()
      bodyTextView.isHidden = true
      collapseButton.prepareForReuse()
      collapseButton.isHidden = true
      bilingualBarView.isHidden = true
      bilingualTextView.prepareForReuse()
      bilingualTextView.isHidden = true
      mediaWarningLabel.attributedText = nil
      mediaWarningLabel.isHidden = true
      mediaPreviewView.prepareForReuse()
      mediaPreviewView.isHidden = true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard let q = currentQuoteLayout else { return }

      if let headerRect = q.headerRect {
        layoutHeader(in: headerRect)
      }
      if let rect = q.translationRect {
        translationRowView.frame = rect
      }
      if let rect = q.bodyRect {
        if !unavailableLabel.isHidden {
          unavailableLabel.frame = rect
        } else {
          bodyTextView.frame = rect
        }
      }
      if let rect = q.collapseButtonRect {
        let size = collapseButton.intrinsicContentSize
        let x = isRTL ? (rect.maxX - size.width) : rect.minX
        collapseButton.frame = CGRect(x: x, y: rect.minY, width: size.width, height: size.height)
      }
      if let rect = q.bilingualBarRect {
        bilingualBarView.frame = rect
      }
      if let rect = q.bilingualTextRect {
        bilingualTextView.frame = rect
      }
      if let rect = q.mediaWarningRect {
        mediaWarningLabel.frame = rect
      }
      if let rect = q.mediaRect {
        mediaPreviewView.frame = rect
      }
    }

    private func layoutHeader(in headerRect: CGRect) {
      let spacing: CGFloat = 6
      let w = headerRect.width
      let h = headerRect.height
      let originX = headerRect.minX
      let originY = headerRect.minY

      func place(leadingX: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        let y = originY + (h - height) / 2
        if isRTL {
          return CGRect(x: headerRect.maxX - leadingX - width, y: y, width: width, height: height)
        }
        return CGRect(x: originX + leadingX, y: y, width: width, height: height)
      }

      var cursorX: CGFloat = 0
      if hasAvatar, !avatarView.isHidden {
        let d = PostQuoteGeometry.avatar
        avatarView.frame = place(leadingX: cursorX, width: d, height: d)
        cursorX += d + spacing
      }

      let hasAuthor = !authorLabel.isHidden
      let hasUser = !usernameLabel.isHidden
      let hasDate = !dateLabel.isHidden

      let authorNatural =
        hasAuthor ? ceil(authorLabel.sizeThatFits(CGSize(width: w, height: h)).width) : 0
      let userNatural =
        hasUser ? ceil(usernameLabel.sizeThatFits(CGSize(width: w, height: h)).width) : 0
      let dateNatural =
        hasDate ? ceil(dateLabel.sizeThatFits(CGSize(width: w, height: h)).width) : 0

      let remaining = max(0, w - cursorX)
      let gapsAfterAuthor = (hasAuthor && (hasUser || hasDate) ? spacing : 0)
      let gapUserDate = (hasUser && hasDate ? spacing : 0)

      // Name keeps layoutPriority(1); handle & date give way first.
      let authorW = min(authorNatural, remaining)
      let afterAuthor = max(0, remaining - authorW - gapsAfterAuthor)
      let dateW = hasDate ? min(dateNatural, afterAuthor) : 0
      let afterDate = max(0, afterAuthor - dateW - gapUserDate)
      let userW = hasUser ? min(userNatural, afterDate) : 0

      if hasAuthor {
        let lh = ceil(authorLabel.font.lineHeight)
        authorLabel.frame = place(leadingX: cursorX, width: authorW, height: lh)
        cursorX += authorW + spacing
      }
      if hasUser {
        let lh = ceil(usernameLabel.font.lineHeight)
        usernameLabel.frame = place(leadingX: cursorX, width: userW, height: lh)
        cursorX += userW + spacing
      }
      if hasDate {
        let lh = ceil(dateLabel.font.lineHeight)
        dateLabel.frame = place(leadingX: cursorX, width: dateW, height: lh)
      }
    }
  }

  extension NativePostQuoteCardView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch)
      -> Bool
    {
      var current: UIView? = touch.view
      while let view = current, view !== self {
        if view is UIControl { return false }
        current = view.superview
      }
      return quoteID != nil
    }
  }

  extension NativePostQuoteCardView: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction,
      styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      guard quoteID != nil else { return nil }
      return UIPointerStyle(effect: .highlight(UITargetedPreview(view: self)))
    }
  }
#endif

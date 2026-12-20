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

      playBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.68)
      playBadgeView.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
      playBadgeView.layer.borderWidth = 0.5
      playBadgeView.isHidden = true
      playIconView.image = UIImage(systemName: "play.fill")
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
      registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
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
      layer.applyHairline(traitCollection)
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
              font: UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
            )
            .applying(UIImage.SymbolConfiguration(weight: .semibold)))
      }

      showsCountBadge = count > 1
      countBadgeView.isHidden = !showsCountBadge
      if showsCountBadge {
        countLabel.font = MediaBadgeMetrics.font
        countLabel.adjustsFontForContentSizeCategory = true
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
          self.imageView.showLoaded(
            UIImage(cgImage: loaded.decoded.image), fromNetwork: loaded.source == .network)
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
      showsPlayBadge = false
      showsCountBadge = false
      playBadgeView.isHidden = true
      countBadgeView.isHidden = true
      countLabel.text = nil
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      imageView.frame = bounds

      if showsPlayBadge {
        let iconSize = playIconView.sizeThatFits(CGSize(width: 24, height: 24))
        let side =
          max(ceil(iconSize.width), ceil(iconSize.height)) + 2 * MediaBadgeMetrics.symbolPadding
        playBadgeView.frame = CGRect(
          x: (bounds.width - side) / 2,
          y: (bounds.height - side) / 2,
          width: side, height: side)
        playBadgeView.layer.cornerRadius = side / 2
        playIconView.frame = playBadgeView.bounds
      }

      if showsCountBadge {
        let textSize = countLabel.sizeThatFits(CGSize(width: 80, height: 24))
        let size = MediaBadgeMetrics.badgeSize(text: textSize)
        let inset = MediaBadgeMetrics.inset
        countBadgeView.frame = CGRect(
          x: isRTL ? inset : bounds.width - size.width - inset,
          y: bounds.height - size.height - inset, width: size.width, height: size.height)
        countBadgeView.layer.cornerRadius = size.height / 2
        countLabel.frame = CGRect(
          x: MediaBadgeMetrics.horizontalPadding, y: MediaBadgeMetrics.verticalPadding,
          width: ceil(textSize.width), height: ceil(textSize.height))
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
    /// The post header's own line, "Name ✓ @handle · 2h", read-only inside the card.
    private let headerLine = NativePostHeaderView()
    private let unavailableLabel = UILabel()
    private let translationRowView = NativePostTranslationRowView(style: .quote)
    private let bodyTextView = NativePostTextView()
    private let collapseButton = BoundedPostControl()
    private let bilingualBarView = UIView()
    private let bilingualTextView = NativePostTextView()
    private let mediaWarningLabel = UILabel()
    private let mediaPreviewView = NativeQuoteMediaPreviewView()

    private var quoteID: PostIdentity?
    /// The header line's translation control (`PostHeaderTranslation`), placed by
    /// `layoutSubviews` when the layout keeps it on the header.
    private var headerTranslation: PostHeaderTranslation?
    private var headerTranslationSize = ReadingTypography().metadataSize
    private var headerLineNameSize = ReadingTypography().nameSize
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

      avatarView.isUserInteractionEnabled = false
      avatarView.isAccessibilityElement = false
      avatarView.isHidden = true
      addSubview(avatarView)

      headerLine.isHidden = true
      addSubview(headerLine)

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

      bilingualBarView.layer.cornerRadius = PostRowMetrics.bilingualBarWidth / 2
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
      registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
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
      layer.applyHairline(traitCollection)
    }

    @objc private func handleCardTap() {
      guard let quoteID else { return }
      callbacks?.openQuote(quoteID)
    }

    // The card, not the row under it, shows the press (`ReadingPress`); the list's delayed
    // content touches cancel it when the finger scrolls instead.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      if quoteID != nil { ReadingPress.dim(self, pressed: true) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      ReadingPress.dim(self, pressed: false)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
      ReadingPress.dim(self, pressed: false)
    }

    func refreshRelativeDate() {
      guard !headerLine.isHidden else { return }
      headerLine.refreshDateText()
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
      self.currentLocale = locale
      self.isRTL = isRTL
      self.callbacks = callbacks
      self.currentQuoteLayout = quoteLayout

      accessibilityIdentifier = quote.id != nil ? "view-quoted-post" : nil
      tapGesture?.isEnabled = quote.id != nil

      let display = environment.readingDisplay
      let typography = display.typography
      let linkUI = UIColor(display.link)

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

      headerLineNameSize = typography.nameSize
      headerTranslationSize = typography.metadataSize
      headerTranslation =
        quote.available
        ? translationSnapshot.flatMap { PostHeaderTranslation.resolve($0, locale: locale) } : nil
      let prefs = environment.readingServices.preferences
      let handle = prefs?.showAuthorHandle != false ? quote.username : nil
      let shownName = quote.author ?? handle.map { "@" + $0 }
      headerLine.isHidden = shownName == nil && quote.createdAt == nil
      headerLine.configure(
        name: shownName ?? "",
        verified: quote.author != nil && quote.authorVerified == true
          && prefs?.showVerificationBadge != false,
        handle: quote.author != nil ? handle : nil,
        createdAt: quote.createdAt,
        typography: typography,
        hasHeaderMenu: false,
        isRTL: isRTL,
        locale: locale,
        onTapAuthor: nil)

      // 2. Body / Unavailable / Translation / Bilingual
      let bodyKind = TimelinePostView.quoteBody(available: quote.available, text: quote.text)
      if bodyKind == .unavailable {
        unavailableLabel.isHidden = false
        // As `PostUnavailableLabel`: the symbol, then the text, at the name's size.
        unavailableLabel.attributedText = .readingLabel(
          symbol: "text.badge.xmark", text: String(localized: "Quoted post unavailable"),
          font: .systemFont(ofSize: typography.nameSize), color: .secondaryLabel)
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
            typography: typography,
            tint: display.link,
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
            linkColor: linkUI,
            tint: display.link,
            accessibilityIdentifier: "quote-post-text",
            showMoreTitle: bodyLayout.isTruncated ? String(localized: "Show more") : nil,
            showMoreIdentifier: bodyLayout.isTruncated ? "quote-expand" : nil,
            onExpand: bodyLayout.isTruncated ? callbacks.toggleExpand : nil,
            preferences: prefs, onOpenURL: callbacks.openURL)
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
          collapseButton.setTint(display.link)
          collapseButton.accessibilityIdentifier = "quote-expand"
          collapseButton.accessibilityLabel = title
        } else {
          collapseButton.isHidden = true
          collapseButton.onPress = nil
          collapseButton.accessibilityIdentifier = nil
        }

        if let biLayout = quoteLayout.bilingualLayout {
          bilingualBarView.isHidden = false
          bilingualBarView.backgroundColor = .tertiaryLabel
          bilingualTextView.isHidden = false
          bilingualTextView.configure(
            layout: biLayout,
            inkColor: .label,
            linkColor: linkUI,
            tint: display.link,
            accessibilityIdentifier: "quote-bilingual-translation",
            preferences: prefs, onOpenURL: callbacks.openURL)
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
        mediaWarningLabel.attributedText = .readingLabel(
          symbol: "eye.slash", text: String(localized: "Content warning"),
          font: .systemFont(ofSize: typography.metadataSize), color: .secondaryLabel)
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
      headerTranslation = nil
      hasAvatar = false
      currentQuoteLayout = nil
      callbacks = nil
      accessibilityIdentifier = nil
      avatarView.prepareForReuse()
      avatarView.isHidden = true
      headerLine.prepareForReuse()
      headerLine.isHidden = true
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
      let callbacks = callbacks
      headerLine.setTranslation(
        q.translationInHeader ? headerTranslation : nil, size: headerTranslationSize,
        onAction: { action in
          switch action {
          case .toggle: callbacks?.toggleTranslation()
          case .retry: callbacks?.retryTranslation()
          case .settings: callbacks?.openTranslationSettings()
          }
        })
      if let rect = q.translationRect {
        translationRowView.frame = rect
      } else {
        translationRowView.isHidden = true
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

    /// The small avatar, then the author line, both centred on the header's height.
    private func layoutHeader(in headerRect: CGRect) {
      let h = headerRect.height
      func place(leadingX: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
        let y = headerRect.minY + (h - height) / 2
        if isRTL {
          return CGRect(x: headerRect.maxX - leadingX - width, y: y, width: width, height: height)
        }
        return CGRect(x: headerRect.minX + leadingX, y: y, width: width, height: height)
      }
      var cursorX: CGFloat = 0
      if hasAvatar, !avatarView.isHidden {
        let d = PostQuoteGeometry.avatar
        avatarView.frame = place(leadingX: cursorX, width: d, height: d)
        cursorX += d + PostQuoteGeometry.headerSpacing
      }
      if !headerLine.isHidden {
        let lineH = PostRowMetrics.pixelCeil(
          PostRowFontMetrics.systemLineHeight(size: headerLineNameSize, weight: .semibold),
          displayScale: max(1, traitCollection.displayScale))
        headerLine.frame = place(
          leadingX: cursorX, width: max(1, headerRect.width - cursorX), height: lineH)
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

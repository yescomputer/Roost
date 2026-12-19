#if canImport(UIKit)
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Shared 60-second clock ticker for visible native timeline cells so relative timestamps
  /// ("5m ago", "5分钟前") stay live without allocating per-cell timers.
  @MainActor final class NativeRelativeDateTicker {
    static let shared = NativeRelativeDateTicker()
    private var timer: Timer?
    private var subscribers: [ObjectIdentifier: () -> Void] = [:]

    func subscribe(_ owner: AnyObject, tick: @escaping @MainActor () -> Void) {
      subscribers[ObjectIdentifier(owner)] = tick
      startIfNeeded()
    }

    func unsubscribe(_ owner: AnyObject) {
      subscribers.removeValue(forKey: ObjectIdentifier(owner))
      if subscribers.isEmpty {
        timer?.invalidate()
        timer = nil
      }
    }

    private func startIfNeeded() {
      guard timer == nil else { return }
      let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          self?.fire()
        }
      }
      RunLoop.main.add(t, forMode: .common)
      timer = t
    }

    private func fire() {
      for callback in subscribers.values {
        callback()
      }
    }
  }

  /// Native UIKit avatar loader view sharing exact `TimelineImageRequestPlanner.avatarRequest`
  /// identity, circular hairline border, and async cancellation/token validation.
  @MainActor final class NativeAvatarButton: ReadingPressControl {
    private let imageView = UIImageView()
    private let borderLayer = CAShapeLayer()
    private var loadTask: Task<Void, Never>?
    private var currentRequestIdentity: ImageRequest.Identity?
    private var loadGeneration: UInt64 = 0
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      isAccessibilityElement = true
      accessibilityTraits = .button
      backgroundColor = .clear

      imageView.contentMode = .scaleAspectFill
      imageView.clipsToBounds = true
      imageView.backgroundColor = .quaternarySystemFill
      imageView.tintColor = .secondaryLabel
      imageView.isUserInteractionEnabled = false
      addSubview(imageView)

      borderLayer.fillColor = UIColor.clear.cgColor
      borderLayer.strokeColor = UIColor.separator.withAlphaComponent(0.7).cgColor
      layer.addSublayer(borderLayer)

      addTarget(self, action: #selector(handleTap), for: .touchUpInside)
      addInteraction(UIPointerInteraction(delegate: self))
      registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
        (view: NativeAvatarButton, _: UITraitCollection) in
        view.borderLayer.strokeColor =
          UIColor.separator.resolvedColor(with: view.traitCollection)
          .withAlphaComponent(0.7).cgColor
      }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit { loadTask?.cancel() }

    override func layoutSubviews() {
      super.layoutSubviews()
      imageView.frame = bounds
      imageView.layer.cornerRadius = bounds.width / 2
      let scale = max(1, traitCollection.displayScale)
      let lineWidth = 1.0 / scale
      borderLayer.lineWidth = lineWidth
      borderLayer.frame = bounds
      let inset = lineWidth / 2
      borderLayer.path = UIBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)).cgPath
      borderLayer.strokeColor =
        UIColor.separator.resolvedColor(with: traitCollection).withAlphaComponent(0.7).cgColor
    }

    func configure(
      author: UserRowModel,
      owner: AccountRef,
      images: any ImageLoading,
      environment: MediaEnvironment,
      scale: CGFloat,
      diameter: CGFloat = ReadingStyle.avatar,
      onTap: @escaping () -> Void
    ) {
      configure(
        url: author.avatar,
        accessibilityLabel: author.name,
        owner: owner,
        images: images,
        environment: environment,
        scale: scale,
        diameter: diameter,
        onTap: onTap)
    }

    func configure(
      url: URL?,
      accessibilityLabel label: String,
      owner: AccountRef,
      images: any ImageLoading,
      environment: MediaEnvironment,
      scale: CGFloat,
      diameter: CGFloat = ReadingStyle.avatar,
      onTap: (() -> Void)?
    ) {
      self.onTap = onTap
      accessibilityLabel = label

      let request = TimelineImageRequestPlanner.avatarRequest(
        url: url, diameter: diameter, owner: owner, environment: environment, scale: scale
      )
      guard let request else {
        cancelLoad()
        currentRequestIdentity = nil
        imageView.contentMode = .scaleAspectFit
        imageView.image = PostMenuUIKitBuilder.symbolImage("person.crop.circle.fill")
        return
      }
      if currentRequestIdentity == request.identity, imageView.image != nil {
        return
      }

      cancelLoad()
      currentRequestIdentity = request.identity
      loadGeneration &+= 1
      let token = loadGeneration
      let expectedIdentity = request.identity

      imageView.image = nil
      imageView.contentMode = .scaleAspectFill

      loadTask = Task { @MainActor [weak self] in
        if let preview = try? await images.preview(request) {
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          self.imageView.contentMode = .scaleAspectFill
          self.imageView.image = UIImage(cgImage: preview.decoded.image)
          if preview.source != .memory { return }
        }
        guard !Task.isCancelled else { return }
        do {
          let loaded = try await images.load(request, afterPreviewMiss: true)
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          self.imageView.contentMode = .scaleAspectFill
          self.imageView.showLoaded(
            UIImage(cgImage: loaded.decoded.image), fromNetwork: loaded.source == .network)
        } catch {
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity, self.imageView.image == nil
          else { return }
          self.imageView.contentMode = .scaleAspectFit
          self.imageView.image = PostMenuUIKitBuilder.symbolImage("person.crop.circle.fill")
        }
      }
    }

    func prepareForReuse() {
      cancelLoad()
      currentRequestIdentity = nil
      onTap = nil
      imageView.image = nil
    }

    private func cancelLoad() {
      loadTask?.cancel()
      loadTask = nil
    }

    @objc private func handleTap() {
      onTap?()
    }
  }

  extension NativeAvatarButton: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      UIPointerStyle(effect: .highlight(UITargetedPreview(view: self)))
    }
  }

  /// Native UIKit author header: "Name ✓ @handle · 2h · 〔译〕Original" on one line, as
  /// `TimelinePostView.postHeaderRow` draws it. The name truncates; the handle shows whole or
  /// not at all; the badge, the time and the translation control always show.
  @MainActor final class NativePostHeaderView: UIView {
    private let authorButton = ReadingPressControl()
    private let nameLabel = UILabel()
    private let verifiedBadgeView = UIImageView()
    private let handleLabel = UILabel()
    private let dateLabel = UILabel()
    private let translationControl = NativeHeaderTranslationControl()
    private var showsBadge = false
    private var hasHandle = false

    private var currentDate: Date?
    private var currentLocale: Locale = .current
    private var currentTypography = ReadingTypography()
    private var hasHeaderMenu = true
    private var isRTL = false
    private var onTapAuthor: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear

      authorButton.backgroundColor = .clear
      authorButton.isAccessibilityElement = true
      authorButton.accessibilityTraits = .button
      authorButton.accessibilityIdentifier = "post-author"
      authorButton.addTarget(self, action: #selector(handleAuthorTap), for: .touchUpInside)
      authorButton.addInteraction(UIPointerInteraction(delegate: self))
      addSubview(authorButton)

      for label in [nameLabel, handleLabel] {
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
        authorButton.addSubview(label)
      }
      nameLabel.textColor = .label
      handleLabel.textColor = .secondaryLabel

      verifiedBadgeView.contentMode = .scaleAspectFit
      verifiedBadgeView.isUserInteractionEnabled = false
      verifiedBadgeView.isAccessibilityElement = false
      verifiedBadgeView.accessibilityIdentifier = "author-verified-badge"
      verifiedBadgeView.tintColor = .systemBlue
      authorButton.addSubview(verifiedBadgeView)

      dateLabel.numberOfLines = 1
      dateLabel.textColor = .secondaryLabel
      dateLabel.isUserInteractionEnabled = false
      addSubview(dateLabel)

      translationControl.isHidden = true
      addSubview(translationControl)
    }

    /// The translation control after the time (`PostHeaderTranslation`), or none when the row
    /// keeps a translation line of its own.
    func setTranslation(
      _ translation: PostHeaderTranslation?, size: CGFloat,
      onAction: ((PostHeaderTranslation.Action) -> Void)?
    ) {
      if let translation {
        translationControl.configure(translation, size: size)
        translationControl.onAction = onAction
      } else {
        translationControl.onAction = nil
      }
      let hidden = translation == nil
      if translationControl.isHidden != hidden {
        translationControl.isHidden = hidden
      }
      isUserInteractionEnabled = onTapAuthor != nil || translation?.action != nil
      setNeedsLayout()
    }
    var translationControlView: UIView { translationControl }

    /// The translation control's target reaches above and below the line.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
      if super.point(inside: point, with: event) { return true }
      guard !translationControl.isHidden else { return false }
      return translationControl.point(
        inside: convert(point, to: translationControl), with: event)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// The author line, "Name ✓ @handle · 2h", with `PostAuthorNameLine`'s rules. Without
    /// `onTapAuthor` it is only read: a quoted post's header leaves the tap to its card.
    func configure(
      name: String?,
      verified: Bool,
      handle: String?,
      createdAt: Date?,
      typography: ReadingTypography,
      hasHeaderMenu: Bool,
      isRTL: Bool,
      locale: Locale,
      onTapAuthor: (() -> Void)?
    ) {
      self.currentTypography = typography
      self.currentDate = createdAt
      self.currentLocale = locale
      self.hasHeaderMenu = hasHeaderMenu
      self.isRTL = isRTL
      self.onTapAuthor = onTapAuthor
      isUserInteractionEnabled =
        onTapAuthor != nil || (!translationControl.isHidden && translationControl.isEnabled)
      authorButton.isUserInteractionEnabled = onTapAuthor != nil
      authorButton.accessibilityTraits = onTapAuthor != nil ? .button : .staticText

      guard let name else {
        authorButton.isHidden = true
        dateLabel.isHidden = true
        return
      }
      authorButton.isHidden = false
      nameLabel.font = UIFont.systemFont(ofSize: typography.nameSize, weight: .semibold)
      nameLabel.text = name
      showsBadge = verified
      verifiedBadgeView.isHidden = !showsBadge
      if showsBadge {
        // The symbol at the caption step, as SwiftUI's `Text(Image)` draws it.
        verifiedBadgeView.image = PostMenuUIKitBuilder.symbolImage("checkmark.seal.fill")?
          .withConfiguration(
            UIImage.SymbolConfiguration(font: .systemFont(ofSize: typography.captionSize)))
      }
      hasHandle = handle != nil
      handleLabel.font = UIFont.systemFont(ofSize: typography.metadataSize)
      handleLabel.text = handle.map { "@" + $0 }
      authorButton.accessibilityLabel = handle.map { "\(name), @\($0)" } ?? name

      dateLabel.font = UIFont.systemFont(ofSize: typography.metadataSize)
      refreshDateText()
      setNeedsLayout()
    }

    func refreshDateText() {
      guard let date = currentDate else {
        dateLabel.isHidden = true
        dateLabel.text = nil
        return
      }
      dateLabel.isHidden = false
      let now = Date.now
      let shown =
        if ReadingDateFormat.style(for: date, now: now) == .relative {
          ReadingDateFormat.narrowRelative(min(date, now), locale: currentLocale).format(now)
        } else {
          ReadingDateFormat.absolute(
            date, now: now, includesTime: false, alwaysYear: false, locale: currentLocale)
        }
      dateLabel.text = "· " + shown
      setNeedsLayout()
    }

    var needsRelativeDateTicks: Bool {
      guard let date = currentDate else { return false }
      return ReadingDateFormat.style(for: date, now: .now) == .relative
    }

    func prepareForReuse() {
      currentDate = nil
      onTapAuthor = nil
      nameLabel.text = nil
      handleLabel.text = nil
      dateLabel.text = nil
      translationControl.prepareForReuse()
      translationControl.isHidden = true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard !authorButton.isHidden else { return }
      let width = bounds.width
      let scale = max(1, traitCollection.displayScale)
      let usableWidth = max(
        1,
        width - PostRowMetrics.headerMenuTrailingReservation(showsHeaderMenu: hasHeaderMenu))

      let nameFont = UIFont.systemFont(ofSize: currentTypography.nameSize, weight: .semibold)
      let metaFont = dateLabel.font ?? UIFont.systemFont(ofSize: currentTypography.metadataSize)
      let lineH = PostRowMetrics.pixelCeil(nameFont.lineHeight, displayScale: scale)
      let metaH = PostRowMetrics.pixelCeil(metaFont.lineHeight, displayScale: scale)

      let dateWidth: CGFloat =
        dateLabel.isHidden
        ? 0 : ceil(dateLabel.sizeThatFits(CGSize(width: usableWidth, height: metaH)).width)
      let gap = PostRowMetrics.headerNameBadgeSpacing
      let translationWidth = translationControl.isHidden ? 0 : translationControl.contentWidth
      let authorMaxWidth = max(
        1, usableWidth - (dateWidth > 0 ? dateWidth + gap : 0) - translationWidth)
      let badgeSize =
        showsBadge ? verifiedBadgeView.sizeThatFits(CGSize(width: 24, height: lineH)) : .zero
      let badgeReserve = showsBadge ? gap + badgeSize.width : 0
      // The name keeps its room first; the handle takes what is left.
      let nameW = min(
        max(1, authorMaxWidth - badgeReserve),
        ceil(nameLabel.sizeThatFits(CGSize(width: authorMaxWidth, height: lineH)).width))
      let handleRoom = authorMaxWidth - nameW - badgeReserve - gap
      // Shown whole or not at all, as SwiftUI's `ViewThatFits` does.
      let handleNatural =
        hasHandle
        ? ceil(
          handleLabel.sizeThatFits(CGSize(width: .greatestFiniteMagnitude, height: metaH)).width)
        : 0
      let handleW: CGFloat = hasHandle && handleNatural <= handleRoom ? handleNatural : 0
      let authorW = nameW + badgeReserve + (handleW > 0 ? gap + handleW : 0)
      // Smaller text sits on the name's baseline, as SwiftUI's firstTextBaseline places it.
      let metaY = max(0, nameFont.ascender - metaFont.ascender)

      authorButton.frame = PostRowMetrics.mirroredRect(
        leadingX: 0, y: 0, width: authorW, height: lineH, containerWidth: width, isRTL: isRTL)
      func place(_ view: UIView, leadingX: CGFloat, y: CGFloat, size: CGSize) {
        view.frame = PostRowMetrics.mirroredRect(
          leadingX: leadingX, y: y, width: size.width, height: size.height,
          containerWidth: authorW, isRTL: isRTL)
      }
      place(nameLabel, leadingX: 0, y: 0, size: CGSize(width: nameW, height: lineH))
      if showsBadge {
        // On the name's baseline, as a symbol set in text sits.
        let badgeBaseline = verifiedBadgeView.image?.baselineOffsetFromBottom ?? 0
        place(
          verifiedBadgeView, leadingX: nameW + gap,
          y: nameFont.ascender - badgeSize.height + badgeBaseline, size: badgeSize)
      }
      handleLabel.isHidden = handleW == 0
      if handleW > 0 {
        place(
          handleLabel, leadingX: nameW + badgeReserve + gap, y: metaY,
          size: CGSize(width: handleW, height: metaH))
      }

      if !dateLabel.isHidden {
        dateLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: authorW + gap, y: metaY, width: dateWidth, height: metaH,
          containerWidth: width, isRTL: isRTL)
      }
      if !translationControl.isHidden {
        let leading = authorW + (dateWidth > 0 ? gap + dateWidth : 0)
        translationControl.frame = PostRowMetrics.mirroredRect(
          leadingX: leading, y: 0, width: translationWidth, height: lineH,
          containerWidth: width, isRTL: isRTL)
        translationControl.layoutParts(height: lineH, baseline: nameFont.ascender, isRTL: isRTL)
      }
    }

    @objc private func handleAuthorTap() {
      onTapAuthor?()
    }
  }

  extension NativePostHeaderView: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      guard let view = interaction.view else { return nil }
      return UIPointerStyle(effect: .highlight(UITargetedPreview(view: view)))
    }
  }

  /// The UIKit twin of `PostSocialContextLabel` ("Pinned", "Name reposted"): the symbol
  /// right-aligned in the avatar column, the text on the name's leading edge, at the metadata
  /// step. A reposted line opens the reposter; a pinned one is only read.
  @MainActor final class NativeSocialContextControl: ReadingPressControl {
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private var columnSpacing = ReadingStyle.columnSpacing
    private var isRTL = false
    private var onTap: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      isAccessibilityElement = true
      iconView.tintColor = .secondaryLabel
      iconView.contentMode = .center
      iconView.isUserInteractionEnabled = false
      addSubview(iconView)
      titleLabel.textColor = .secondaryLabel
      titleLabel.lineBreakMode = .byTruncatingTail
      titleLabel.isUserInteractionEnabled = false
      addSubview(titleLabel)
      addTarget(self, action: #selector(handleTap), for: .touchUpInside)
      addInteraction(UIPointerInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    /// `onTap` nil makes the line plain text that a tap passes through to the post.
    func configure(
      title: String,
      systemImage: String,
      identifier: String,
      metadataSize: CGFloat,
      columnSpacing: CGFloat,
      isRTL: Bool,
      enabled: Bool = true,
      onTap: (() -> Void)?
    ) {
      self.onTap = onTap
      self.columnSpacing = columnSpacing
      self.isRTL = isRTL
      isUserInteractionEnabled = onTap != nil
      isEnabled = enabled
      accessibilityIdentifier = identifier
      accessibilityLabel = title
      accessibilityTraits = onTap != nil ? .button : .staticText
      titleLabel.font = .systemFont(ofSize: metadataSize, weight: .medium)
      titleLabel.text = title
      titleLabel.textAlignment = isRTL ? .right : .left
      iconView.image = PostMenuUIKitBuilder.symbolImage(systemImage)?
        .withConfiguration(
          UIImage.SymbolConfiguration(font: .systemFont(ofSize: metadataSize, weight: .medium)))
      setNeedsLayout()
    }

    func prepareForReuse() {
      onTap = nil
      titleLabel.text = nil
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let width = bounds.width
      let height = bounds.height
      let iconSize = iconView.image?.size ?? .zero
      let column = ReadingStyle.avatar
      iconView.frame = PostRowMetrics.mirroredRect(
        leadingX: column - iconSize.width, y: (height - iconSize.height) / 2,
        width: iconSize.width, height: iconSize.height, containerWidth: width, isRTL: isRTL)
      let textX = column + columnSpacing
      let lineHeight = ceil(titleLabel.font.lineHeight)
      titleLabel.frame = PostRowMetrics.mirroredRect(
        leadingX: textX, y: (height - lineHeight) / 2, width: max(1, width - textX),
        height: lineHeight, containerWidth: width, isRTL: isRTL)
    }

    @objc private func handleTap() {
      onTap?()
    }
  }

  extension NativeSocialContextControl: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      UIPointerStyle(effect: .highlight(UITargetedPreview(view: self)))
    }
  }
#endif

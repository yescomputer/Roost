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
  @MainActor final class NativeAvatarButton: UIControl {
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

    deinit { loadTask?.cancel() }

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
          let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
          if loaded.source == .network && !reduceMotion && self.imageView.image == nil {
            UIView.transition(
              with: self.imageView, duration: 0.15, options: .transitionCrossDissolve
            ) {
              self.imageView.image = UIImage(cgImage: loaded.decoded.image)
            }
          } else {
            self.imageView.image = UIImage(cgImage: loaded.decoded.image)
          }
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

  /// Native UIKit author name, verified badge, `@username`, and date header row.
  /// Shares typography, spacing, baseline alignment, and accessibility identifiers with
  /// `TimelinePostView.postHeaderRow`.
  @MainActor final class NativePostHeaderView: UIView {
    private let authorButton = UIControl()
    private let nameLabel = UILabel()
    private let verifiedBadgeView = UIImageView()
    private let handleLabel = UILabel()
    private let dateLabel = UILabel()

    private var currentDate: Date?
    private var currentLocale: Locale = .current
    private var currentTypography = ReadingTypography()
    private var showsHandle = true
    private var showsBadge = false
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

      nameLabel.numberOfLines = 1
      nameLabel.lineBreakMode = .byTruncatingTail
      nameLabel.textColor = .label
      nameLabel.isUserInteractionEnabled = false
      authorButton.addSubview(nameLabel)

      verifiedBadgeView.contentMode = .scaleAspectFit
      verifiedBadgeView.isUserInteractionEnabled = false
      verifiedBadgeView.isAccessibilityElement = false
      verifiedBadgeView.accessibilityIdentifier = "author-verified-badge"
      verifiedBadgeView.image = PostMenuUIKitBuilder.symbolImage("checkmark.seal.fill")
      authorButton.addSubview(verifiedBadgeView)

      handleLabel.numberOfLines = 1
      handleLabel.lineBreakMode = .byTruncatingTail
      handleLabel.textColor = .secondaryLabel
      handleLabel.isUserInteractionEnabled = false
      authorButton.addSubview(handleLabel)

      dateLabel.numberOfLines = 1
      dateLabel.textColor = .secondaryLabel
      dateLabel.isUserInteractionEnabled = false
      addSubview(dateLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      author: UserRowModel?,
      createdAt: Date?,
      typography: ReadingTypography,
      accent: UIColor,
      showAuthorHandle: Bool,
      showVerificationBadge: Bool,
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

      guard let author else {
        authorButton.isHidden = true
        dateLabel.isHidden = true
        return
      }
      authorButton.isHidden = false
      nameLabel.font = UIFont.systemFont(ofSize: typography.nameSize, weight: .semibold)
      nameLabel.text = author.name

      showsBadge = author.verified == true && showVerificationBadge
      verifiedBadgeView.isHidden = !showsBadge
      if showsBadge {
        verifiedBadgeView.tintColor = accent
        verifiedBadgeView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
          textStyle: .caption1)
      }

      if let username = author.username, showAuthorHandle {
        showsHandle = true
        handleLabel.isHidden = false
        handleLabel.font = UIFont.systemFont(ofSize: typography.metadataSize)
        handleLabel.text = "@" + username
      } else {
        showsHandle = false
        handleLabel.isHidden = true
        handleLabel.text = nil
      }

      if showsHandle, let username = author.username {
        authorButton.accessibilityLabel = "\(author.name), @\(username)"
      } else {
        authorButton.accessibilityLabel = author.name
      }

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
      if ReadingDateFormat.style(for: date, now: now) == .relative {
        dateLabel.text = ReadingDateFormat.narrowRelative(min(date, now), locale: currentLocale)
          .format(now)
      } else {
        dateLabel.text = ReadingDateFormat.absolute(
          date, now: now, includesTime: false, alwaysYear: false, locale: currentLocale)
      }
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
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      guard !authorButton.isHidden else { return }
      let width = bounds.width
      let scale = max(1, traitCollection.displayScale)
      let trailingReserve = PostRowMetrics.headerMenuTrailingReservation(
        showsHeaderMenu: hasHeaderMenu)
      let usableWidth = max(1, width - trailingReserve)

      let nameFont =
        nameLabel.font ?? UIFont.systemFont(ofSize: currentTypography.nameSize, weight: .semibold)
      let metaFont = dateLabel.font ?? UIFont.systemFont(ofSize: currentTypography.metadataSize)
      let nameH = PostRowMetrics.pixelCeil(nameFont.lineHeight, displayScale: scale)
      let metaH = PostRowMetrics.pixelCeil(metaFont.lineHeight, displayScale: scale)

      let dateWidth: CGFloat
      if !dateLabel.isHidden {
        dateWidth = min(
          usableWidth * 0.45,
          ceil(dateLabel.sizeThatFits(CGSize(width: usableWidth, height: metaH)).width))
      } else {
        dateWidth = 0
      }

      let authorMaxWidth = max(
        1,
        usableWidth - (dateWidth > 0 ? dateWidth + PostRowMetrics.headerTrailingMinSpacing + 8 : 0))

      let badgeSize: CGSize =
        showsBadge
        ? verifiedBadgeView.sizeThatFits(CGSize(width: 24, height: nameH))
        : .zero
      let badgeReserve =
        showsBadge ? (PostRowMetrics.headerNameBadgeSpacing + badgeSize.width) : 0
      let nameNatural = ceil(
        nameLabel.sizeThatFits(CGSize(width: max(1, authorMaxWidth - badgeReserve), height: nameH))
          .width)
      let nameW = min(max(1, authorMaxWidth - badgeReserve), nameNatural)
      let handleW: CGFloat =
        showsHandle
        ? min(
          authorMaxWidth,
          ceil(handleLabel.sizeThatFits(CGSize(width: authorMaxWidth, height: metaH)).width))
        : 0
      let authorW = min(authorMaxWidth, max(nameW + badgeReserve, handleW))

      // Match SwiftUI's firstTextBaseline alignment between authorLabel and ReadingDate.
      let baselineShift: CGFloat = {
        guard showsBadge, !dateLabel.isHidden else { return 0 }
        let captionFont = UIFont.preferredFont(
          forTextStyle: .caption1, compatibleWith: traitCollection)
        let captionH = PostRowMetrics.pixelCeil(captionFont.lineHeight, displayScale: scale)
        let badgeBaseline = (nameH - captionH) / 2 + captionFont.ascender
        return max(
          0, PostRowMetrics.pixelCeil(metaFont.ascender - badgeBaseline, displayScale: scale))
      }()
      let authorH =
        showsHandle ? (nameH + PostRowMetrics.headerNameHandleSpacing + metaH) : nameH

      let authorFrame = PostRowMetrics.mirroredRect(
        leadingX: 0, y: baselineShift, width: authorW, height: authorH,
        containerWidth: width, isRTL: isRTL)
      authorButton.frame = authorFrame

      if isRTL {
        nameLabel.frame = CGRect(x: authorW - nameW, y: 0, width: nameW, height: nameH)
        if showsBadge {
          let bx = nameLabel.frame.minX - PostRowMetrics.headerNameBadgeSpacing - badgeSize.width
          verifiedBadgeView.frame = CGRect(
            x: bx, y: (nameH - badgeSize.height) / 2,
            width: badgeSize.width, height: badgeSize.height)
        }
        if showsHandle {
          handleLabel.frame = CGRect(
            x: authorW - handleW, y: nameH + PostRowMetrics.headerNameHandleSpacing,
            width: handleW, height: metaH)
        }
      } else {
        nameLabel.frame = CGRect(x: 0, y: 0, width: nameW, height: nameH)
        if showsBadge {
          let bx = nameLabel.frame.maxX + PostRowMetrics.headerNameBadgeSpacing
          verifiedBadgeView.frame = CGRect(
            x: bx, y: (nameH - badgeSize.height) / 2,
            width: badgeSize.width, height: badgeSize.height)
        }
        if showsHandle {
          handleLabel.frame = CGRect(
            x: 0, y: nameH + PostRowMetrics.headerNameHandleSpacing,
            width: handleW, height: metaH)
        }
      }

      if !dateLabel.isHidden {
        let dateY = max(0, baselineShift + nameFont.ascender - metaFont.ascender)
        let dateLeadingX = usableWidth - dateWidth
        dateLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: dateLeadingX, y: dateY, width: dateWidth, height: metaH,
          containerWidth: width, isRTL: isRTL)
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

  /// Native UIKit reposted-by button matching `TimelinePostView`'s 32 pt full-width tap row.
  @MainActor final class NativeRepostedByButton: UIButton {
    var onTap: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      accessibilityIdentifier = "post-reposted-by"
      contentHorizontalAlignment = .leading
      tintColor = .secondaryLabel
      setTitleColor(.secondaryLabel, for: .normal)
      titleLabel?.lineBreakMode = .byTruncatingTail
      setImage(PostMenuUIKitBuilder.symbolImage("arrow.2.squarepath"), for: .normal)
      addTarget(self, action: #selector(handleTap), for: .touchUpInside)
      addInteraction(UIPointerInteraction(delegate: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      repostedBy: String,
      enabled: Bool,
      metadataSize: CGFloat,
      isRTL: Bool,
      onTap: @escaping () -> Void
    ) {
      self.onTap = onTap
      isEnabled = enabled
      semanticContentAttribute = isRTL ? .forceRightToLeft : .forceLeftToRight
      contentHorizontalAlignment = isRTL ? .right : .left
      let font = UIFont.systemFont(ofSize: metadataSize, weight: .medium)
      titleLabel?.font = font
      setPreferredSymbolConfiguration(
        UIImage.SymbolConfiguration(pointSize: metadataSize, weight: .medium),
        forImageIn: .normal)
      setTitle(" " + String(localized: "\(repostedBy) reposted"), for: .normal)
    }

    func prepareForReuse() {
      onTap = nil
      setTitle(nil, for: .normal)
    }

    @objc private func handleTap() {
      onTap?()
    }
  }

  extension NativeRepostedByButton: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      UIPointerStyle(effect: .highlight(UITargetedPreview(view: self)))
    }
  }
#endif

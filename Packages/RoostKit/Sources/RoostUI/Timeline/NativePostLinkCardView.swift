#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostLinks
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Native UIKit link preview card (`.summary`, `.summaryLargeImage`, `.unknown`) matching
  /// SwiftUI `PostCardView` and sharing `PostCardGeometry` and `TimelineImageRequestPlanner`.
  @MainActor final class NativePostLinkCardView: UIView {
    private let coverBackgroundView = UIView()
    private let imageView = UIImageView()
    private let unknownIconView = UIImageView()
    private let unknownLabel = UILabel()
    private let titleLabel = UILabel()
    private let hostLabel = UILabel()

    private var destinationURL: URL?
    private var shownKind: PostCard.Kind = .summary
    private var hasImage = false
    private var coverAspect: CGFloat = PostCardGeometry.defaultAspect
    private var coverFillsMode = true
    private var isRTL = false
    private var onOpenURL: ((URL) -> Void)?

    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var currentRequestIdentity: ImageRequest.Identity?

    override init(frame: CGRect) {
      super.init(frame: frame)
      layer.cornerRadius = ReadingStyle.cardRadius
      layer.cornerCurve = .continuous
      clipsToBounds = true
      isAccessibilityElement = true
      accessibilityTraits = .link
      accessibilityIdentifier = "post-link-card"

      coverBackgroundView.isUserInteractionEnabled = false
      coverBackgroundView.isHidden = true
      addSubview(coverBackgroundView)

      imageView.clipsToBounds = true
      imageView.isUserInteractionEnabled = false
      imageView.isHidden = true
      addSubview(imageView)

      unknownIconView.contentMode = .scaleAspectFit
      unknownIconView.tintColor = .label
      unknownIconView.isUserInteractionEnabled = false
      unknownIconView.isHidden = true
      addSubview(unknownIconView)

      unknownLabel.textColor = .label
      unknownLabel.numberOfLines = 0
      unknownLabel.isUserInteractionEnabled = false
      unknownLabel.isHidden = true
      addSubview(unknownLabel)

      titleLabel.textColor = .label
      titleLabel.numberOfLines = 2
      titleLabel.lineBreakMode = .byTruncatingTail
      titleLabel.isUserInteractionEnabled = false
      titleLabel.isHidden = true
      addSubview(titleLabel)

      hostLabel.numberOfLines = 1
      hostLabel.lineBreakMode = .byTruncatingTail
      hostLabel.isUserInteractionEnabled = false
      hostLabel.isHidden = true
      addSubview(hostLabel)

      let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
      addGestureRecognizer(tap)
      addInteraction(UIPointerInteraction(delegate: self))

      updateColors()
      registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
        (view: NativePostLinkCardView, _: UITraitCollection) in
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
      let quat = UIColor.quaternaryLabel.resolvedColor(with: traitCollection)
      let baseAlpha = quat.cgColor.alpha
      backgroundColor = quat.withAlphaComponent(baseAlpha * 0.3)
      layer.applyHairline(traitCollection)
      coverBackgroundView.backgroundColor = coverFillsMode ? .clear : .quaternarySystemFill
    }

    @objc private func handleTap() {
      guard let url = destinationURL else { return }
      onOpenURL?(url)
    }

    // The card, not the row under it, shows the press (`ReadingPress`); the list's delayed
    // content touches cancel it when the finger scrolls instead.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
      ReadingPress.dim(self, pressed: true)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
      ReadingPress.dim(self, pressed: false)
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
      ReadingPress.dim(self, pressed: false)
    }

    func configure(
      card: PostCard,
      destination: URL,
      compact: Bool,
      owner: AccountRef,
      availableWidth: CGFloat,
      scale: CGFloat,
      isRTL: Bool,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment,
      onOpenURL: @escaping (URL) -> Void,
      onDecodedAspectRatioChanged: @escaping () -> Void
    ) {
      self.destinationURL = destination
      self.isRTL = isRTL
      self.onOpenURL = onOpenURL
      self.shownKind = PostCardGeometry.shownKind(card: card, compact: compact)

      let display = environment.readingDisplay
      // The card's text keeps the post's sizes: the title as the author's name, the site as
      // the post's metadata.
      let subheadline = UIFont.systemFont(ofSize: display.typography.nameSize)
      let titleFont = UIFont.systemFont(ofSize: display.typography.nameSize, weight: .semibold)
      let footnote = UIFont.systemFont(ofSize: display.typography.metadataSize)

      let hostText = PostCardGeometry.displayHost(card, url: destination)
      let a11yParts = [card.title, card.summary, hostText].compactMap { value -> String? in
        guard let value, !value.isEmpty else { return nil }
        return value
      }
      accessibilityLabel = a11yParts.joined(separator: ", ")

      switch shownKind {
      case .unknown, .poll:
        hasImage = false
        coverBackgroundView.isHidden = true
        imageView.isHidden = true
        cancelImageLoad()
        titleLabel.isHidden = true
        hostLabel.isHidden = true

        unknownIconView.isHidden = false
        unknownIconView.image = PostMenuUIKitBuilder.symbolImage("link")?
          .withConfiguration(UIImage.SymbolConfiguration(font: subheadline))
        unknownIconView.tintColor = .label
        unknownLabel.isHidden = false
        unknownLabel.font = subheadline
        unknownLabel.text = card.title ?? card.summary ?? hostText

      case .summary, .summaryLargeImage:
        unknownIconView.isHidden = true
        unknownLabel.isHidden = true
        unknownLabel.text = nil

        // As X draws it: the site above a two-line title; the summary stands in only for a
        // missing title.
        if let title = card.title ?? card.summary {
          titleLabel.isHidden = false
          titleLabel.font = titleFont
          titleLabel.text = title
        } else {
          titleLabel.isHidden = true
          titleLabel.text = nil
        }
        hostLabel.isHidden = false
        hostLabel.font = footnote
        hostLabel.textColor = .secondaryLabel
        hostLabel.text = hostText

        if let image = card.image {
          hasImage = true
          imageView.isHidden = false
          let resource = try? ImageVariantResolver.resolve(image.url)
          let mediaLayout = environment.readingServices.mediaLayout
          let locked = resource.flatMap {
            mediaLayout?.aspectRatio(for: $0.identity, account: owner.id)
          }
          coverAspect = PostCardGeometry.resolvedAspect(image: image, lockedAspect: locked)

          let isCover = shownKind == .summaryLargeImage
          if isCover {
            coverFillsMode = PostCardGeometry.coverFills(
              aspect: coverAspect, width: availableWidth)
            imageView.contentMode = coverFillsMode ? .scaleAspectFill : .scaleAspectFit
            coverBackgroundView.isHidden = false
            updateColors()
          } else {
            coverFillsMode = true
            imageView.contentMode = .scaleAspectFill
            coverBackgroundView.isHidden = true
          }

          let dimension = isCover ? availableWidth : PostCardGeometry.thumbnailSize
          let request = resource.flatMap {
            TimelineImageRequestPlanner.cardImageRequest(
              image: image,
              resource: $0,
              dimension: dimension,
              owner: owner,
              imageQuality: display.imageQuality,
              environment: dependencies.mediaEnvironment,
              scale: scale)
          }
          loadImage(
            request: request,
            image: image,
            resource: resource,
            owner: owner,
            images: dependencies.images,
            mediaLayout: mediaLayout,
            onDecodedAspectRatioChanged: onDecodedAspectRatioChanged)
        } else {
          hasImage = false
          coverBackgroundView.isHidden = true
          imageView.isHidden = true
          cancelImageLoad()
        }

      case .audioSpace, .broadcast:
        // AudioSpace and Broadcast cards stay hosted via TimelineNativeRowEligibility.
        hasImage = false
        coverBackgroundView.isHidden = true
        imageView.isHidden = true
        cancelImageLoad()
        unknownIconView.isHidden = true
        unknownLabel.isHidden = true
        titleLabel.isHidden = true
        hostLabel.isHidden = true
      }

      setNeedsLayout()
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
      let inset = ReadingStyle.cardInset
      let innerW = max(1, width - 2 * inset)
      let scale = max(1, traitCollection.displayScale)
      func snap(_ v: CGFloat) -> CGFloat { PostRowMetrics.pixelCeil(v, displayScale: scale) }

      switch shownKind {
      case .unknown, .poll:
        let iconW = unknownIconView.sizeThatFits(CGSize(width: 24, height: 24)).width
        let textW = max(1, innerW - iconW - 6)
        let textH = snap(
          unknownLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height)
        return max(PostCardGeometry.minHeight, textH + 2 * inset)

      case .summary:
        let textW =
          hasImage
          ? max(1, innerW - PostCardGeometry.thumbnailSize - PostCardGeometry.summarySpacing)
          : innerW
        let textH = measuredTextBlockHeight(width: textW, scale: scale)
        let rowH = max(hasImage ? PostCardGeometry.thumbnailSize : 0, textH)
        return max(PostCardGeometry.minHeight, rowH + 2 * inset)

      case .summaryLargeImage:
        let coverH =
          hasImage
          ? PostCardGeometry.coverHeight(aspect: coverAspect, availableWidth: width)
          : 0
        let textH = measuredTextBlockHeight(width: innerW, scale: scale)
        return max(PostCardGeometry.minHeight, coverH + textH + 2 * inset)

      case .audioSpace, .broadcast:
        return PostCardGeometry.minHeight
      }
    }

    private func measuredTextBlockHeight(width: CGFloat, scale: CGFloat) -> CGFloat {
      func snap(_ v: CGFloat) -> CGFloat { PostRowMetrics.pixelCeil(v, displayScale: scale) }
      var y: CGFloat = 0
      if !hostLabel.isHidden { y += snap(hostLabel.font.lineHeight) }
      if !titleLabel.isHidden {
        if y > 0 { y += PostCardGeometry.headlineSpacing }
        y += snap(
          titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
      }
      return y
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let w = bounds.width
      let h = bounds.height
      guard w > 0, h > 0 else { return }
      let inset = ReadingStyle.cardInset
      let innerW = max(1, w - 2 * inset)
      let scale = max(1, traitCollection.displayScale)
      // A summary's thumbnail sits inside the card, so its corner follows the card's; a cover
      // reaches the card's edge and takes the card's own clipping.
      let thumbnail = shownKind == .summary && hasImage
      imageView.layer.cornerRadius = thumbnail ? ReadingStyle.concentric() : 0
      imageView.layer.cornerCurve = .continuous
      if thumbnail {
        imageView.layer.applyHairline(traitCollection)
      } else {
        imageView.layer.borderWidth = 0
      }

      switch shownKind {
      case .unknown, .poll:
        let iconSize = unknownIconView.sizeThatFits(CGSize(width: 24, height: 24))
        let gap: CGFloat = 6
        let textW = max(1, innerW - iconSize.width - gap)
        let textH = PostRowMetrics.pixelCeil(
          unknownLabel.sizeThatFits(CGSize(width: textW, height: .greatestFiniteMagnitude)).height,
          displayScale: scale)
        let y = max(inset, (h - textH) / 2)
        let lineH = unknownLabel.font.lineHeight
        unknownIconView.frame = PostRowMetrics.mirroredRect(
          leadingX: inset, y: y + (lineH - iconSize.height) / 2,
          width: iconSize.width, height: iconSize.height, containerWidth: w, isRTL: isRTL)
        unknownLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: inset + iconSize.width + gap, y: y, width: textW, height: textH,
          containerWidth: w, isRTL: isRTL)

      case .summary:
        let thumb = PostCardGeometry.thumbnailSize
        let textLeading = hasImage ? inset + thumb + PostCardGeometry.summarySpacing : inset
        let textW = max(1, w - inset - textLeading)
        let textH = measuredTextBlockHeight(width: textW, scale: scale)
        if hasImage {
          let thumbY = (h - thumb) / 2
          imageView.frame = PostRowMetrics.mirroredRect(
            leadingX: inset, y: thumbY, width: thumb, height: thumb,
            containerWidth: w, isRTL: isRTL)
        }
        let textY = max(inset, (h - textH) / 2)
        layoutTextBlock(leadingX: textLeading, topY: textY, width: textW, scale: scale)

      case .summaryLargeImage:
        var y: CGFloat = 0
        if hasImage {
          let coverH = PostCardGeometry.coverHeight(aspect: coverAspect, availableWidth: w)
          let coverRect = CGRect(x: 0, y: 0, width: w, height: coverH)
          coverBackgroundView.frame = coverRect
          imageView.frame = coverRect
          y = coverH
        }
        layoutTextBlock(leadingX: inset, topY: y + inset, width: innerW, scale: scale)

      case .audioSpace, .broadcast:
        break
      }
    }

    private func layoutTextBlock(leadingX: CGFloat, topY: CGFloat, width: CGFloat, scale: CGFloat) {
      let containerW = bounds.width
      func snap(_ v: CGFloat) -> CGFloat { PostRowMetrics.pixelCeil(v, displayScale: scale) }
      var y = topY
      if !hostLabel.isHidden {
        let h = snap(hostLabel.font.lineHeight)
        hostLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: leadingX, y: y, width: width, height: h,
          containerWidth: containerW, isRTL: isRTL)
        y += h + PostCardGeometry.headlineSpacing
      }
      if !titleLabel.isHidden {
        let h = snap(
          titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        titleLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: leadingX, y: y, width: width, height: h,
          containerWidth: containerW, isRTL: isRTL)
      }
    }

    private func loadImage(
      request: ImageRequest?,
      image: PostCard.Image,
      resource: RoostMedia.ImageResource?,
      owner: AccountRef,
      images: any ImageLoading,
      mediaLayout: MediaLayoutModel?,
      onDecodedAspectRatioChanged: @escaping () -> Void
    ) {
      guard let request else {
        cancelImageLoad()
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
      let needsDimensionLock = (image.width ?? 0) <= 0 || (image.height ?? 0) <= 0
      let resourceIdentity = resource?.identity

      loadTask = Task { @MainActor [weak self, images] in
        var satisfied = false
        if let preview = try? await images.preview(request) {
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          self.applyDecodedImage(
            preview,
            needsDimensionLock: needsDimensionLock,
            resourceIdentity: resourceIdentity,
            owner: owner,
            mediaLayout: mediaLayout,
            animated: false,
            onDecodedAspectRatioChanged: onDecodedAspectRatioChanged)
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
          let reduceMotion = unsafe UIAccessibility.isReduceMotionEnabled
          self.applyDecodedImage(
            loaded,
            needsDimensionLock: needsDimensionLock,
            resourceIdentity: resourceIdentity,
            owner: owner,
            mediaLayout: mediaLayout,
            animated: loaded.source == .network && !reduceMotion && self.imageView.image == nil,
            onDecodedAspectRatioChanged: onDecodedAspectRatioChanged)
          self.loadTask = nil
        } catch {
          if let self, self.loadGeneration == token { self.loadTask = nil }
        }
      }
    }

    private func applyDecodedImage(
      _ loaded: LoadedImage,
      needsDimensionLock: Bool,
      resourceIdentity: String?,
      owner: AccountRef,
      mediaLayout: MediaLayoutModel?,
      animated: Bool,
      onDecodedAspectRatioChanged: () -> Void
    ) {
      let uiImage = UIImage(cgImage: loaded.decoded.image)
      if animated {
        imageView.alpha = 0
        imageView.image = uiImage
        UIView.animate(withDuration: 0.18) { self.imageView.alpha = 1 }
      } else {
        imageView.alpha = 1
        imageView.image = uiImage
      }
      if needsDimensionLock, let resourceIdentity, let mediaLayout {
        let oldRatio = mediaLayout.aspectRatio(for: resourceIdentity, account: owner.id)
        mediaLayout.record(
          width: loaded.decoded.sourceWidth,
          height: loaded.decoded.sourceHeight,
          for: resourceIdentity,
          owner: owner)
        let newRatio = mediaLayout.aspectRatio(for: resourceIdentity, account: owner.id)
        if oldRatio != newRatio {
          if let newRatio { coverAspect = newRatio }
          onDecodedAspectRatioChanged()
        }
      }
    }

    private func cancelImageLoad() {
      loadTask?.cancel()
      loadTask = nil
      loadGeneration &+= 1
      currentRequestIdentity = nil
      imageView.image = nil
      imageView.alpha = 1
    }

    func prepareForReuse() {
      cancelImageLoad()
      destinationURL = nil
      onOpenURL = nil
      hasImage = false
      coverAspect = PostCardGeometry.defaultAspect
      coverFillsMode = true
      coverBackgroundView.isHidden = true
      imageView.isHidden = true
      unknownIconView.isHidden = true
      unknownLabel.text = nil
      unknownLabel.isHidden = true
      titleLabel.text = nil
      titleLabel.isHidden = true
      hostLabel.text = nil
      hostLabel.isHidden = true
      accessibilityLabel = nil
    }
  }

  extension NativePostLinkCardView: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction,
      styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      guard destinationURL != nil else { return nil }
      return UIPointerStyle(effect: .highlight(UITargetedPreview(view: self)))
    }
  }
#endif

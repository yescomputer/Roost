#if canImport(UIKit)
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Native UIKit sensitive-content warning mask matching `PostMediaWarningMask`.
  @MainActor final class NativePostMediaWarningMaskView: UIView {
    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .regular))
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let showButton = UIButton(type: .system)
    private var isRTL = false
    private var hasDetail = false
    private var onReveal: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      clipsToBounds = true
      layer.cornerRadius = ReadingStyle.cardRadius
      layer.cornerCurve = .continuous

      blurView.isUserInteractionEnabled = false
      addSubview(blurView)

      titleLabel.numberOfLines = 0
      titleLabel.textColor = .label
      titleLabel.accessibilityIdentifier = "post-media-warning"
      addSubview(titleLabel)

      detailLabel.numberOfLines = 0
      detailLabel.textColor = .secondaryLabel
      detailLabel.isHidden = true
      addSubview(detailLabel)

      showButton.setTitle(String(localized: "Show"), for: .normal)
      showButton.titleLabel?.font = UIFont.preferredFont(forTextStyle: .body)
      showButton.contentHorizontalAlignment = .leading
      showButton.accessibilityIdentifier = "post-media-warning-show"
      showButton.addTarget(self, action: #selector(handleReveal), for: .touchUpInside)
      addSubview(showButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configure(
      warning: PostMediaWarning, accent: UIColor, isRTL: Bool, onReveal: @escaping () -> Void
    ) {
      self.isRTL = isRTL
      self.onReveal = onReveal

      let headlineFont = UIFont.preferredFont(
        forTextStyle: .headline, compatibleWith: traitCollection)
      let attachment = NSTextAttachment()
      attachment.image = PostMenuUIKitBuilder.symbolImage("eye.slash")?
        .withConfiguration(UIImage.SymbolConfiguration(font: headlineFont))
        .withTintColor(.label, renderingMode: .alwaysOriginal)
      let titleText = warning.title ?? String(localized: "Content warning")
      let attributed = NSMutableAttributedString(attachment: attachment)
      attributed.append(
        NSAttributedString(
          string: " " + titleText,
          attributes: [.font: headlineFont, .foregroundColor: UIColor.label]))
      titleLabel.attributedText = attributed
      titleLabel.textAlignment = isRTL ? .right : .left

      if let text = warning.text, !text.isEmpty {
        hasDetail = true
        detailLabel.isHidden = false
        detailLabel.font = UIFont.preferredFont(
          forTextStyle: .subheadline, compatibleWith: traitCollection)
        detailLabel.text = text
        detailLabel.textAlignment = isRTL ? .right : .left
      } else {
        hasDetail = false
        detailLabel.isHidden = true
        detailLabel.text = nil
      }

      showButton.tintColor = accent
      showButton.setTitleColor(accent, for: .normal)
      showButton.titleLabel?.font = UIFont.preferredFont(
        forTextStyle: .body, compatibleWith: traitCollection)
      showButton.contentHorizontalAlignment = isRTL ? .right : .left
      setNeedsLayout()
    }

    func measuredHeight(forWidth width: CGFloat) -> CGFloat {
      let pad: CGFloat = 16
      let innerW = max(1, width - pad * 2)
      var y = pad
      let titleH = ceil(
        titleLabel.sizeThatFits(CGSize(width: innerW, height: .greatestFiniteMagnitude)).height)
      y += titleH
      if hasDetail {
        y += ReadingStyle.columnSpacing
        let detailH = ceil(
          detailLabel.sizeThatFits(CGSize(width: innerW, height: .greatestFiniteMagnitude)).height)
        y += detailH
      }
      y += ReadingStyle.columnSpacing
      let btnH = max(44, ceil(showButton.intrinsicContentSize.height))
      y += btnH + pad
      return y
    }

    func prepareForReuse() {
      onReveal = nil
      hasDetail = false
      titleLabel.attributedText = nil
      detailLabel.text = nil
      detailLabel.isHidden = true
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      blurView.frame = bounds
      let w = bounds.width
      let pad: CGFloat = 16
      let innerW = max(1, w - pad * 2)
      var y = pad

      let titleH = ceil(
        titleLabel.sizeThatFits(CGSize(width: innerW, height: .greatestFiniteMagnitude)).height)
      titleLabel.frame = PostRowMetrics.mirroredRect(
        leadingX: pad, y: y, width: innerW, height: titleH, containerWidth: w, isRTL: isRTL)
      y += titleH

      if hasDetail {
        y += ReadingStyle.columnSpacing
        let detailH = ceil(
          detailLabel.sizeThatFits(CGSize(width: innerW, height: .greatestFiniteMagnitude)).height)
        detailLabel.frame = PostRowMetrics.mirroredRect(
          leadingX: pad, y: y, width: innerW, height: detailH, containerWidth: w, isRTL: isRTL)
        y += detailH
      }

      y += ReadingStyle.columnSpacing
      let btnW = max(44, ceil(showButton.intrinsicContentSize.width))
      let btnH = max(44, ceil(showButton.intrinsicContentSize.height))
      showButton.frame = PostRowMetrics.mirroredRect(
        leadingX: pad, y: y, width: min(innerW, btnW), height: btnH,
        containerWidth: w, isRTL: isRTL)
    }

    @objc private func handleReveal() {
      onReveal?()
    }
  }

  /// Native UIKit media container rendering either a single media tile, a horizontal view-aligned
  /// multi-media carousel (with `"X of Y"` badge and `TimelineRowStateStore` persistence), or a
  /// sensitive-content warning mask. Reuses pooled `NativeMediaTileView` instances across rows.
  @MainActor final class NativePostMediaView: UIView {
    private let scrollView = UIScrollView()
    private let positionBadgeView = UIView()
    private let positionBadgeLabel = UILabel()
    private let warningMaskView = NativePostMediaWarningMaskView()
    private var tilePool: [NativeMediaTileView] = []
    private var activeTileCount = 0

    private var mediaItems: [Media] = []
    private var itemSizes: [CGSize] = []
    private var itemLeadingOffsets: [CGFloat] = []
    private var isMasked = false
    private var isRTL = false
    private var rowState: TimelineRowStateStore?
    private weak var playbackCoordinator: TimelineInlinePlaybackCoordinator?
    private var stateKey: TimelineRowStateKey?
    private var selectedMediaID: MediaIdentity?
    private var pendingRestoreTarget: MediaIdentity?
    private var didInitialCarouselLayout = false

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear

      scrollView.showsHorizontalScrollIndicator = false
      scrollView.showsVerticalScrollIndicator = false
      scrollView.decelerationRate = .fast
      scrollView.delegate = self
      scrollView.accessibilityIdentifier = "post-media-carousel"
      scrollView.isHidden = true
      addSubview(scrollView)

      positionBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.68)
      positionBadgeView.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
      positionBadgeView.layer.borderWidth = 0.5
      positionBadgeView.isUserInteractionEnabled = false
      positionBadgeView.isHidden = true
      addSubview(positionBadgeView)

      let baseCaption = UIFont.preferredFont(forTextStyle: .caption1)
      let descriptor = baseCaption.fontDescriptor.addingAttributes([
        .featureSettings: [
          [
            UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
            UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
          ]
        ]
      ])
      positionBadgeLabel.font = UIFont.systemFont(ofSize: baseCaption.pointSize, weight: .semibold)
      if let mono = UIFont(descriptor: descriptor, size: baseCaption.pointSize) as UIFont? {
        positionBadgeLabel.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(for: mono)
      }
      positionBadgeLabel.textColor = .white
      positionBadgeLabel.isUserInteractionEnabled = false
      positionBadgeLabel.accessibilityIdentifier = "post-media-position"
      positionBadgeView.addSubview(positionBadgeLabel)

      warningMaskView.isHidden = true
      addSubview(warningMaskView)

      // Pre-allocate 1 tile for the common single-media case; extra tiles grow lazily up to 4+.
      let first = NativeMediaTileView()
      first.isHidden = true
      addSubview(first)
      tilePool.append(first)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    func configureWarningMask(
      warning: PostMediaWarning,
      accent: UIColor,
      isRTL: Bool,
      onReveal: @escaping () -> Void
    ) {
      self.isMasked = true
      self.isRTL = isRTL
      self.mediaItems = []
      self.activeTileCount = 0
      scrollView.isHidden = true
      positionBadgeView.isHidden = true
      for tile in tilePool {
        tile.prepareForReuse()
        tile.isHidden = true
      }
      warningMaskView.isHidden = false
      warningMaskView.configure(warning: warning, accent: accent, isRTL: isRTL, onReveal: onReveal)
      setNeedsLayout()
    }

    func measuredWarningHeight(forWidth width: CGFloat) -> CGFloat {
      warningMaskView.measuredHeight(forWidth: width)
    }

    func configureMedia(
      post: PostRowModel,
      itemID: TimelineListItemID,
      entry: EntryIdentity,
      childID: String,
      rowStateItem: TimelineRowStateKey.Item,
      rowStateKey: TimelineRowStateKey,
      columnWidth: CGFloat,
      scale: CGFloat,
      isRTL: Bool,
      revealedMediaWarning: Bool,
      dependencies: TimelineHostedCellDependencies,
      environment: TimelineHostedEnvironment,
      onOpenAltDescription: @escaping (String, Bool) -> Void,
      onOpenPost: @escaping (PostIdentity) -> Void,
      onSaveMedia: @escaping (Media, MediaDownloadSelection) -> Void,
      onDecodedAspectRatioChanged: @escaping () -> Void
    ) {
      let keyChanged = self.stateKey != rowStateKey
      self.isMasked = false
      self.isRTL = isRTL
      self.mediaItems = post.media
      self.rowState = environment.postContext.rowState
      self.playbackCoordinator = environment.postContext.inlinePlaybackCoordinator
      self.stateKey = rowStateKey

      warningMaskView.isHidden = true
      warningMaskView.prepareForReuse()

      let saved = rowState?.selectedMedia(for: rowStateKey)
      let validSaved = saved.flatMap { id in post.media.contains { $0.id == id } ? id : nil }
      let selectionChanged = !keyChanged && validSaved != selectedMediaID
      if keyChanged {
        selectedMediaID = validSaved
        pendingRestoreTarget = validSaved != post.media.first?.id ? validSaved : nil
        didInitialCarouselLayout = false
      } else if selectionChanged {
        selectedMediaID = validSaved
        if didInitialCarouselLayout {
          scrollToMedia(validSaved, animated: false)
        } else {
          pendingRestoreTarget = validSaved
        }
      }

      let activeID = selectedMediaID ?? post.media.first?.id
      let isCarousel = post.media.count > 1
      scrollView.isHidden = !isCarousel
      positionBadgeView.isHidden = !isCarousel

      while tilePool.count < post.media.count {
        let tile = NativeMediaTileView()
        tile.isHidden = true
        tilePool.append(tile)
      }

      let playbackContext: MediaPlaybackContext? = post.id.flatMap { postID in
        environment.mediaPlaybackResumeScope?.context(
          MediaPlaybackPlacement(entry: entry, child: childID, post: postID))
      }
      let galleryOrigin: GalleryZoomOrigin? = post.id.map { postID in
        GalleryZoomOrigin(
          page: dependencies.zoomScope.id,
          owner: post.owner,
          entry: entry,
          child: childID,
          post: postID,
          rowStateKey: TimelineRowStateKey(item: rowStateItem, placement: .post(postID)),
          carouselMediaIDs: post.media.map(\.id),
          scope: dependencies.zoomScope)
      }
      let playbackPlacement = post.id.map {
        MediaPlaybackPlacement(entry: entry, child: childID, post: $0)
      }

      activeTileCount = post.media.count
      for (index, media) in post.media.enumerated() {
        let tile = tilePool[index]
        let targetParent: UIView = isCarousel ? scrollView : self
        if tile.superview !== targetParent {
          targetParent.addSubview(tile)
        }
        tile.isHidden = false
        let zoomID = post.id.map { postID in
          ReadingZoomIdentity(
            page: dependencies.zoomScope.id,
            owner: post.owner,
            entry: entry,
            child: childID,
            post: postID,
            content: .media(media.id))
        }
        tile.configure(
          NativeMediaTileView.Configuration(
            media: media,
            post: post,
            itemID: itemID,
            columnWidth: columnWidth,
            scale: scale,
            isCarouselCurrent: !isCarousel || media.id == activeID,
            revealedMediaWarning: revealedMediaWarning,
            zoomIdentity: zoomID,
            zoomScope: dependencies.zoomScope,
            playbackContext: playbackContext,
            dependencies: dependencies,
            environment: environment,
            onOpenGallery: {
              [weak dependenciesModel = dependencies.model, weak scope = dependencies.zoomScope] in
              guard let dependenciesModel, let scope,
                dependenciesModel.renderingID == dependencies.renderingID,
                dependenciesModel.owns(query: dependencies.query, account: dependencies.account),
                scope.valid, scope.owner == dependencies.account
              else { return }
              dependencies.onOpenMedia(
                post, media, galleryOrigin, playbackPlacement, revealedMediaWarning)
            },
            onOpenAltDescription: onOpenAltDescription,
            onOpenPost: onOpenPost,
            onSaveMedia: onSaveMedia,
            onDecodedAspectRatioChanged: onDecodedAspectRatioChanged))
      }

      for index in post.media.count..<tilePool.count {
        tilePool[index].prepareForReuse()
        tilePool[index].isHidden = true
      }

      if isCarousel {
        updatePositionBadge()
        bringSubviewToFront(positionBadgeView)
        if selectionChanged {
          playbackCoordinator?.requestDeferredEvaluation()
        }
      }
      setNeedsLayout()
    }

    /// Synchronizes carousel scroll offset when external state (such as paging in the full-screen
    /// gallery before dismissal) updates `TimelineRowStateStore.selectedMedia`.
    func syncExternalCarouselSelection() {
      guard !isMasked, mediaItems.count > 1, let rowState, let stateKey else { return }
      let next = rowState.selectedMedia(for: stateKey)
      guard next != selectedMediaID else { return }
      selectedMediaID = next
      if didInitialCarouselLayout {
        scrollToMedia(next, animated: false)
      } else {
        pendingRestoreTarget = next
      }
      updatePositionBadge()
      updateTileCurrentFlags()
      playbackCoordinator?.requestDeferredEvaluation()
    }

    func applyItemSizes(_ sizes: [CGSize]) {
      itemSizes = sizes
      setNeedsLayout()
    }

    func endDisplay() {
      for idx in 0..<activeTileCount {
        tilePool[idx].endDisplay()
      }
    }

    func prepareForReuse() {
      isMasked = false
      mediaItems = []
      itemSizes = []
      itemLeadingOffsets = []
      activeTileCount = 0
      rowState = nil
      playbackCoordinator = nil
      stateKey = nil
      selectedMediaID = nil
      pendingRestoreTarget = nil
      didInitialCarouselLayout = false
      scrollView.isHidden = true
      scrollView.contentOffset = .zero
      positionBadgeView.isHidden = true
      warningMaskView.prepareForReuse()
      warningMaskView.isHidden = true
      for tile in tilePool {
        tile.prepareForReuse()
        tile.isHidden = true
      }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let w = bounds.width
      let h = bounds.height
      guard w > 0, h > 0 else { return }

      if isMasked {
        warningMaskView.frame = bounds
        return
      }

      guard activeTileCount > 0 else { return }

      if activeTileCount == 1 {
        let tile = tilePool[0]
        if tile.superview !== self { addSubview(tile) }
        tile.frame = bounds
        return
      }

      scrollView.frame = bounds
      let spacing = ReadingStyle.columnSpacing
      var offsets: [CGFloat] = []
      offsets.reserveCapacity(activeTileCount)
      var totalW: CGFloat = 0
      for idx in 0..<activeTileCount {
        let size =
          idx < itemSizes.count
          ? itemSizes[idx] : CGSize(width: w - PostMediaGeometry.carouselPeek, height: h)
        offsets.append(totalW)
        totalW += size.width
        if idx + 1 < activeTileCount { totalW += spacing }
      }
      itemLeadingOffsets = offsets
      scrollView.contentSize = CGSize(width: totalW, height: h)

      for idx in 0..<activeTileCount {
        let tile = tilePool[idx]
        if tile.superview !== scrollView { scrollView.addSubview(tile) }
        let size =
          idx < itemSizes.count
          ? itemSizes[idx] : CGSize(width: w - PostMediaGeometry.carouselPeek, height: h)
        let leadingX = offsets[idx]
        let x = isRTL ? (totalW - leadingX - size.width) : leadingX
        tile.frame = CGRect(x: x, y: 0, width: size.width, height: size.height)
      }

      if !didInitialCarouselLayout {
        didInitialCarouselLayout = true
        if let target = pendingRestoreTarget ?? selectedMediaID, target != mediaItems.first?.id {
          scrollToMedia(target, animated: false)
          pendingRestoreTarget = nil
        } else if isRTL {
          let maxX = max(0, totalW - w)
          scrollView.contentOffset = CGPoint(x: maxX, y: 0)
        }
      }

      let labelSize = positionBadgeLabel.sizeThatFits(CGSize(width: 120, height: 30))
      let badgeW = ceil(labelSize.width) + 16
      let badgeH = ceil(labelSize.height) + 10
      positionBadgeView.frame = PostRowMetrics.mirroredRect(
        leadingX: 8, y: 8, width: badgeW, height: badgeH, containerWidth: w, isRTL: isRTL)
      positionBadgeView.layer.cornerRadius = badgeH / 2
      positionBadgeLabel.frame = CGRect(
        x: 8, y: 5, width: ceil(labelSize.width), height: ceil(labelSize.height))
    }

    private func updatePositionBadge() {
      guard mediaItems.count > 1 else { return }
      let idx = mediaItems.firstIndex { $0.id == selectedMediaID } ?? 0
      positionBadgeLabel.text = String(localized: "\(idx + 1) of \(mediaItems.count)")
      setNeedsLayout()
    }

    private func updateTileCurrentFlags() {
      let activeID = selectedMediaID ?? mediaItems.first?.id
      for idx in 0..<activeTileCount {
        tilePool[idx].updateCarouselCurrent(mediaItems[idx].id == activeID)
      }
    }

    private func scrollToMedia(_ target: MediaIdentity?, animated: Bool) {
      guard mediaItems.count > 1, !itemLeadingOffsets.isEmpty else { return }
      let index = target.flatMap { id in mediaItems.firstIndex { $0.id == id } } ?? 0
      guard index < itemLeadingOffsets.count else { return }
      let maxOffsetX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
      let targetX: CGFloat
      if isRTL {
        let tileFrame = tilePool[index].frame
        targetX = min(maxOffsetX, max(0, tileFrame.maxX - scrollView.bounds.width))
      } else {
        targetX = min(maxOffsetX, max(0, itemLeadingOffsets[index]))
      }
      if abs(scrollView.contentOffset.x - targetX) > 1 {
        scrollView.setContentOffset(CGPoint(x: targetX, y: 0), animated: animated)
      }
    }

    private func nearestIndex(forOffsetX offsetX: CGFloat) -> Int {
      guard activeTileCount > 1 else { return 0 }
      var bestIdx = 0
      var bestDist = CGFloat.greatestFiniteMagnitude
      for idx in 0..<activeTileCount {
        let candidateX: CGFloat
        if isRTL {
          candidateX = max(0, tilePool[idx].frame.maxX - scrollView.bounds.width)
        } else if idx < itemLeadingOffsets.count {
          candidateX = itemLeadingOffsets[idx]
        } else {
          candidateX = 0
        }
        let dist = abs(candidateX - offsetX)
        if dist < bestDist {
          bestDist = dist
          bestIdx = idx
        }
      }
      return bestIdx
    }

    private func commitSelectedIndex(_ index: Int) {
      guard mediaItems.indices.contains(index) else { return }
      let nextID = mediaItems[index].id
      guard nextID != selectedMediaID else { return }
      selectedMediaID = nextID
      if let rowState, let stateKey {
        rowState.setSelectedMedia(nextID, for: stateKey)
      }
      updatePositionBadge()
      updateTileCurrentFlags()
      playbackCoordinator?.requestDeferredEvaluation()
    }
  }

  extension NativePostMediaView: UIScrollViewDelegate {
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      pendingRestoreTarget = nil
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      guard activeTileCount > 1, scrollView.bounds.width > 0 else { return }
      let currentIdx = mediaItems.firstIndex { $0.id == selectedMediaID } ?? 0
      let step: Int
      if abs(velocity.x) > 0.2 {
        let forward = isRTL ? (velocity.x < 0) : (velocity.x > 0)
        step = forward ? 1 : -1
      } else {
        let projectedX = unsafe targetContentOffset.pointee.x
        let nearest = nearestIndex(forOffsetX: projectedX)
        step = max(-1, min(1, nearest - currentIdx))
      }
      let targetIdx = max(0, min(activeTileCount - 1, currentIdx + step))
      let maxOffsetX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
      let snappedX: CGFloat
      if isRTL {
        snappedX = min(maxOffsetX, max(0, tilePool[targetIdx].frame.maxX - scrollView.bounds.width))
      } else if targetIdx < itemLeadingOffsets.count {
        snappedX = min(maxOffsetX, max(0, itemLeadingOffsets[targetIdx]))
      } else {
        snappedX = 0
      }
      unsafe targetContentOffset.pointee.x = snappedX
      commitSelectedIndex(targetIdx)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      commitSelectedIndex(nearestIndex(forOffsetX: scrollView.contentOffset.x))
      playbackCoordinator?.requestDeferredEvaluation()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate {
        commitSelectedIndex(nearestIndex(forOffsetX: scrollView.contentOffset.x))
        playbackCoordinator?.requestDeferredEvaluation()
      }
    }
  }
#endif

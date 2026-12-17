#if canImport(UIKit)
  import AVFoundation
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Single native media tile (photo, video, or animated GIF) reused inside `NativePostMediaView`.
  /// Shares `TimelineImageRequestPlanner.postMediaRequest`, `TimelineGalleryZoomRegistry`,
  /// `TimelineInlinePlaybackCoordinator`, `InlinePlaybackPolicy`, and `PostMenuBuilder.videoSaveNodes`.
  @MainActor final class NativeMediaTileView: UIView {
    struct Configuration {
      let media: Media
      let post: PostRowModel
      let itemID: TimelineListItemID
      let columnWidth: CGFloat
      let scale: CGFloat
      let isCarouselCurrent: Bool
      let revealedMediaWarning: Bool
      let zoomIdentity: ReadingZoomIdentity?
      let zoomScope: ReadingZoomScope?
      let playbackContext: MediaPlaybackContext?
      let dependencies: TimelineHostedCellDependencies
      let environment: TimelineHostedEnvironment
      let onOpenGallery: () -> Void
      let onOpenAltDescription: (String, Bool) -> Void
      let onOpenPost: (PostIdentity) -> Void
      let onSaveMedia: (Media, MediaDownloadSelection) -> Void
      let onDecodedAspectRatioChanged: () -> Void
    }

    struct PlaybackTaskInput: Equatable {
      let media: Media
      let owner: AccountRef
      let permitted: Bool
      let environment: MediaEnvironment
      let attempt: UInt64
      let quality: VideoQuality
      let selected: Bool
      let keepsPausedSession: Bool
      let suspended: Bool
      let context: MediaPlaybackContext?
    }

    // MARK: - Subviews

    let mediaContainerView = UIView()
    private let openControl = UIControl()
    let imageView = UIImageView()
    private let placeholderIcon = UIImageView()
    private let retryButton = UIButton(type: .system)
    let playerView = NativeInlinePlayerView()
    let bufferingIndicator = UIActivityIndicatorView(style: .medium)
    let playControl = BoundedPostControl()
    private let playBackdrop = OverMediaGlassBackdrop()
    private let retryBackdrop = OverMediaGlassBackdrop()
    private let altButton = UIButton(type: .system)
    private let altPillView = OverMediaGlassBackdrop()
    private let altPillLabel = UILabel()
    /// "Video unavailable" as a passive badge in the media's middle, as `InlineMediaTile` shows it.
    let failureBanner = UIView()
    private let failureLabel = UILabel()
    private let hairlineLayer = CAShapeLayer()

    // MARK: - State

    var config: Configuration?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration: UInt64 = 0
    private var currentRequestIdentity: ImageRequest.Identity?
    private var currentRequest: ImageRequest?
    private var lastReportedBounds: CGRect = .zero

    // Zoom anchor registration
    private let zoomToken = UUID()
    private weak var registeredZoomRegistry: TimelineGalleryZoomRegistry?
    private var registeredZoomIdentity: ReadingZoomIdentity?

    // Inline playback state (created lazily only for video / GIF media)
    var playbackModel: InlinePlaybackModel?
    weak var registeredPlaybackCoordinator: TimelineInlinePlaybackCoordinator?
    var registeredPlaybackID: UUID?
    var lastPlaybackTaskInput: PlaybackTaskInput?
    var playbackTask: Task<Void, Never>?
    var countdownTimer: Timer?
    var systemAutoplayEnabled: Bool = unsafe UIAccessibility.isVideoAutoplayEnabled
    private var autoplayObserver: (any NSObjectProtocol)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .clear
      clipsToBounds = true
      setupSubviews()
      setupInteractions()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
      if let observer = autoplayObserver {
        NotificationCenter.default.removeObserver(observer)
      }
      tearDownResources()
    }

    private func setupSubviews() {
      mediaContainerView.backgroundColor = .quaternarySystemFill
      mediaContainerView.clipsToBounds = true
      mediaContainerView.layer.cornerRadius = ReadingStyle.mediaRadius
      mediaContainerView.layer.cornerCurve = .continuous
      addSubview(mediaContainerView)

      openControl.backgroundColor = .clear
      openControl.isAccessibilityElement = true
      openControl.accessibilityTraits = .button
      openControl.accessibilityIdentifier = "post-media-open"
      openControl.addTarget(self, action: #selector(handleOpenTap), for: .touchUpInside)
      openControl.addInteraction(UIPointerInteraction(delegate: self))
      mediaContainerView.addSubview(openControl)

      imageView.contentMode = .scaleAspectFill
      imageView.clipsToBounds = true
      imageView.isUserInteractionEnabled = false
      openControl.addSubview(imageView)

      placeholderIcon.image = PostMenuUIKitBuilder.symbolImage("photo")
      placeholderIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
        textStyle: .title2)
      placeholderIcon.tintColor = .secondaryLabel
      placeholderIcon.contentMode = .center
      placeholderIcon.isUserInteractionEnabled = false
      placeholderIcon.isHidden = true
      openControl.addSubview(placeholderIcon)

      playerView.isHidden = true
      mediaContainerView.addSubview(playerView)

      bufferingIndicator.color = .white
      bufferingIndicator.isUserInteractionEnabled = false
      bufferingIndicator.accessibilityLabel = String(localized: "Loading video…")
      bufferingIndicator.accessibilityIdentifier = "inline-media-buffering"
      bufferingIndicator.hidesWhenStopped = true
      mediaContainerView.addSubview(bufferingIndicator)

      retryButton.tintColor = .white
      retryButton.setImage(
        PostMenuUIKitBuilder.symbolImage("arrow.clockwise")?.withConfiguration(
          UIImage.SymbolConfiguration(textStyle: .body).applying(
            UIImage.SymbolConfiguration(weight: .semibold))),
        for: .normal)
      // Controls over media are glass; passive badges keep the dark fill (`FloatingGlass`).
      retryButton.insertSubview(retryBackdrop, at: 0)
      retryButton.accessibilityIdentifier = "retry-image"
      retryButton.accessibilityLabel = String(localized: "Retry")
      retryButton.addTarget(self, action: #selector(handleRetryTap), for: .touchUpInside)
      retryButton.isHidden = true
      mediaContainerView.addSubview(retryButton)

      playControl.insertSubview(playBackdrop, at: 0)
      playControl.overrideUserInterfaceStyle = .dark
      playControl.contentStyle = .action
      playControl.horizontalPadding = 8
      playControl.isHidden = true
      mediaContainerView.addSubview(playControl)

      altButton.backgroundColor = .clear
      altButton.accessibilityIdentifier = "media-alt-description"
      altButton.accessibilityLabel = String(localized: "ALT")
      altButton.addTarget(self, action: #selector(handleAltTap), for: .touchUpInside)
      altButton.isHidden = true

      altButton.addSubview(altPillView)

      altPillLabel.font = MediaBadgeMetrics.font
      altPillLabel.adjustsFontForContentSizeCategory = true
      altPillLabel.textColor = .white
      altPillLabel.attributedText = NSAttributedString(
        string: String(localized: "ALT"),
        attributes: [.kern: 0.4, .foregroundColor: UIColor.white])
      altPillLabel.isUserInteractionEnabled = false
      altPillView.addSubview(altPillLabel)
      mediaContainerView.addSubview(altButton)

      hairlineLayer.fillColor = UIColor.clear.cgColor
      mediaContainerView.layer.addSublayer(hairlineLayer)

      failureBanner.isUserInteractionEnabled = false
      failureBanner.isHidden = true
      failureBanner.backgroundColor = UIColor.black.withAlphaComponent(0.68)
      failureBanner.layer.borderColor = UIColor.white.withAlphaComponent(0.2).cgColor
      failureBanner.layer.borderWidth = 0.5
      failureLabel.text = String(localized: "Video unavailable")
      failureLabel.font = MediaBadgeMetrics.font
      failureLabel.adjustsFontForContentSizeCategory = true
      failureLabel.textColor = .white
      failureBanner.addSubview(failureLabel)
      mediaContainerView.addSubview(failureBanner)

      registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
        (view: NativeMediaTileView, _: UITraitCollection) in
        view.updateHairlineColor()
      }
    }

    private func setupInteractions() {
      let contextMenu = UIContextMenuInteraction(delegate: self)
      mediaContainerView.addInteraction(contextMenu)

      autoplayObserver = NotificationCenter.default.addObserver(
        forName: unsafe UIAccessibility.videoAutoplayStatusDidChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.systemAutoplayEnabled = unsafe UIAccessibility.isVideoAutoplayEnabled
          self?.updatePlaybackCoordinatorMetadata()
          self?.setNeedsUpdateProperties()
        }
      }
    }

    // MARK: - Configuration

    func configure(_ configuration: Configuration) {
      let mediaChanged = config?.media.id != configuration.media.id
      let ownerChanged = config?.post.owner != configuration.post.owner
      self.config = configuration

      let media = configuration.media
      openControl.accessibilityLabel = media.alt ?? String(localized: "Post media")

      if let alt = media.alt, !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        altButton.isHidden = false
      } else {
        altButton.isHidden = true
      }

      syncZoomAnchor(
        identity: configuration.zoomIdentity,
        scope: configuration.zoomScope,
        registry: configuration.environment.postContext.galleryZoomRegistry)

      let resource = media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
      let request = resource.flatMap {
        TimelineImageRequestPlanner.postMediaRequest(
          media: media,
          resource: $0,
          columnWidth: configuration.columnWidth,
          owner: configuration.post.owner,
          imageQuality: configuration.environment.readingDisplay.imageQuality,
          environment: configuration.dependencies.mediaEnvironment,
          scale: configuration.scale,
          halfWidth: false)
      }
      loadPreviewImage(
        request: request,
        resource: resource,
        media: media,
        owner: configuration.post.owner,
        images: configuration.dependencies.images,
        mediaLayout: configuration.environment.readingServices.mediaLayout)

      let isPlayable = media.kind == .video || media.kind == .animatedGIF
      if isPlayable {
        if mediaChanged || ownerChanged {
          playbackTask?.cancel()
          playbackTask = nil
          lastPlaybackTaskInput = nil
          stopCountdownTimer()
          if let model = playbackModel {
            model.resetTileForOffscreen()
            registeredPlaybackCoordinator?.tileDidReset(id: model.id)
            // The tile stays on screen with new media, so nothing else asks for an evaluation.
            registeredPlaybackCoordinator?.requestDeferredEvaluation()
          }
          playerView.detach()
          playerView.isHidden = true
          imageView.isHidden = false
        }
        let model = playbackModel ?? InlinePlaybackModel()
        playbackModel = model
        syncPlaybackRegistration(
          model: model,
          coordinator: configuration.environment.postContext.inlinePlaybackCoordinator,
          itemID: configuration.itemID,
          isCarouselCurrent: configuration.isCarouselCurrent)
        syncPlaybackUIAndTask()
      } else {
        teardownPlayback()
      }

      setNeedsLayout()
    }

    func updateCarouselCurrent(_ isCurrent: Bool) {
      guard let current = config, current.isCarouselCurrent != isCurrent else { return }
      config = Configuration(
        media: current.media,
        post: current.post,
        itemID: current.itemID,
        columnWidth: current.columnWidth,
        scale: current.scale,
        isCarouselCurrent: isCurrent,
        revealedMediaWarning: current.revealedMediaWarning,
        zoomIdentity: current.zoomIdentity,
        zoomScope: current.zoomScope,
        playbackContext: current.playbackContext,
        dependencies: current.dependencies,
        environment: current.environment,
        onOpenGallery: current.onOpenGallery,
        onOpenAltDescription: current.onOpenAltDescription,
        onOpenPost: current.onOpenPost,
        onSaveMedia: current.onSaveMedia,
        onDecodedAspectRatioChanged: current.onDecodedAspectRatioChanged)
      updatePlaybackCoordinatorMetadata()
    }

    func endDisplay() {
      stopCountdownTimer()
      playbackTask?.cancel()
      playbackTask = nil
      lastPlaybackTaskInput = nil
      if let model = playbackModel {
        model.resetTileForOffscreen()
        registeredPlaybackCoordinator?.tileDidReset(id: model.id)
      }
      playerView.detach()
      playerView.isHidden = true
      imageView.isHidden = false
      bufferingIndicator.stopAnimating()
    }

    func prepareForReuse() {
      tearDownResources()
      config = nil
      imageView.image = nil
      imageView.isHidden = false
      placeholderIcon.isHidden = true
      retryButton.isHidden = true
      altButton.isHidden = true
      playControl.prepareForReuse()
      playControl.isHidden = true
      failureBanner.isHidden = true
      lastReportedBounds = .zero
    }

    private func tearDownResources() {
      loadGeneration &+= 1
      loadTask?.cancel()
      loadTask = nil
      currentRequestIdentity = nil
      currentRequest = nil
      detachZoomAnchor()
      teardownPlayback()
    }

    override func updateProperties() {
      super.updateProperties()
      syncPlaybackUIAndTask()
    }

    // MARK: - Image Loading

    private func loadPreviewImage(
      request: ImageRequest?,
      resource: RoostMedia.ImageResource?,
      media: Media,
      owner: AccountRef,
      images: any ImageLoading,
      mediaLayout: MediaLayoutModel?,
      forceReload: Bool = false
    ) {
      guard let request else {
        loadTask?.cancel()
        loadTask = nil
        currentRequestIdentity = nil
        currentRequest = nil
        imageView.image = nil
        placeholderIcon.isHidden = false
        retryButton.isHidden = true
        return
      }

      if !forceReload, currentRequestIdentity == request.identity,
        imageView.image != nil || loadTask != nil
      {
        return
      }

      loadTask?.cancel()
      loadTask = nil
      let sameResource =
        currentRequest?.resource == request.resource
        && currentRequest?.access == request.access
      currentRequestIdentity = request.identity
      currentRequest = request
      loadGeneration &+= 1
      let token = loadGeneration
      let expectedIdentity = request.identity
      let needsDimensionLock = (media.width ?? 0) <= 0 || (media.height ?? 0) <= 0
      let resourceIdentity = resource?.identity

      if !sameResource {
        imageView.image = nil
      }
      placeholderIcon.isHidden = true
      retryButton.isHidden = true

      loadTask = Task { @MainActor [weak self, images] in
        var previewSatisfied = false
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
            animated: false)
          if ImagePresentation.satisfies(preview, request) {
            previewSatisfied = true
          }
        }
        guard !previewSatisfied, !Task.isCancelled else {
          self?.finishLoadTaskIfCurrent(token)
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
            animated: loaded.source == .network && !reduceMotion && self.imageView.image == nil)
          self.finishLoadTaskIfCurrent(token)
        } catch {
          guard let self, !Task.isCancelled, self.loadGeneration == token,
            self.currentRequestIdentity == expectedIdentity
          else { return }
          self.finishLoadTaskIfCurrent(token)
          if self.imageView.image == nil {
            self.placeholderIcon.isHidden = false
            self.retryButton.isHidden = false
          }
        }
      }
    }

    private func finishLoadTaskIfCurrent(_ token: UInt64) {
      if loadGeneration == token {
        loadTask = nil
      }
    }

    private func applyDecodedImage(
      _ loaded: LoadedImage,
      needsDimensionLock: Bool,
      resourceIdentity: String?,
      owner: AccountRef,
      mediaLayout: MediaLayoutModel?,
      animated: Bool
    ) {
      let uiImage = UIImage(cgImage: loaded.decoded.image)
      placeholderIcon.isHidden = true
      retryButton.isHidden = true
      if animated {
        UIView.transition(
          with: imageView, duration: 0.15, options: .transitionCrossDissolve
        ) {
          self.imageView.image = uiImage
        }
      } else {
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
          config?.onDecodedAspectRatioChanged()
        }
      }
    }

    // MARK: - Gallery Zoom Anchor

    private func syncZoomAnchor(
      identity: ReadingZoomIdentity?,
      scope: ReadingZoomScope?,
      registry: TimelineGalleryZoomRegistry?
    ) {
      guard let identity, let scope, let registry else {
        detachZoomAnchor()
        return
      }
      if registeredZoomRegistry !== registry || registeredZoomIdentity != identity {
        detachZoomAnchor()
        registeredZoomRegistry = registry
        registeredZoomIdentity = identity
      }
      registry.register(
        identities: [identity], view: mediaContainerView, token: zoomToken, scope: scope)
    }

    private func detachZoomAnchor() {
      if let id = registeredZoomIdentity {
        registeredZoomRegistry?.unregister(identities: [id], token: zoomToken)
      }
      registeredZoomRegistry = nil
      registeredZoomIdentity = nil
    }

    // MARK: - Layout

    override func didMoveToWindow() {
      super.didMoveToWindow()
      if window != nil, playbackModel != nil {
        registeredPlaybackCoordinator?.requestDeferredEvaluation()
      }
    }

    override func layoutSubviews() {
      super.layoutSubviews()
      let w = bounds.width
      let h = bounds.height
      guard w > 0, h > 0 else { return }

      let mediaH = h
      mediaContainerView.frame = CGRect(x: 0, y: 0, width: w, height: mediaH)
      openControl.frame = mediaContainerView.bounds
      imageView.frame = openControl.bounds
      playerView.frame = mediaContainerView.bounds

      let icon = placeholderIcon.intrinsicContentSize
      placeholderIcon.frame = CGRect(
        x: (w - icon.width) / 2, y: (mediaH - icon.height) / 2, width: icon.width,
        height: icon.height)

      bufferingIndicator.center = CGPoint(x: w / 2, y: mediaH / 2)

      let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
      if !retryButton.isHidden {
        let retrySize = ReadingStyle.minimumTap
        let inset = MediaBadgeMetrics.inset
        retryButton.frame = PostRowMetrics.mirroredRect(
          leadingX: w - retrySize - inset, y: inset, width: retrySize, height: retrySize,
          containerWidth: w, isRTL: isRTL)
        retryBackdrop.frame = retryButton.bounds
        retryButton.sendSubviewToBack(retryBackdrop)
      }

      if !playControl.isHidden {
        let size = playControl.intrinsicContentSize
        let pad: CGFloat = 8
        let rect = PostRowMetrics.mirroredRect(
          leadingX: pad, y: mediaH - size.height - pad, width: size.width, height: size.height,
          containerWidth: w, isRTL: isRTL)
        playControl.frame = rect
        playBackdrop.frame = playControl.bounds
        playControl.sendSubviewToBack(playBackdrop)
      }

      if !altButton.isHidden {
        // The badge hugs the media's trailing corner, `inset` in; its 44 pt target reaches
        // inward over the media, as `MediaDescriptionButton` places it.
        let textSize = altPillLabel.sizeThatFits(CGSize(width: 80, height: 30))
        let pill = MediaBadgeMetrics.badgeSize(text: textSize)
        let hitW = max(ReadingStyle.minimumTap, pill.width)
        let hitH = max(ReadingStyle.minimumTap, pill.height)
        let inset = MediaBadgeMetrics.inset
        let rect = PostRowMetrics.mirroredRect(
          leadingX: w - hitW - inset, y: mediaH - hitH - inset, width: hitW, height: hitH,
          containerWidth: w, isRTL: isRTL)
        altButton.frame = rect
        altPillView.frame = CGRect(
          x: isRTL ? 0 : hitW - pill.width, y: hitH - pill.height,
          width: pill.width, height: pill.height)
        altPillLabel.frame = CGRect(
          x: MediaBadgeMetrics.horizontalPadding, y: MediaBadgeMetrics.verticalPadding,
          width: ceil(textSize.width), height: ceil(textSize.height))
      }

      let scale = max(1, traitCollection.displayScale)
      let lineWidth = 1.0 / scale
      hairlineLayer.lineWidth = lineWidth
      hairlineLayer.frame = mediaContainerView.bounds
      let inset = lineWidth / 2
      hairlineLayer.path =
        UIBezierPath(
          roundedRect: mediaContainerView.bounds.insetBy(dx: inset, dy: inset),
          cornerRadius: max(0, ReadingStyle.mediaRadius - inset)
        ).cgPath
      updateHairlineColor()

      if !failureBanner.isHidden {
        let textSize = failureLabel.sizeThatFits(CGSize(width: max(1, w - 32), height: 40))
        let badge = MediaBadgeMetrics.badgeSize(text: textSize)
        failureBanner.frame = CGRect(
          x: (w - badge.width) / 2, y: (mediaH - badge.height) / 2,
          width: badge.width, height: badge.height)
        failureBanner.layer.cornerRadius = badge.height / 2
        failureLabel.frame = CGRect(
          x: MediaBadgeMetrics.horizontalPadding, y: MediaBadgeMetrics.verticalPadding,
          width: ceil(textSize.width), height: ceil(textSize.height))
      }

      if playbackModel != nil,
        abs(bounds.width - lastReportedBounds.width) > 0.5
          || abs(bounds.height - lastReportedBounds.height) > 0.5
      {
        lastReportedBounds = bounds
        registeredPlaybackCoordinator?.requestDeferredEvaluation()
      }
    }

    private func updateHairlineColor() {
      hairlineLayer.strokeColor = UIColor.hairline(traitCollection)
    }

    // MARK: - Actions

    @objc private func handleOpenTap() {
      config?.onOpenGallery()
    }

    @objc private func handleRetryTap() {
      guard let cfg = config, let request = currentRequest else { return }
      let resource = cfg.media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
      loadPreviewImage(
        request: request,
        resource: resource,
        media: cfg.media,
        owner: cfg.post.owner,
        images: cfg.dependencies.images,
        mediaLayout: cfg.environment.readingServices.mediaLayout,
        forceReload: true)
    }

    @objc private func handleAltTap() {
      guard let cfg = config, let alt = cfg.media.alt,
        !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return }
      cfg.onOpenAltDescription(alt, cfg.media.kind == .image)
    }
  }

  extension NativeMediaTileView: UIPointerInteractionDelegate {
    func pointerInteraction(
      _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
    ) -> UIPointerStyle? {
      UIPointerStyle(effect: .lift(UITargetedPreview(view: mediaContainerView)))
    }
  }

  extension NativeMediaTileView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(
      _ interaction: UIContextMenuInteraction,
      configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
      guard let cfg = config else { return nil }
      let services = cfg.environment.readingServices
      let owns =
        services.mediaOperations == nil || services.mediaOperations?.owner == cfg.post.owner
      let access = cfg.post.mediaAccess(
        settings: services.sensitiveMediaSettings?.settings(for: cfg.post.owner),
        revealed: false)
      guard owns, !cfg.post.readOnlyHistory, access.canView(cfg.media) else { return nil }

      let media = cfg.media
      let post = cfg.post
      let images = cfg.dependencies.images
      let mediaEnv = cfg.dependencies.mediaEnvironment
      let env = cfg.environment

      return UIContextMenuConfiguration(
        identifier: nil,
        previewProvider: {
          let preview = MediaContextPreview(
            media: media, post: post, images: images, environment: mediaEnv
          )
          .environment(\.readingServices, env.readingServices)
          let host = UIHostingController(rootView: preview)
          host.safeAreaRegions = []
          let ratio = CGFloat(max(1, media.width ?? 320)) / CGFloat(max(1, media.height ?? 240))
          let height = min(420, max(120, 320 / ratio))
          host.preferredContentSize = CGSize(width: 320, height: height)
          return host
        },
        actionProvider: { [weak self] _ in
          guard let self, let latest = self.config else { return nil }
          var elements: [UIMenuElement] = []
          let openAction = UIAction(
            title: String(localized: "Open media"),
            image: PostMenuUIKitBuilder.symbolImage("arrow.up.left.and.arrow.down.right")
          ) { _ in
            latest.onOpenGallery()
          }
          openAction.accessibilityIdentifier = "media-context-open"
          elements.append(openAction)

          if let id = latest.post.id, latest.environment.openRoute != nil {
            let viewPost = UIAction(
              title: String(localized: "View post"),
              image: PostMenuUIKitBuilder.symbolImage("text.bubble")
            ) { _ in
              latest.onOpenPost(id)
            }
            elements.append(viewPost)
          }

          if services.mediaSaver != nil, access.canRequestDownload(latest.media) {
            let saveBest = UIAction(
              title: String(localized: "Save to Photos"),
              image: PostMenuUIKitBuilder.symbolImage("square.and.arrow.down")
            ) { _ in
              latest.onSaveMedia(latest.media, .best)
            }
            saveBest.accessibilityIdentifier = "media-context-save"
            elements.append(saveBest)

            if latest.media.kind == .video || latest.media.kind == .animatedGIF {
              let nodes = PostMenuBuilder.videoSaveNodes(media: latest.media, access: access)
              let qualityMenu = PostMenuUIKitBuilder.makeMenu(nodes: nodes) { action in
                if case .saveMedia(_, let selection) = action {
                  latest.onSaveMedia(latest.media, selection ?? .best)
                }
              }
              let submenu = UIMenu(
                title: String(localized: "Save current media at quality"),
                children: qualityMenu.children)
              submenu.accessibilityIdentifier = "media-context-quality"
              elements.append(submenu)
            }
          }
          return UIMenu(title: "", children: elements)
        })
    }
  }
#endif

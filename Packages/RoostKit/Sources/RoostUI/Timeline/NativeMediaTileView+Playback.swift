#if canImport(UIKit)
  import AVFoundation
  import CoreGraphics
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Direct `AVPlayerLayer` host view observing `isReadyForDisplay` for `NativeMediaTileView`.
  @MainActor final class NativeInlinePlayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }

    private var readyObservation: NSKeyValueObservation?
    private var observedGeneration: UInt64 = 0

    override init(frame: CGRect) {
      super.init(frame: frame)
      backgroundColor = .black
      isOpaque = true
      isUserInteractionEnabled = false
      playerLayer?.backgroundColor = UIColor.black.cgColor
      playerLayer?.videoGravity = .resizeAspect
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
      fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
      detach()
    }

    func attach(player: AVPlayer?, generation: UInt64, model: InlinePlaybackModel?) {
      guard let layer = playerLayer else { return }
      layer.videoGravity = .resizeAspect
      if layer.player !== player || observedGeneration != generation {
        readyObservation?.invalidate()
        readyObservation = nil
        observedGeneration = generation
        layer.player = player
        if player != nil, let model {
          let token = generation
          readyObservation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
            [weak model] observedLayer, _ in
            let ready = observedLayer.isReadyForDisplay
            Task { @MainActor [weak model] in
              model?.readyForDisplay(ready, generation: token)
            }
          }
        }
      }
    }

    func detach() {
      readyObservation?.invalidate()
      readyObservation = nil
      observedGeneration = 0
      playerLayer?.player = nil
    }
  }

  extension NativeMediaTileView {
    func allowsAutoplay(for cfg: Configuration) -> Bool {
      InlinePlaybackPolicy.permits(
        kind: cfg.media.kind,
        visible: true,
        active: true,
        requested: false,
        paused: false,
        reduceMotion: unsafe UIAccessibility.isReduceMotionEnabled,
        environment: cfg.dependencies.mediaEnvironment,
        systemAutoplayEnabled: systemAutoplayEnabled,
        autoplay: cfg.environment.readingServices.preferences?.mediaAutoplay ?? .wifi)
    }

    func syncPlaybackRegistration(
      model: InlinePlaybackModel,
      coordinator: TimelineInlinePlaybackCoordinator?,
      itemID: TimelineListItemID,
      isCarouselCurrent: Bool
    ) {
      guard let coordinator, let cfg = config else {
        if let id = registeredPlaybackID {
          registeredPlaybackCoordinator?.unregister(id: id)
        }
        registeredPlaybackCoordinator = nil
        registeredPlaybackID = nil
        return
      }
      let autoplayAllowed = allowsAutoplay(for: cfg)
      if registeredPlaybackCoordinator === coordinator,
        registeredPlaybackID == model.id,
        coordinator.isRegistered(id: model.id)
      {
        coordinator.updateMetadata(
          id: model.id,
          itemID: itemID,
          allowsAutoplay: autoplayAllowed,
          isCarouselCurrent: isCarouselCurrent,
          isLooping: cfg.media.kind == .animatedGIF,
          isPaused: model.isPausedByUser)
        return
      }

      if let oldID = registeredPlaybackID {
        registeredPlaybackCoordinator?.unregister(id: oldID)
      }
      registeredPlaybackCoordinator = coordinator
      registeredPlaybackID = model.id

      model.onPoolEvicted = { [weak coordinator, weak model] in
        guard let model else { return }
        model.clearManualRequest()
        coordinator?.tileWasEvictedByPool(id: model.id)
      }

      let record = TimelineInlinePlaybackCoordinator.TileRecord(
        id: model.id,
        itemID: itemID,
        allowsAutoplay: autoplayAllowed,
        isCarouselCurrent: isCarouselCurrent,
        isLooping: cfg.media.kind == .animatedGIF,
        isManual: model.isManualRequest,
        manualSequence: 0,
        isPaused: model.isPausedByUser,
        frameProvider: { [weak self] in
          self?.playbackGeometry()
        },
        hasLiveSession: { [weak model] in
          model?.hasActiveSession == true
        },
        applyVisibility: { [weak model] visible in
          model?.setVisibleInViewport(visible)
        },
        applySelected: { [weak model] selected in
          model?.setControllerSelected(selected)
        },
        applySuspended: { [weak model] suspended in
          model?.setPlaybackSuspended(suspended)
          if suspended { model?.suspend() }
        },
        applyOffscreen: { [weak model] in
          model?.resetTileForOffscreen()
        },
        clearManualState: { [weak model] in
          model?.clearManualRequest()
        })
      coordinator.register(record)
    }

    func updatePlaybackCoordinatorMetadata() {
      guard let cfg = config, let model = playbackModel,
        let coordinator = registeredPlaybackCoordinator
      else { return }
      coordinator.updateMetadata(
        id: model.id,
        itemID: cfg.itemID,
        allowsAutoplay: allowsAutoplay(for: cfg),
        isCarouselCurrent: cfg.isCarouselCurrent,
        isLooping: cfg.media.kind == .animatedGIF,
        isPaused: model.isPausedByUser)
    }

    func teardownPlayback() {
      stopCountdownTimer()
      playbackTask?.cancel()
      playbackTask = nil
      lastPlaybackTaskInput = nil
      if let id = registeredPlaybackID {
        registeredPlaybackCoordinator?.unregister(id: id)
      }
      registeredPlaybackCoordinator = nil
      registeredPlaybackID = nil
      playbackModel?.onPoolEvicted = nil
      playbackModel?.resetTileForOffscreen()
      playbackModel = nil
      playerView.detach()
      playerView.isHidden = true
      imageView.isHidden = false
      hideBufferingIndicator()
      playControl.isHidden = true
      failureBanner.isHidden = true
    }

    /// A short stall shows no spinner: it fades in after `2 × ReadingStyle.loadingDelay`, as
    /// the gallery's does.
    func showBufferingIndicatorAfterDelay() {
      guard !bufferingIndicator.isAnimating, bufferingReveal == nil else { return }
      bufferingReveal = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: ReadingStyle.loadingDelay * 2) } catch { return }
        guard let self else { return }
        bufferingReveal = nil
        bufferingIndicator.alpha = 0
        bufferingIndicator.startAnimating()
        UIView.animate(ReadingStyle.fade) { self.bufferingIndicator.alpha = 1 }
      }
    }

    func hideBufferingIndicator() {
      bufferingReveal?.cancel()
      bufferingReveal = nil
      bufferingIndicator.stopAnimating()
    }

    func syncPlaybackUIAndTask() {
      guard let cfg = config, let model = playbackModel else { return }
      let media = cfg.media
      let env = cfg.environment
      let coordinator = env.postContext.inlinePlaybackCoordinator
      let pool = env.readingServices.inlinePlaybackPool

      if model.completed {
        model.markCompleted()
        coordinator?.tileDidPause(id: model.id)
      }

      let active =
        env.inlinePlaybackEnabled && env.scenePhase == .active && !model.isPlaybackSuspended
      let visible = model.isVisibleInViewport
      let running =
        model.phase == .playing || model.phase == .preparing || model.phase == .buffering
      let permitted = InlinePlaybackPolicy.permits(
        kind: media.kind,
        visible: visible,
        active: active,
        requested: model.isManualRequest,
        paused: model.isPausedByUser,
        reduceMotion: unsafe UIAccessibility.isReduceMotionEnabled,
        environment: cfg.dependencies.mediaEnvironment,
        systemAutoplayEnabled: systemAutoplayEnabled,
        autoplay: env.readingServices.preferences?.mediaAutoplay ?? .wifi)
      let keepsPausedSession =
        visible && active && model.isPausedByUser
        && model.presents(media, owner: cfg.post.owner, context: cfg.playbackContext)

      // The first frame fades in over the cover rather than replacing it at once.
      let showedVideoFrame = !playerView.isHidden
      let showsVideoFrame: Bool
      if let player = model.player, model.phase != .failed {
        playerView.attach(player: player, generation: model.generation, model: model)
        showsVideoFrame = model.firstFrameReady
        playerView.isHidden = !showsVideoFrame
      } else {
        playerView.detach()
        showsVideoFrame = false
        playerView.isHidden = true
      }
      if showsVideoFrame, !showedVideoFrame, window != nil { crossfadeNextDraw() }
      imageView.isHidden = showsVideoFrame

      if model.phase == .preparing || model.phase == .buffering {
        showBufferingIndicatorAfterDelay()
      } else {
        hideBufferingIndicator()
      }

      playControl.isHidden = false
      let elapsed = (media.kind == .video && model.phase == .playing) ? model.position : nil
      updatePlayControl(
        media: media,
        running: running,
        elapsedSeconds: elapsed,
        enabled: visible && active && pool != nil,
        model: model,
        coordinator: coordinator)

      if media.kind == .video && model.phase == .playing {
        startCountdownTimerIfNeeded()
      } else {
        stopCountdownTimer()
      }

      let failed = model.phase == .failed
      if failureBanner.isHidden == failed {
        failureBanner.isHidden = !failed
        setNeedsLayout()
      }

      let nextInput = PlaybackTaskInput(
        media: media,
        owner: cfg.post.owner,
        permitted: permitted,
        environment: cfg.dependencies.mediaEnvironment,
        attempt: model.manualAttempt,
        quality: env.readingServices.preferences?.videoQuality ?? .auto,
        selected: model.isSelectedByController,
        keepsPausedSession: keepsPausedSession,
        suspended: model.isPlaybackSuspended,
        context: cfg.playbackContext)

      if nextInput != lastPlaybackTaskInput {
        lastPlaybackTaskInput = nextInput
        playbackTask?.cancel()
        let images = cfg.dependencies.images
        playbackTask = Task { @MainActor [weak self, weak model, weak pool] in
          guard let self, let model else { return }
          guard let pool, nextInput.context?.accepts(nextInput.owner) != false else {
            model.stop()
            return
          }
          if model.isVisibleInViewport, !active || nextInput.suspended,
            model.presents(nextInput.media, owner: nextInput.owner, context: nextInput.context)
          {
            model.suspend()
            return
          }
          if nextInput.keepsPausedSession {
            model.pause()
            return
          }
          guard nextInput.permitted, nextInput.selected else {
            model.stop()
            return
          }
          await model.start(
            media: nextInput.media,
            owner: nextInput.owner,
            images: images,
            pool: pool,
            environment: nextInput.environment,
            quality: nextInput.quality,
            manual: model.isManualRequest,
            context: nextInput.context)
          _ = self
        }
      }
    }

    func updatePlayControl(
      media: Media,
      running: Bool,
      elapsedSeconds: Double?,
      enabled: Bool,
      model: InlinePlaybackModel,
      coordinator: TimelineInlinePlaybackCoordinator?
    ) {
      let title: String
      if media.kind == .video,
        let remaining = MediaDuration.remainingLabel(
          milliseconds: media.durationMilliseconds, elapsedSeconds: elapsedSeconds)
      {
        title = remaining
      } else {
        title = String(localized: media.kind == .animatedGIF ? "GIF" : "Video")
      }
      let name = running ? String(localized: "Pause media") : String(localized: "Play media")
      playControl.onPress = { [weak model, weak coordinator] in
        guard let model else { return }
        if running {
          model.markManualPause()
          coordinator?.tileDidPause(id: model.id)
        } else {
          model.markManualPlay()
          coordinator?.requestManualPlay(id: model.id)
        }
      }
      if playControl.isEnabled != enabled { playControl.isEnabled = enabled }
      if playControl.isSelected != running { playControl.setSelectedState(running) }
      let symChanged = playControl.setSymbol(
        running ? "pause.fill" : "play.fill", emphasized: true)
      let titleChanged = playControl.title(for: .normal) != title
      if titleChanged { playControl.setTitle(title, for: .normal) }
      playControl.tintsTitle = true
      playControl.setTint(.white)
      playControl.accessibilityIdentifier = "inline-media-play"
      playControl.accessibilityLabel = name
      if symChanged || titleChanged {
        playControl.invalidateIntrinsicContentSize()
        setNeedsLayout()
      }
    }

    func startCountdownTimerIfNeeded() {
      guard countdownTimer == nil else { return }
      let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in
          guard let self, let cfg = self.config, let model = self.playbackModel,
            cfg.media.kind == .video, model.phase == .playing
          else {
            self?.stopCountdownTimer()
            return
          }
          self.updatePlayControl(
            media: cfg.media,
            running: true,
            elapsedSeconds: model.position,
            enabled: model.isVisibleInViewport && cfg.environment.inlinePlaybackEnabled
              && cfg.environment.scenePhase == .active && !model.isPlaybackSuspended
              && cfg.environment.readingServices.inlinePlaybackPool != nil,
            model: model,
            coordinator: cfg.environment.postContext.inlinePlaybackCoordinator)
        }
      }
      RunLoop.main.add(timer, forMode: .common)
      countdownTimer = timer
    }

    func stopCountdownTimer() {
      countdownTimer?.invalidate()
      countdownTimer = nil
    }

    func playbackGeometry() -> (frame: CGRect, clipRect: CGRect?)? {
      guard window != nil, !isHidden, alpha > 0.01, bounds.width > 0, bounds.height > 0 else {
        return nil
      }
      var collectionView: UICollectionView?
      var enclosingCell: UICollectionViewCell?
      var nestedScrollViews: [UIScrollView] = []
      var cursor = superview
      while let current = cursor {
        if current.isHidden || current.alpha <= 0.01 { return nil }
        if enclosingCell == nil, let cell = current as? UICollectionViewCell {
          enclosingCell = cell
        }
        if let cv = current as? UICollectionView {
          collectionView = cv
          break
        }
        if let scroll = current as? UIScrollView {
          nestedScrollViews.append(scroll)
        }
        cursor = current.superview
      }
      guard let collectionView else { return nil }
      if let native = enclosingCell as? TimelineNativePostCell {
        guard native.isDisplayed else { return nil }
      } else if let cell = enclosingCell {
        guard collectionView.visibleCells.contains(where: { $0 === cell }) else { return nil }
      }
      let frame = mediaContainerView.convert(mediaContainerView.bounds, to: collectionView)
      var clipRect: CGRect?
      for scroll in nestedScrollViews {
        let rect = scroll.convert(scroll.bounds, to: collectionView)
        clipRect = clipRect.map { $0.intersection(rect) } ?? rect
      }
      return (frame, clipRect)
    }
  }
#endif

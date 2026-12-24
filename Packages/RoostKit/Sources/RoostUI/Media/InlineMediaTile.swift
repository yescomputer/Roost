import AVFoundation
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

#if canImport(UIKit)
  import UIKit
  import Combine
#endif

extension EnvironmentValues {
  @Entry var inlinePlaybackEnabled = false
}

struct InlineMediaTile<Preview: View>: View {
  let media: Media
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  let openGallery: () -> Void
  var zoomIdentity: ReadingZoomIdentity? = nil
  var zoomScope: ReadingZoomScope? = nil
  var playbackContext: MediaPlaybackContext? = nil
  var isCarouselCurrent: Bool = true
  @ViewBuilder let preview: () -> Preview
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.readingServices.inlinePlaybackPool) private var pool
  @Environment(\.postContext.inlinePlaybackCoordinator) private var coordinator
  @Environment(\.postContext.hostedItemID) private var hostedItemID
  @Environment(\.inlinePlaybackEnabled) private var enabled
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  #if canImport(UIKit)
    // The iOS 27 SDK declares the `UIAccessibility` namespace unsafe; these reads copy a Bool.
    @State private var systemAutoplayEnabled = unsafe UIAccessibility.isVideoAutoplayEnabled
  #else
    private let systemAutoplayEnabled = true
  #endif
  @State private var playbackBox = LazyStateBox<InlinePlaybackModel>()
  private var playback: InlinePlaybackModel { playbackBox.value }
  private struct Input: Equatable {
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
  private var active: Bool { enabled && scene == .active && !playback.isPlaybackSuspended }
  private var visible: Bool { playback.isVisibleInViewport }
  private var running: Bool {
    playback.phase == .playing || playback.phase == .preparing || playback.phase == .buffering
  }
  private var playbackName: String {
    running ? String(localized: "Pause media") : String(localized: "Play media")
  }
  private var allowsAutoplay: Bool {
    InlinePlaybackPolicy.permits(
      kind: media.kind, visible: true, active: true, requested: false, paused: false,
      reduceMotion: reduceMotion, environment: environment,
      systemAutoplayEnabled: systemAutoplayEnabled, autoplay: preferences?.mediaAutoplay ?? .wifi)
  }
  private var permitted: Bool {
    InlinePlaybackPolicy.permits(
      kind: media.kind, visible: visible, active: active, requested: playback.isManualRequest,
      paused: playback.isPausedByUser, reduceMotion: reduceMotion, environment: environment,
      systemAutoplayEnabled: systemAutoplayEnabled, autoplay: preferences?.mediaAutoplay ?? .wifi)
  }
  private var keepsPausedSession: Bool {
    visible && active && playback.isPausedByUser
      && playback.presents(media, owner: owner, context: playbackContext)
  }
  var body: some View {
    Group {
      // The preview opens the gallery; its separate 44-point play control overlays the image.
      ZStack {
        Button(action: openGallery) { preview() }.buttonStyle(.plain)
          .accessibilityIdentifier("post-media-open")
          .pointerHighlight(lift: true)
          .modifier(GalleryZoomAnchorModifier(identity: zoomIdentity, scope: zoomScope))
          #if canImport(UIKit)
            .overlay {
              if playback.player != nil, playback.phase != .failed {
                InlinePlayerSurface(model: playback).id(playback.generation)
                .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
                .hairline()
                // The first frame fades in over the cover.
                .opacity(playback.firstFrameReady ? 1 : 0)
                .animation(ReadingStyle.fade, value: playback.firstFrameReady)
                .allowsHitTesting(false)
              }
            }
          #endif
        #if canImport(UIKit)
          if playback.phase == .preparing || playback.phase == .buffering {
            // A short stall shows no spinner, as in the gallery.
            ProgressView().accessibilityLabel("Loading video…")
              .accessibilityIdentifier("inline-media-buffering").allowsHitTesting(false)
              .loadingReveal(after: ReadingStyle.loadingDelay * 2)
          }
        #endif
        // A failure is a passive status in the media's middle, clear of the corners' controls.
        if playback.phase == .failed {
          Text("Video unavailable").mediaBadgeLabel().allowsHitTesting(false)
        }
      }
      // The play control carries a video's remaining time, so the top-leading corner stays
      // free for a carousel's position and the trailing corners for Retry and ALT.
      .overlay(alignment: .bottomLeading) {
        if media.kind == .video, playback.phase == .playing {
          TimelineView(.periodic(from: .now, by: 1)) { _ in
            playControl(elapsedSeconds: playback.position)
          }
        } else {
          playControl(elapsedSeconds: nil)
        }
      }
      #if canImport(UIKit)
        .background {
          if let coordinator {
            InlineMediaTileAnchor(
              coordinator: coordinator,
              model: playback,
              itemID: hostedItemID,
              allowsAutoplay: allowsAutoplay,
              isCarouselCurrent: isCarouselCurrent,
              isLooping: media.kind == .animatedGIF)
          }
        }
      #endif
    }
    .clipped().contentShape(Rectangle())
    .onChange(of: playback.completed) {
      if playback.completed {
        playback.markCompleted()
        coordinator?.tileDidPause(id: playback.id)
      }
    }
    #if canImport(UIKit)
      .onReceive(
        NotificationCenter.default.publisher(
          for: unsafe UIAccessibility.videoAutoplayStatusDidChangeNotification)
      ) { _ in
        systemAutoplayEnabled = unsafe UIAccessibility.isVideoAutoplayEnabled
      }
      .onChange(of: scene) {
        if scene == .active {
          systemAutoplayEnabled = unsafe UIAccessibility.isVideoAutoplayEnabled
        }
      }
      .task(
        id: Input(
          media: media, owner: owner, permitted: permitted, environment: environment,
          attempt: playback.manualAttempt, quality: preferences?.videoQuality ?? .auto,
          selected: playback.isSelectedByController, keepsPausedSession: keepsPausedSession,
          suspended: playback.isPlaybackSuspended, context: playbackContext)
      ) {
        guard let pool, playbackContext?.accepts(owner) != false else {
          playback.stop()
          return
        }
        // A drawer, sheet or Control Center over a visible tile keeps the session paused,
        // with the person's request, to resume when the page is active again.
        if visible, !active || playback.isPlaybackSuspended,
          playback.presents(media, owner: owner, context: playbackContext)
        {
          playback.suspend()
          return
        }
        if keepsPausedSession {
          playback.pause()
          return
        }
        guard permitted, playback.isSelectedByController else {
          playback.stop()
          return
        }
        await playback.start(
          media: media, owner: owner, images: images, pool: pool, environment: environment,
          quality: preferences?.videoQuality ?? .auto, manual: playback.isManualRequest,
          context: playbackContext)
      }
    #endif
    .onDisappear {
      // Stop playback and clear transient visibility on navigation push or cell hide without
      // unregistering from the coordinator: NavigationStack push fires `.onDisappear` without
      // dismantling `InlineMediaTileAnchor`, so keeping the registration lets `viewDidAppear`
      // resume selection immediately on pop. Actual removal unregisters in `dismantleUIView`.
      if let playback = playbackBox.existing {
        playback.resetTileForOffscreen()
        coordinator?.tileDidReset(id: playback.id)
      }
    }
  }
  /// A video with a known length shows the time left; otherwise the control names the kind.
  private func controlTitle(elapsedSeconds: Double?) -> String {
    if media.kind == .video,
      let remaining = MediaDuration.remainingLabel(
        milliseconds: media.durationMilliseconds, elapsedSeconds: elapsedSeconds)
    {
      return remaining
    }
    return String(localized: media.kind == .animatedGIF ? "GIF" : "Video")
  }
  @ViewBuilder private func playControl(elapsedSeconds: Double?) -> some View {
    #if canImport(UIKit)
      BoundedPostButton(
        count: controlTitle(elapsedSeconds: elapsedSeconds),
        image: running ? "pause.fill" : "play.fill", tint: .white,
        pending: false, selected: running, identifier: "inline-media-play",
        name: playbackName,
        horizontalPadding: MediaBadgeMetrics.horizontalPadding, emphasized: true, tintsTitle: true
      ) {
        if running {
          playback.markManualPause()
          coordinator?.tileDidPause(id: playback.id)
        } else {
          playback.markManualPlay()
          coordinator?.requestManualPlay(id: playback.id)
        }
      }
      .fixedSize().disabled(!visible || !active || pool == nil)
      // A control over the video: clear glass, unlike the passive badges (`FloatingGlass`).
      .floatingGlass(in: Capsule(), style: .overMedia).padding(MediaBadgeMetrics.inset)
    #else
      Text(controlTitle(elapsedSeconds: elapsedSeconds)).mediaControlLabel()
        .padding(MediaBadgeMetrics.inset)
    #endif
  }
}

#if canImport(UIKit)
  /// Zero-chrome UIKit anchor view reporting one media tile's frame (and any enclosing carousel
  /// clip rect) to `TimelineInlinePlaybackCoordinator` in the reading list's coordinate space.
  @MainActor private struct InlineMediaTileAnchor: UIViewRepresentable {
    let coordinator: TimelineInlinePlaybackCoordinator
    let model: InlinePlaybackModel
    let itemID: TimelineListItemID?
    let allowsAutoplay: Bool
    let isCarouselCurrent: Bool
    let isLooping: Bool

    func makeCoordinator() -> Registration { Registration() }

    func makeUIView(context: Context) -> AnchorView {
      let view = AnchorView()
      view.backgroundColor = .clear
      view.isUserInteractionEnabled = false
      view.isAccessibilityElement = false
      context.coordinator.attach(
        view: view,
        coordinator: coordinator,
        model: model,
        itemID: itemID,
        allowsAutoplay: allowsAutoplay,
        isCarouselCurrent: isCarouselCurrent,
        isLooping: isLooping)
      return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
      context.coordinator.update(
        view: view,
        coordinator: coordinator,
        model: model,
        itemID: itemID,
        allowsAutoplay: allowsAutoplay,
        isCarouselCurrent: isCarouselCurrent,
        isLooping: isLooping)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: Registration) {
      view.onGeometryChange = nil
      coordinator.detach()
    }

    @MainActor final class Registration {
      private weak var activeCoordinator: TimelineInlinePlaybackCoordinator?
      private weak var activeModel: InlinePlaybackModel?
      private var registeredID: UUID?

      func attach(
        view: AnchorView,
        coordinator: TimelineInlinePlaybackCoordinator,
        model: InlinePlaybackModel,
        itemID: TimelineListItemID?,
        allowsAutoplay: Bool,
        isCarouselCurrent: Bool,
        isLooping: Bool
      ) {
        detach()
        activeCoordinator = coordinator
        activeModel = model
        registeredID = model.id
        model.onPoolEvicted = { [weak coordinator, weak model] in
          guard let model else { return }
          model.clearManualRequest()
          coordinator?.tileWasEvictedByPool(id: model.id)
        }
        view.onGeometryChange = { [weak coordinator] in
          coordinator?.requestDeferredEvaluation()
        }
        let record = TimelineInlinePlaybackCoordinator.TileRecord(
          id: model.id,
          itemID: itemID,
          allowsAutoplay: allowsAutoplay,
          isCarouselCurrent: isCarouselCurrent,
          isLooping: isLooping,
          isManual: model.isManualRequest,
          manualSequence: 0,
          isPaused: model.isPausedByUser,
          frameProvider: { [weak view] in
            guard let view else { return nil }
            return Self.geometry(for: view)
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

      func update(
        view: AnchorView,
        coordinator: TimelineInlinePlaybackCoordinator,
        model: InlinePlaybackModel,
        itemID: TimelineListItemID?,
        allowsAutoplay: Bool,
        isCarouselCurrent: Bool,
        isLooping: Bool
      ) {
        if activeCoordinator !== coordinator || registeredID != model.id
          || !coordinator.isRegistered(id: model.id)
        {
          attach(
            view: view,
            coordinator: coordinator,
            model: model,
            itemID: itemID,
            allowsAutoplay: allowsAutoplay,
            isCarouselCurrent: isCarouselCurrent,
            isLooping: isLooping)
          return
        }
        coordinator.updateMetadata(
          id: model.id,
          itemID: itemID,
          allowsAutoplay: allowsAutoplay,
          isCarouselCurrent: isCarouselCurrent,
          isLooping: isLooping,
          isPaused: model.isPausedByUser)
      }

      func detach() {
        if let id = registeredID {
          activeCoordinator?.unregister(id: id)
        }
        activeModel?.onPoolEvicted = nil
        activeModel?.resetTileForOffscreen()
        activeCoordinator = nil
        activeModel = nil
        registeredID = nil
      }

      private static func geometry(for view: UIView) -> (frame: CGRect, clipRect: CGRect?)? {
        guard view.window != nil, !view.isHidden, view.alpha > 0.01,
          view.bounds.width > 0, view.bounds.height > 0
        else { return nil }
        var collectionView: UICollectionView?
        var enclosingCell: UICollectionViewCell?
        var nestedScrollViews: [UIScrollView] = []
        var cursor = view.superview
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
        if let hosted = enclosingCell as? TimelineHostedCollectionCell {
          guard hosted.hostedVisibility?.isDisplayed == true else { return nil }
        } else if let cell = enclosingCell {
          guard collectionView.visibleCells.contains(where: { $0 === cell }) else { return nil }
        }
        let frame = view.convert(view.bounds, to: collectionView)
        var clipRect: CGRect?
        for scroll in nestedScrollViews {
          let rect = scroll.convert(scroll.bounds, to: collectionView)
          clipRect = clipRect.map { $0.intersection(rect) } ?? rect
        }
        return (frame, clipRect)
      }
    }

    final class AnchorView: UIView {
      var onGeometryChange: (() -> Void)?
      private var lastReportedBounds: CGRect = .zero

      override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
          onGeometryChange?()
        }
      }

      override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastReportedBounds.width) > 0.5
          || abs(bounds.height - lastReportedBounds.height) > 0.5
        {
          lastReportedBounds = bounds
          if bounds.width > 0, bounds.height > 0 {
            onGeometryChange?()
          }
        }
      }
    }
  }

  @MainActor struct InlinePlayerSurface: UIViewRepresentable {
    let model: InlinePlaybackModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model, token: model.generation) }
    func makeUIView(context: Context) -> PlayerView {
      let view = PlayerView()
      view.backgroundColor = .black
      view.isOpaque = true
      view.playerLayer?.backgroundColor = UIColor.black.cgColor
      view.playerLayer?.videoGravity = .resizeAspect
      view.playerLayer?.player = model.player
      if let layer = view.playerLayer { context.coordinator.observe(layer) }
      return view
    }
    func updateUIView(_ view: PlayerView, context: Context) {
      guard context.coordinator.token == model.generation else { return }
      view.playerLayer?.videoGravity = .resizeAspect
      view.playerLayer?.player = model.player
    }
    static func dismantleUIView(_ view: PlayerView, coordinator: Coordinator) {
      coordinator.invalidate()
      view.playerLayer?.player = nil
    }
    @MainActor final class Coordinator {
      let model: InlinePlaybackModel
      let token: UInt64
      private var observation: NSKeyValueObservation?
      private var active = true
      init(model: InlinePlaybackModel, token: UInt64) {
        self.model = model
        self.token = token
      }
      func observe(_ layer: AVPlayerLayer) {
        observation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
          [weak self] layer, _ in
          let ready = layer.isReadyForDisplay
          Task { @MainActor [weak self] in
            guard let self, self.active else { return }
            self.model.readyForDisplay(ready, generation: self.token)
          }
        }
      }
      func invalidate() {
        active = false
        observation?.invalidate()
        observation = nil
      }
    }
    final class PlayerView: UIView {
      override class var layerClass: AnyClass { AVPlayerLayer.self }
      var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }
  }
#endif

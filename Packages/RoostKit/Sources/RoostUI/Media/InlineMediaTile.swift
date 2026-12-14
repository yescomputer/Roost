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
  var zoomSource: ReadingZoomSource? = nil
  var playbackContext: MediaPlaybackContext? = nil
  @ViewBuilder let preview: () -> Preview
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.readingServices.inlinePlaybackPool) private var pool
  @Environment(\.inlinePlaybackEnabled) private var enabled
  @Environment(\.scenePhase) private var scene
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  #if canImport(UIKit)
    // The iOS 27 SDK declares the `UIAccessibility` namespace unsafe; these reads copy a Bool.
    @State private var systemAutoplayEnabled = unsafe UIAccessibility.isVideoAutoplayEnabled
  #else
    private let systemAutoplayEnabled = true
  #endif
  @State private var visible = false
  @State private var requested = false
  @State private var paused = false
  @State private var attempt: UInt64 = 0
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
    let context: MediaPlaybackContext?
  }
  private var active: Bool { enabled && scene == .active }
  private var running: Bool {
    playback.phase == .playing || playback.phase == .preparing || playback.phase == .buffering
  }
  private var playbackName: String {
    running ? String(localized: "Pause media") : String(localized: "Play media")
  }
  private var permitted: Bool {
    InlinePlaybackPolicy.permits(
      kind: media.kind, visible: visible, active: active, requested: requested, paused: paused,
      reduceMotion: reduceMotion, environment: environment,
      systemAutoplayEnabled: systemAutoplayEnabled, autoplay: preferences?.mediaAutoplay ?? .wifi)
  }
  private var keepsPausedSession: Bool {
    visible && active && paused
      && playback.presents(media, owner: owner, context: playbackContext)
  }
  private var eligible: Bool { permitted || keepsPausedSession }
  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      // The preview opens the gallery; its separate 44-point play control overlays the image.
      // Failure text keeps its own row so it can grow with Dynamic Type.
      ZStack {
        Button(action: openGallery) { preview() }.buttonStyle(.plain)
          .accessibilityIdentifier("post-media-open")
          .pointerHighlight(lift: true)
          .modifier(ReadingZoomSourceModifier(source: zoomSource, owner: owner))
        #if canImport(UIKit)
          if playback.player != nil {
            InlinePlayerSurface(model: playback).id(playback.generation)
              .opacity(playback.firstFrameReady ? 1 : 0).allowsHitTesting(false)
          }
          if playback.phase == .preparing || playback.phase == .buffering {
            ProgressView().accessibilityLabel("Loading video…")
              .accessibilityIdentifier("inline-media-buffering").allowsHitTesting(false)
          }
        #endif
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
      .modifier(
        TimelineCellVisibilityModifier(
          threshold: .half,
          onVisibilityChange: { visible = $0 },
          onImmediateOffscreen: {
            visible = false
            requested = false
            paused = false
            if let playback = playbackBox.existing {
              pool?.remove(playback.id)
              playback.stop()
            }
          }))
      if playback.phase == .failed {
        Text("Video unavailable").font(.caption)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(8).background(.regularMaterial)
          .allowsHitTesting(false)
      }

    }
    .clipped().contentShape(Rectangle())
    .onChange(of: eligible, initial: true) { nominate() }
    .onChange(of: requested) { nominate() }
    .onChange(of: playback.completed) {
      if playback.completed {
        paused = true
        requested = false
      }
    }
    // Scrolling out ends the player; a temporary cover only pauses it (see the task below).
    .onChange(of: visible) {
      if !visible {
        requested = false
        paused = false
        playback.stop()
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
          attempt: attempt, quality: preferences?.videoQuality ?? .auto,
          selected: pool?.selected == playback.id, keepsPausedSession: keepsPausedSession,
          context: playbackContext)
      ) {
        guard eligible, let pool, pool.selected == playback.id,
          playbackContext?.accepts(owner) != false
        else {
          // A drawer, sheet or Control Center over a visible tile keeps the session paused,
          // with the person's request, to resume when the page is active again.
          if visible, !active, playbackContext?.accepts(owner) != false,
            playback.presents(media, owner: owner, context: playbackContext)
          {
            playback.suspend()
          } else {
            playback.stop()
          }
          return
        }
        if keepsPausedSession {
          playback.pause()
          return
        }
        await playback.startAfterDwellIfNeeded(
          media: media, owner: owner, images: images, pool: pool, environment: environment,
          quality: preferences?.videoQuality ?? .auto, manual: requested, context: playbackContext)
      }
    #endif
    .onDisappear {
      if let playback = playbackBox.existing {
        pool?.remove(playback.id)
        playback.stop()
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
        horizontalPadding: 8
      ) {
        if running {
          paused = true
          requested = false
          playback.pause()
        } else {
          paused = false
          requested = true
          attempt &+= 1
        }
      }
      .fixedSize().disabled(!visible || !active || pool == nil)
      .mediaBadge(in: Capsule()).padding(8)
    #else
      Text(controlTitle(elapsedSeconds: elapsedSeconds)).font(.caption.bold().monospacedDigit())
        .padding(8).mediaBadge(in: Capsule()).padding(8)
    #endif
  }
  private func nominate() {
    pool?.nominate(playback.id, eligible: eligible, manual: requested)

  }
}

#if canImport(UIKit)
  @MainActor private struct InlinePlayerSurface: UIViewRepresentable {
    let model: InlinePlaybackModel
    func makeCoordinator() -> Coordinator { Coordinator(model: model, token: model.generation) }
    func makeUIView(context: Context) -> PlayerView {
      let view = PlayerView()
      view.backgroundColor = .clear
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

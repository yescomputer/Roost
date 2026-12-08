import AVKit
import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct GalleryMediaPage: View {
  let media: Media
  let owner: AccountRef
  let selection: GalleryItem
  let images: any ImageLoading
  let environment: MediaEnvironment
  let playback: GalleryPlaybackModel
  @Binding var originalQuality: Bool
  let retry: () -> Void
  var dragDismiss: (() -> Void)? = nil
  /// A single tap on a photo hides or shows the gallery's bars.
  var toggleChrome: (() -> Void)? = nil
  @Environment(\.displayScale) private var displayScale
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var zoom = GalleryZoom()
  @State private var imageLoaded = false
  @GestureState private var touch = ZoomTouch()
  private struct ZoomTouch {
    var magnification: CGFloat = 1
    var translation = CGSize.zero
    var anchor = UnitPoint.center
  }
  private var selected: Bool { media.id == selection.selectedID }
  var body: some View {
    // Keep one page root while loading changes into a native player. A transparent Group
    // changes the paging container's child during a swipe and can strand its transition.
    ZStack {
      if media.kind == .video || media.kind == .animatedGIF {
        if selected, playback.presents(media, owner: owner) {
          #if os(iOS)
            GalleryPlayerSurface(model: playback).id(playback.generation).accessibilityIdentifier(
              "gallery-player"
            )
            .simultaneousGesture(
              LongPressGesture(minimumDuration: 0.35)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .local))
                .onChanged { value in
                  guard media.kind == .video else { return }
                  switch value {
                  case .first:
                    break
                  case .second(true, let drag):
                    if !playback.isHoldingPlaybackRate {
                      playback.beginHoldPlaybackRate()
                    }
                    if let drag {
                      playback.updateHoldPlaybackRate(
                        horizontalTranslation: drag.translation.width)
                    }
                  case .second(false, _):
                    playback.endHoldPlaybackRate()
                  }
                }
                .onEnded { _ in playback.endHoldPlaybackRate() },
              including: media.kind == .video ? .all : .subviews
            )
          #else
            VideoPlayer(player: playback.player)
          #endif
          if !playback.firstFrameReady, let url = media.previewURL,
            let resource = try? ImageVariantResolver.resolve(url)
          {
            RemoteImage(
              request: ImageRequest(
                resource: resource, access: .account(owner),
                preference: imageQuality, environment: environment, maximumDimension: 1920),
              loader: images, imageLabel: media.alt ?? String(localized: "Post media")
            )
            .allowsHitTesting(false).accessibilityHidden(true)
          }
          if playback.phase == .preparing || playback.phase == .buffering {
            ProgressView("Loading video…").allowsHitTesting(false)
              .accessibilityIdentifier("gallery-buffering")
          }
        } else if selected, playback.phase == .failed {
          ContentUnavailableView {
            Label("Video unavailable", systemImage: "play.slash")
          } actions: {
            Button("Retry", action: retry)
          }
        } else {
          ProgressView("Loading video…")
        }
      } else if let url = media.previewURL,
        let resource = try? ImageVariantResolver.resolve(url)
      {
        GeometryReader { geometry in
          let image = CGSize(
            width: media.width.map(CGFloat.init) ?? geometry.size.width,
            height: media.height.map(CGFloat.init) ?? geometry.size.height)
          let transformed = zoom.transformed(
            factor: touch.magnification,
            translation: touch.translation,
            anchor: CGPoint(
              x: touch.anchor.x * geometry.size.width, y: touch.anchor.y * geometry.size.height),
            canvas: geometry.size, image: image, elastic: !reduceMotion)
          RemoteImage(
            request: ImageRequest(
              resource: resource, access: .account(owner),
              preference: originalQuality ? .explicit(.original) : imageQuality,
              environment: environment,
              maximumDimension: ImageRequest.displayDimension(
                max(geometry.size.width, geometry.size.height) * displayScale)),
            loader: images, imageLabel: media.alt ?? String(localized: "Post media"),
            onLoadedChange: { loaded in
              imageLoaded = loaded
              if !loaded { zoom = GalleryZoom() }
            }
          )
          .accessibilityLabel(media.alt ?? String(localized: "Post media"))
          .frame(width: geometry.size.width, height: geometry.size.height)
          .scaleEffect(transformed.scale).offset(transformed.offset)
          .frame(width: geometry.size.width, height: geometry.size.height)
          .clipped().contentShape(Rectangle())
          .gesture(
            MagnifyGesture().simultaneously(
              with: zoom.scale > 1 ? DragGesture(minimumDistance: 8) : nil
            )
            .updating($touch) { value, state, _ in
              state.magnification = value.first?.magnification ?? 1
              state.anchor = value.first?.startAnchor ?? .center
              state.translation = value.second?.translation ?? .zero
            }.onEnded { value in
              let anchor = value.first?.startAnchor ?? .center
              withAnimation(reduceMotion ? nil : .spring(duration: 0.3, bounce: 0.2)) {
                zoom = zoom.transformed(
                  factor: value.first?.magnification ?? 1,
                  translation: value.second?.translation ?? .zero,
                  anchor: CGPoint(
                    x: anchor.x * geometry.size.width, y: anchor.y * geometry.size.height),
                  canvas: geometry.size, image: image)
              }
            }, including: imageLoaded ? .all : .subviews
          )
          // An unzoomed photo closes with a downward drag when no zoom transition offers one.
          .simultaneousGesture(
            DragGesture(minimumDistance: 24).onEnded { value in
              let drag = value.translation
              guard zoom.scale == 1, drag.height > 120, abs(drag.width) < drag.height / 2
              else { return }
              dragDismiss?()
            }, including: dragDismiss != nil && zoom.scale == 1 ? .all : .subviews
          )
          .onTapGesture(count: 2) { point in
            guard imageLoaded else { return }
            withAnimation(reduceMotion ? nil : .snappy) {
              zoom = zoom.doubleTapped(at: point, canvas: geometry.size, image: image)
            }
          }
          .onTapGesture(count: 1) { toggleChrome?() }
          .onChange(of: geometry.size) {
            zoom = zoom.bounded(canvas: geometry.size, image: image)
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gallery-photo")
      } else {
        ContentUnavailableView("Media unavailable", systemImage: "photo")
      }
    }
    .overlay(alignment: .top) {
      if selected, media.kind == .video, playback.isHoldingPlaybackRate {
        VideoHoldRateToast(rate: playback.activeHoldPlaybackRate)
          .padding(.top, 20)
          // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
          .transition(
            unsafe reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.96)))
      }
    }
    .sensoryFeedback(.selection, trigger: playback.activeHoldPlaybackRate)
    .onChange(of: selected) {
      if !selected { playback.endHoldPlaybackRate() }
    }
    .onDisappear {
      playback.endHoldPlaybackRate()
    }
    .overlay(alignment: .topTrailing) {
      if selected, imageLoaded, zoom.scale != 1 {
        Button {
          zoom = GalleryZoom()
        } label: {
          Label("Reset zoom", systemImage: "arrow.down.right.and.arrow.up.left")
            .labelStyle(.iconOnly).frame(width: 44, height: 44)
        }.buttonStyle(.plain).background(.regularMaterial, in: Circle()).padding(8)
          .accessibilityIdentifier("gallery-reset-zoom")
      }
    }
  }
}

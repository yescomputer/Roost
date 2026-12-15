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
  /// A single tap on a photo hides or shows the gallery's bars.
  var toggleChrome: (() -> Void)? = nil
  var onSelectedZoomedChange: ((Bool) -> Void)? = nil
  @Environment(\.displayScale) private var displayScale
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var imageLoaded = false
  @State private var isZoomed = false
  @State private var resetZoomToken = 0
  private var selected: Bool { media.id == selection.selectedID }
  private var pagingNeighbors: GalleryPhotoZoomPolicy.PagingNeighbors {
    guard let index = selection.collection.firstIndex(where: { $0.id == media.id }) else {
      return .none
    }
    return GalleryPhotoZoomPolicy.PagingNeighbors(
      hasPrevious: index > 0,
      hasNext: index + 1 < selection.collection.count)
  }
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
        let imageLabel = media.alt ?? String(localized: "Post media")
        #if canImport(UIKit)
          GalleryPhotoSurface(
            resource: resource,
            owner: owner,
            preference: originalQuality ? .explicit(.original) : imageQuality,
            environment: environment,
            displayScale: displayScale,
            loader: images,
            fallbackAspectSize: CGSize(
              width: media.width.map(CGFloat.init) ?? 0,
              height: media.height.map(CGFloat.init) ?? 0),
            imageLabel: imageLabel,
            isSelected: selected,
            neighbors: pagingNeighbors,
            reduceMotion: reduceMotion,
            resetToken: resetZoomToken,
            onLoadedChange: { loaded in
              imageLoaded = loaded
              if !loaded {
                isZoomed = false
                if selected { onSelectedZoomedChange?(false) }
              }
            },
            onZoomedChange: { zoomed in
              isZoomed = zoomed
              if selected { onSelectedZoomedChange?(zoomed) }
            },
            onSingleTap: { toggleChrome?() }
          )
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("gallery-photo")
        #else
          GeometryReader { geometry in
            let request = ImageRequest(
              resource: resource, access: .account(owner),
              preference: originalQuality ? .explicit(.original) : imageQuality,
              environment: environment,
              maximumDimension: ImageRequest.displayDimension(
                max(geometry.size.width, geometry.size.height) * displayScale))
            RemoteImage(
              request: request, loader: images, imageLabel: imageLabel,
              onLoadedChange: { loaded in
                imageLoaded = loaded
                if !loaded { isZoomed = false }
              }
            )
            .accessibilityLabel(imageLabel)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped().contentShape(Rectangle())
            .onTapGesture(count: 1) { toggleChrome?() }
          }
          .accessibilityElement(children: .contain)
          .accessibilityIdentifier("gallery-photo")
        #endif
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
      if !selected {
        playback.endHoldPlaybackRate()
        isZoomed = false
      } else {
        onSelectedZoomedChange?(isZoomed)
      }
    }
    .onDisappear {
      playback.endHoldPlaybackRate()
    }
    .overlay(alignment: .topTrailing) {
      if selected, imageLoaded, isZoomed {
        Button {
          resetZoomToken &+= 1
        } label: {
          Label("Reset zoom", systemImage: "arrow.down.right.and.arrow.up.left")
            .labelStyle(.iconOnly).frame(width: 44, height: 44)
        }.buttonStyle(.plain).background(.regularMaterial, in: Circle()).padding(8)
          .accessibilityIdentifier("gallery-reset-zoom")
      }
    }
  }
}

#if canImport(UIKit)
  /// Connects `ImagePresentation` and network-path retry to the native zooming `UIScrollView`
  /// without duplicating loading policy or breaking `RemoteImage`'s bucketed request pipeline.
  private struct GalleryPhotoSurface: View {
    private struct TaskKey: Hashable {
      let request: ImageRequest.Identity
      let loader: ObjectIdentifier
      let retry: UInt64
    }

    let resource: RoostMedia.ImageResource
    let owner: AccountRef
    let preference: ImageQualityPreference
    let environment: MediaEnvironment
    let displayScale: CGFloat
    let loader: any ImageLoading
    let fallbackAspectSize: CGSize
    let imageLabel: String
    let isSelected: Bool
    let neighbors: GalleryPhotoZoomPolicy.PagingNeighbors
    let reduceMotion: Bool
    let resetToken: Int
    let onLoadedChange: (Bool) -> Void
    let onZoomedChange: (Bool) -> Void
    let onSingleTap: () -> Void

    @State private var presentationBox = LazyStateBox<ImagePresentation>()
    @State private var retry: UInt64 = 0
    @State private var canvasSize: CGSize = .zero

    private var presentation: ImagePresentation { presentationBox.value }
    private var request: ImageRequest {
      ImageRequest(
        resource: resource,
        access: .account(owner),
        preference: preference,
        environment: environment,
        maximumDimension: ImageRequest.displayDimension(
          max(canvasSize.width, canvasSize.height) * displayScale))
    }
    private var displayedImage: LoadedImage? {
      presentation.displays(request, loader: loader) ? presentation.image : nil
    }
    private var phase: ImagePresentationPhase {
      presentation.owns(request, loader: loader) ? presentation.phase : .loading
    }

    var body: some View {
      ZStack {
        GeometryReader { geometry in
          let size = geometry.size
          ZStack {
            if displayedImage == nil {
              Rectangle().fill(.quaternary)
                .overlay {
                  if phase == .failed {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                  }
                }
                .allowsHitTesting(false)
            }
            GalleryZoomScrollView(
              image: displayedImage,
              sourceIdentity: GalleryPhotoSourceIdentity(
                resource: resource,
                access: .account(owner),
                loader: ObjectIdentifier(loader)),
              fallbackAspectSize: fallbackAspectSize,
              imageLabel: imageLabel,
              isSelected: isSelected,
              neighbors: neighbors,
              reduceMotion: reduceMotion,
              resetToken: resetToken,
              onZoomedChange: onZoomedChange,
              onSingleTap: onSingleTap)
          }
          .frame(width: size.width, height: size.height)
          .onAppear {
            if size.width > 0, size.height > 0, canvasSize != size {
              canvasSize = size
            }
          }
          .onChange(of: size) { _, next in
            if next.width > 0, next.height > 0, canvasSize != next {
              canvasSize = next
            }
          }
        }
        .ignoresSafeArea()
      }
      .overlay(alignment: .topTrailing) {
        if phase == .failed {
          RemoteImageRetryButton(padding: 8) {
            retry &+= 1
          }
        }
      }
      .task(
        id: canvasSize.width > 0 && canvasSize.height > 0
          ? TaskKey(request: request.identity, loader: ObjectIdentifier(loader), retry: retry) : nil
      ) {
        guard canvasSize.width > 0, canvasSize.height > 0 else { return }
        guard !(presentation.owns(request, loader: loader) && presentation.phase == .loaded) else {
          return
        }
        presentation.start(request, using: loader)
      }
      .modifier(
        RemoteImageNetworkRetry {
          if phase == .failed, presentation.failedWithoutPath { retry &+= 1 }
        }
      )
      .onChange(of: displayedImage != nil, initial: true) { onLoadedChange(displayedImage != nil) }
      .onDisappear { presentationBox.existing?.suspend() }
    }
  }
#endif

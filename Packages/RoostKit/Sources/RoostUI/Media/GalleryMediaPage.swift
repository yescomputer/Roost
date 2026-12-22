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
  var resetZoomToken: Int = 0
  let retry: () -> Void
  /// A single tap on a photo hides or shows the gallery's bars.
  var toggleChrome: (() -> Void)? = nil
  var onSelectedZoomedChange: ((Bool) -> Void)? = nil
  @Environment(\.displayScale) private var displayScale
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var imageLoaded = false
  @State private var isZoomed = false
  private var selected: Bool { media.id == selection.selectedID }
  /// The tapped tile's picture, for the media the gallery opened on.
  private var initialCover: PlatformImage? {
    #if canImport(UIKit)
      media.id == selection.initialID ? selection.initialCover : nil
    #else
      nil
    #endif
  }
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
        let presenting = selected && playback.presents(media, owner: owner)
        if presenting {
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
        } else if selected, playback.phase == .failed {
          PageState(failure: Text("Video unavailable"), retry: RetryAction(perform: retry))
        }
        // The cover stays over the player until its first frame, then fades; it comes back at
        // once when the gallery closes, so the zoom flies with the post's picture both ways.
        if !(presenting && playback.firstFrameReady && !playback.dismissing),
          !(selected && playback.phase == .failed)
        {
          GalleryVideoCover(
            media: media, owner: owner, snapshot: initialCover, images: images,
            environment: environment
          )
          .transition(
            AsymmetricTransition(
              insertion: IdentityTransition(),
              removal: OpacityTransition().animation(ReadingStyle.fade)))
        }
        if selected, !presenting || playback.phase == .preparing || playback.phase == .buffering,
          !playback.dismissing, playback.phase != .failed
        {
          GalleryLoadingIndicator(label: "Loading video…")
            .accessibilityIdentifier(presenting ? "gallery-buffering" : "")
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
            placeholder: initialCover,
            onLoadedChange: { loaded in
              imageLoaded = loaded
              if !loaded {
                isZoomed = false
                if selected { onSelectedZoomedChange?(false) }
              }
            },
            onZoomedChange: { zoomed in
              isZoomed = zoomed
              if selected { onSelectedZoomedChange?(imageLoaded && zoomed) }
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
        PageState(failure: Text("Media unavailable"), systemImage: "photo")
      }
    }
    .readingHaptic(.selection, trigger: playback.activeHoldPlaybackRate)
    .onChange(of: selected) {
      if !selected {
        playback.endHoldPlaybackRate()
        isZoomed = false
      } else {
        onSelectedZoomedChange?(imageLoaded && isZoomed)
      }
    }
    .onDisappear {
      playback.endHoldPlaybackRate()
    }
  }
}

/// A photo or video that is still loading: the spinner alone at the centre of the canvas, with
/// what is loading said to VoiceOver. It fades in only after twice `ReadingStyle.loadingDelay`,
/// so a short wait (a cached photo, a brief buffer) never flashes it.
struct GalleryLoadingIndicator: View {
  let label: LocalizedStringKey
  /// Says that a long wait is still going on, under the spinner.
  var slowMessage: LocalizedStringKey? = nil
  var body: some View {
    ProgressView()
      .controlSize(.large)
      // The canvas is black: white, as the controls over it.
      .tint(.white)
      .loadingReveal(after: ReadingStyle.loadingDelay * 2)
      .overlay(alignment: .top) {
        if let slowMessage {
          Text(slowMessage).font(.footnote).foregroundStyle(.white.opacity(0.85))
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            .frame(width: 260).offset(y: 56)
            .loadingReveal(after: ReadingStyle.slowLoadingDelay)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .allowsHitTesting(false)
      .accessibilityLabel(Text(label))
  }
}

#if canImport(UIKit)
  typealias PlatformImage = UIImage
#else
  typealias PlatformImage = Never
#endif

/// A video's cover in the gallery, until its first frame and while the gallery closes: the
/// tapped tile's own decoded picture at once when there is one, then the full-size cover once it
/// has loaded; never the grey placeholder, which would fly in and out with the zoom.
private struct GalleryVideoCover: View {
  let media: Media
  let owner: AccountRef
  let snapshot: PlatformImage?
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @State private var loaded = false
  var body: some View {
    ZStack {
      #if canImport(UIKit)
        if let snapshot, !loaded {
          Image(uiImage: snapshot).resizable().scaledToFit()
        }
      #endif
      if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(owner),
            preference: imageQuality, environment: environment, maximumDimension: 1920),
          loader: images, imageLabel: media.alt ?? String(localized: "Post media"),
          onLoadedChange: { loaded = $0 }
        )
        .opacity(loaded ? 1 : 0)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .allowsHitTesting(false).accessibilityHidden(true)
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
    /// The tapped tile's picture, shown until the photo has loaded (`GalleryItem.initialCover`).
    let placeholder: UIImage?
    let onLoadedChange: (Bool) -> Void
    let onZoomedChange: (Bool) -> Void
    let onSingleTap: () -> Void

    @State private var presentationBox = LazyStateBox<ImagePresentation>()
    @State private var retry: UInt64 = 0
    @State private var canvasSize: CGSize = .zero
    /// X's small copy, shown while the photo asked for is still on its way (`readDraft`).
    @State private var draft: LoadedImage?

    /// The photo's small copy, read only for the photo on screen when nothing of it can be shown
    /// yet: a few tens of kilobytes arrive long before the full size on a slow network.
    private struct DraftKey: Hashable {
      let resource: RoostMedia.ImageResource
      let needed: Bool
    }
    private var draftRequest: ImageRequest {
      ImageRequest(
        resource: resource, access: .account(owner), preference: .explicit(.small),
        environment: environment, maximumDimension: 720)
    }
    private func readDraft(_ needed: Bool) async {
      guard needed, preference.resolved(environment: environment) > .small else { return }
      // A cached photo is there before this; nothing extra is asked for then.
      do { try await Task.sleep(for: ReadingStyle.loadingDelay * 2) } catch { return }
      guard displayedImage == nil, let small = try? await loader.load(draftRequest),
        !Task.isCancelled
      else { return }
      draft = small
    }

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
            // The gallery's black shows through while the photo loads, under the same spinner
            // as a loading video; a failure shows only the retry over it.
            if displayedImage == nil, phase == .loading {
              GalleryLoadingIndicator(
                label: "Loading photo…",
                slowMessage: "This photo is taking a while. You can close it and come back.")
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
            if displayedImage == nil,
              let shown = placeholder ?? draft.map({ UIImage(cgImage: $0.decoded.image) })
            {
              Image(uiImage: shown).resizable().scaledToFit()
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false).accessibilityHidden(true)
            }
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
      // Centred, clear of the bars that sit over the photo's edges.
      .overlay {
        if phase == .failed {
          RemoteImageRetryButton(padding: 0, interactive: true) {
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
      .task(
        id: DraftKey(
          resource: resource,
          needed: isSelected && placeholder == nil && displayedImage == nil && draft == nil)
      ) {
        await readDraft(isSelected && placeholder == nil && displayedImage == nil && draft == nil)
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

import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Media-specific actions share the gallery's saver and its fresh permission checks.
struct MediaContextMenu: ViewModifier {
  let media: Media
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  let open: () -> Void
  @Environment(\.readingServices.mediaSaver) private var saver
  @Environment(\.readingServices.mediaOperations) private var operations
  @Environment(\.readingServices.sensitiveMediaSettings) private var settings
  @Environment(\.postActions.mediaSaveFeedback) private var feedback
  @State private var saving: MediaSavePresentation?
  private var owns: Bool { operations == nil || operations?.owner == post.owner }
  private var access: MediaAccess {
    post.mediaAccess(settings: settings?.settings(for: post.owner), revealed: false)
  }
  func body(content: Content) -> some View {
    content.readingContextMenu {
      if owns, !post.readOnlyHistory, access.canView(media) {
        Button("Open media", systemImage: "arrow.up.left.and.arrow.down.right") { open() }
          .accessibilityIdentifier("media-context-open")
        if let id = post.id {
          MediaPostLink(id: id)
        }
        if saver != nil, access.canRequestDownload(media) {
          Button("Save to Photos", systemImage: "square.and.arrow.down") { save(.best) }
            .accessibilityIdentifier("media-context-save")
          if [.video, .animatedGIF].contains(media.kind) {
            ReadingMenu("Save current media at quality") {
              VideoSaveOptions(media: media, access: access, save: save)
            }.accessibilityIdentifier("media-context-quality")
          }
        }
      }
    } preview: {
      MediaContextPreview(media: media, post: post, images: images, environment: environment)
    }
    .sheet(item: $saving) { presentation in
      if let saver, owns {
        MediaSaveResultsView(
          presentation: presentation, saver: saver, images: images, environment: environment)
      }
    }
    .onChange(of: operations?.owner) {
      if !owns {
        saving?.batch.cancel()
        saving = nil
      }
    }
  }
  private func save(_ selection: MediaDownloadSelection) {
    guard owns, !post.readOnlyHistory, let saver, access.canRequestDownload(media) else { return }
    let collection = post.readingMedia
    let batch =
      operations?.batch(
        owner: post.owner, post: post.id, media: collection, appearance: post.appearance)
      ?? MediaSaveBatch(
        owner: post.owner, media: collection, post: post.id, appearance: post.appearance)
    batch.select(selection, for: media.id)
    batch.save([media.id], using: saver)
    let presentation = MediaSavePresentation(owner: post.owner, media: [media], batch: batch)
    if let feedback { feedback.show(presentation) } else { saving = presentation }
  }
}

private struct MediaPostLink: View {
  let id: PostIdentity
  @Environment(\.openRoute) private var route
  var body: some View {
    if let route {
      Button("View post", systemImage: "text.bubble") { route.open(.post(id)) }
    }
  }
}

/// A still preview never starts a second player. Revoked access also removes its pixels.
struct MediaContextPreview: View {
  let media: Media
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  @Environment(\.readingServices.mediaOperations) private var operations
  @Environment(\.readingServices.sensitiveMediaSettings) private var settings
  @Environment(\.readingServices.mediaAccessValidator) private var validator
  @State private var surface = MediaSurfaceModel()
  private var allowed: Bool {
    // The row's own checked access shows the preview at once; the validator replaces it.
    let access =
      surface.access
      ?? post.mediaAccess(settings: settings?.settings(for: post.owner), revealed: false)
    return (operations == nil || operations?.owner == post.owner) && access.canView(media)
  }
  var body: some View {
    Group {
      if allowed, let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url)
      {
        let ratio =
          CGFloat(max(1, media.width ?? Int(Self.width)))
          / CGFloat(max(1, media.height ?? Int(Self.fallbackHeight)))
        RemoteImage(
          request: ImageRequest(
            resource: resource, access: .account(post.owner), environment: environment,
            maximumDimension: 1200),
          loader: images, showsRetryControl: false
        )
        .frame(
          width: Self.width,
          height: min(Self.maximumHeight, max(Self.minimumHeight, Self.width / ratio))
        )
        .clipped()
        // The same play mark and length badge as the media in rows.
        .overlay {
          if media.kind != .image {
            Image(systemName: "play.fill").font(.caption.weight(.semibold))
              .padding(MediaBadgeMetrics.symbolPadding).mediaBadge(in: Circle())
          }
        }
        .overlay(alignment: .topLeading) { VideoDurationBadge(media: media) }
      } else {
        PageState(failure: Text("Media unavailable"), systemImage: "photo")
          .frame(width: Self.width, height: Self.fallbackHeight)
      }
    }
    .accessibilityIdentifier("media-context-preview")
    .task(id: settings?.settings(for: post.owner)) {
      if let validator,
        let appearance = post.appearance ?? post.id.map({ PostAppearance(post: $0) })
      {
        await surface.watch(appearance: appearance, owner: post.owner, validator: validator)
      }
    }
    .onDisappear { surface.stop() }
  }
  /// The preview is a fixed width; its height follows the media between these bounds.
  private static let width: CGFloat = 320
  private static let minimumHeight: CGFloat = 120
  private static let maximumHeight: CGFloat = 420
  /// Media without known dimensions, and the unavailable state.
  private static let fallbackHeight: CGFloat = 240
}

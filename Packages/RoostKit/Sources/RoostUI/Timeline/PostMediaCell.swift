import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// One media item of a post, as a timeline row, a focused post and an Article's blocks show it:
/// an inline player for video and GIFs or a button that opens the gallery, ALT at the trailing
/// corner, the media menu, and the attribution under it. One implementation, so the post and the
/// Article blocks cannot drift apart.
struct PostMediaCell: View {
  let media: Media
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  /// The column the tile fills; it sets the requested image size.
  let columnWidth: CGFloat
  /// The tile's shape: a carousel item's, else the media's own (`aspectRatio(of:)`).
  let aspectRatio: CGFloat
  let maximumHeight: CGFloat
  /// A carousel item keeps the carousel's height whatever its attribution.
  var tileHeight: CGFloat? = nil
  var isCarouselCurrent = true
  let zoomIdentity: ReadingZoomIdentity?
  let zoomScope: ReadingZoomScope?
  let playbackContext: MediaPlaybackContext?
  let open: () -> Void
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.readingServices.mediaLayout) private var mediaLayout
  @Environment(\.displayScale) private var scale

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: open, zoomIdentity: zoomIdentity, zoomScope: zoomScope,
            playbackContext: playbackContext, isCarouselCurrent: isCarouselCurrent
          ) { tile }
        } else {
          Button(action: open) { tile }
            .buttonStyle(.plain).pointerHighlight(lift: true)
            .accessibilityIdentifier("post-media-open")
            .modifier(GalleryZoomAnchorModifier(identity: zoomIdentity, scope: zoomScope))
        }
        MediaDescriptionButton(description: media.alt, isImage: media.kind == .image)
          .padding(MediaBadgeMetrics.inset)
      }
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images, environment: environment, open: open)
      )
      .frame(height: tileHeight)
      MediaAttributionLine(media: media)
    }
    .frame(maxWidth: .infinity)
  }

  private var tile: some View {
    let resource = media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
    let needsDimensionLock = (media.width ?? 0) <= 0 || (media.height ?? 0) <= 0
    return MediaPreviewTile(aspectRatio: aspectRatio, maximumHeight: maximumHeight) {
      if let resource,
        let request = TimelineImageRequestPlanner.postMediaRequest(
          media: media, resource: resource, columnWidth: columnWidth, owner: post.owner,
          imageQuality: imageQuality, environment: environment, scale: scale)
      {
        RemoteImage(
          request: request,
          loader: images, contentMode: .fill,
          showsRetryControl: true, imageLabel: media.alt ?? String(localized: "Post media"),
          onDecodedDimensions: needsDimensionLock
            ? { sourceWidth, sourceHeight in
              mediaLayout?.record(
                width: sourceWidth, height: sourceHeight, for: resource.identity,
                owner: post.owner)
            } : nil)
      } else {
        Rectangle().fill(ReadingStyle.placeholderFill).overlay {
          Image(systemName: "photo").font(.system(ReadingStyle.placeholderSymbolStyle))
            .foregroundStyle(.secondary)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
    .hairline()
    .accessibilityLabel(media.alt ?? String(localized: "Post media"))
  }

  /// The media's own shape: its stated size, else the one recorded when its image decoded.
  static func aspectRatio(
    of media: Media, owner: AccountRef, mediaLayout: MediaLayoutModel?
  ) -> CGFloat? {
    if let w = media.width, let h = media.height, w > 0, h > 0 {
      return CGFloat(w) / CGFloat(h)
    }
    guard let resource = media.previewURL.flatMap({ try? ImageVariantResolver.resolve($0) })
    else { return nil }
    return mediaLayout?.aspectRatio(for: resource.identity, account: owner.id)
  }
}

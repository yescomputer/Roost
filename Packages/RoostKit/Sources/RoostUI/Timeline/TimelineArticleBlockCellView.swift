import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Hosted cell view for a single paragraph/block of a split expanded Article in post detail.
/// Reads shared focal post state (sensitive media reveal, deletion) from the same page store and
/// environment as the focal post's header and tail cells.
struct TimelineArticleBlockCellView: View {
  let post: PostRowModel
  let block: ArticleBlock
  let rendered: RenderedArticleBlockText
  let focused: Bool
  let images: any ImageLoading
  let environment: MediaEnvironment
  let entry: EntryIdentity?
  let child: String?
  let rowStateItem: TimelineRowStateKey.Item
  let zoomScope: ReadingZoomScope?
  let openMedia: (Media, Bool) -> Void

  @Environment(\.readingDisplay) private var display
  @Environment(\.readingServices) private var services
  @Environment(\.postActions.deletion) private var deletion
  @Environment(\.postContext.rowState) private var rowState
  @Environment(\.postContext.timelineContainerWidth) private var containerWidth
  @Environment(\.mediaPlaybackResumeScope) private var playbackResumeScope
  @Environment(\.displayScale) private var scale
  @Environment(\.verticalSizeClass) private var verticalSizeClass

  private var postStateKey: TimelineRowStateKey {
    TimelineRowStateKey(item: rowStateItem, placement: .post(post.id))
  }

  private var revealedMediaWarning: Bool {
    rowState?.isMediaWarningRevealed(for: postStateKey) ?? false
  }

  private var isDeleting: Bool {
    deletion?.isPending(post) == true
  }

  private var contentWidth: CGFloat {
    TimelinePostView.estimatedContentWidth(
      containerWidth: containerWidth,
      hasAvatarColumn: false,
      density: display.density,
      previewOnly: false)
  }

  private var mediaMaximumHeight: CGFloat {
    verticalSizeClass == .compact ? 220 : ReadingStyle.mediaMaximumHeight
  }

  private var playbackContext: MediaPlaybackContext? {
    guard let playbackResumeScope, let entry, let child, let id = post.id else { return nil }
    return playbackResumeScope.context(MediaPlaybackPlacement(entry: entry, child: child, post: id))
  }

  private func mediaZoomIdentity(_ media: Media) -> ReadingZoomIdentity? {
    guard let zoomScope, let entry, let child, let id = post.id else { return nil }
    return ReadingZoomIdentity(
      page: zoomScope.id, owner: post.owner, entry: entry, child: child, post: id,
      content: .media(media.id))
  }

  var body: some View {
    ArticleBlockRowView(block: block, rendered: rendered) { media in
      if post.mediaAccess(
        settings: services.sensitiveMediaSettings?.settings(for: post.owner),
        revealed: revealedMediaWarning
      ).isAllowed {
        articleMedia(media)
      }
    }
    .padding(.horizontal, ReadingStyle.pageInset)
    .padding(.vertical, 8)
    .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading)
    .frame(maxWidth: .infinity)
    .background(focused ? display.accent.opacity(0.12) : .clear)
    .disabled(isDeleting)
    .allowsHitTesting(!isDeleting)
  }

  @ViewBuilder private func articleMedia(_ media: Media) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      ZStack(alignment: .bottomTrailing) {
        if media.kind == .video || media.kind == .animatedGIF {
          InlineMediaTile(
            media: media, owner: post.owner, images: images, environment: environment,
            openGallery: { openMedia(media, revealedMediaWarning) },
            zoomIdentity: mediaZoomIdentity(media), zoomScope: zoomScope,
            playbackContext: playbackContext, preview: { mediaTile(media) })
        } else {
          Button {
            openMedia(media, revealedMediaWarning)
          } label: {
            mediaTile(media)
          }
          .buttonStyle(.plain)
          .modifier(
            GalleryZoomAnchorModifier(identity: mediaZoomIdentity(media), scope: zoomScope))
        }
        MediaDescriptionButton(description: media.alt, isImage: media.kind == .image)
          .padding(MediaBadgeMetrics.inset)
      }
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images,
          environment: environment, open: { openMedia(media, revealedMediaWarning) }))
      MediaAttributionLine(media: media)
    }
  }

  @ViewBuilder private func mediaTile(_ media: Media) -> some View {
    let resource = media.previewURL.flatMap { try? ImageVariantResolver.resolve($0) }
    let ratio: CGFloat = {
      if let w = media.width, let h = media.height, w > 0, h > 0 {
        return CGFloat(w) / CGFloat(h)
      }
      if let resource,
        let locked = services.mediaLayout?.aspectRatio(
          for: resource.identity, account: post.owner.id)
      {
        return locked
      }
      return 1
    }()
    let needsDimensionLock = (media.width ?? 0) <= 0 || (media.height ?? 0) <= 0
    MediaPreviewTile(aspectRatio: ratio, maximumHeight: mediaMaximumHeight) {
      if let resource,
        let request = TimelineImageRequestPlanner.postMediaRequest(
          media: media, resource: resource, columnWidth: contentWidth, owner: post.owner,
          imageQuality: display.imageQuality, environment: environment, scale: scale)
      {
        RemoteImage(
          request: request,
          loader: images, contentMode: .fill,
          showsRetryControl: true, imageLabel: media.alt ?? String(localized: "Post media"),
          onDecodedDimensions: needsDimensionLock
            ? { sourceWidth, sourceHeight in
              services.mediaLayout?.record(
                width: sourceWidth, height: sourceHeight, for: resource.identity,
                owner: post.owner)
            } : nil)
      } else {
        Rectangle().fill(.quaternary).overlay {
          Image(systemName: "photo").foregroundStyle(.secondary)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
    .hairline()
    .accessibilityLabel(media.alt ?? String(localized: "Post media"))
  }
}

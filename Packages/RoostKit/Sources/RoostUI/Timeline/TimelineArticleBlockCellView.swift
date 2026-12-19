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
    ArticleBlockRowView(post: post, block: block, rendered: rendered) { media in
      if post.mediaAccess(
        settings: services.sensitiveMediaSettings?.settings(for: post.owner),
        revealed: revealedMediaWarning
      ).isAllowed {
        articleMedia(media)
      }
    }
    .padding(.vertical, ReadingStyle.columnSpacing)
    .readingColumn()
    .background(focused ? display.accent.opacity(0.12) : .clear)
    .disabled(isDeleting)
    .allowsHitTesting(!isDeleting)
  }

  private func articleMedia(_ media: Media) -> some View {
    PostMediaCell(
      media: media, post: post, images: images, environment: environment,
      columnWidth: contentWidth,
      aspectRatio: PostMediaCell.aspectRatio(
        of: media, owner: post.owner, mediaLayout: services.mediaLayout) ?? 1,
      maximumHeight: PostMediaGeometry.maximumHeight(
        verticalSizeClassCompact: verticalSizeClass == .compact, compactMedia: false),
      zoomIdentity: mediaZoomIdentity(media), zoomScope: zoomScope,
      playbackContext: playbackContext, open: { openMedia(media, revealedMediaWarning) })
  }
}

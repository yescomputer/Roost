import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Keep gaps, warnings and headers in their original order. A tile represents one post;
/// its gallery retains every attachment and the original entry identity.
nonisolated struct ProfileMediaGridSection: Identifiable {
  let id: EntryIdentity
  let tiled: Bool
  var rows: [TimelineEntryRow]

  static func canTile(_ row: TimelineEntryRow, settings: SensitiveMediaSettings? = nil) -> Bool {
    row.children.count == 1 && canTileContents(row, settings: settings)
  }

  /// UserMedia also delivers several posts in one module. Keep its entry and child
  /// identities intact and lay out the children inside that row, not as invented entries.
  static func canTileContents(_ row: TimelineEntryRow, settings: SensitiveMediaSettings? = nil)
    -> Bool
  {
    guard row.windowGaps.isEmpty, !row.children.isEmpty else { return false }
    return row.children.allSatisfy { child in
      guard case .post(let post) = child.content else { return false }
      // A warned post is shown only in its timeline row, where the media is masked and can
      // be revealed. The direct profile media tile would load and open it without that gate.
      return post.available && post.filtered == nil
        && post.mediaAccess(settings: settings, revealed: false).isAllowed
        && !post.readingMedia.isEmpty
    }
  }

  static func sections(_ rows: [TimelineEntryRow], settings: SensitiveMediaSettings? = nil)
    -> [Self]
  {
    var sections: [Self] = []
    for row in rows {
      let tiled = canTile(row, settings: settings)
      if tiled, sections.last?.tiled == true {
        sections[sections.count - 1].rows.append(row)
      } else {
        sections.append(Self(id: row.id, tiled: tiled, rows: [row]))
      }
    }
    return sections
  }
}

struct ProfileMediaTile: View {
  let post: PostRowModel
  let images: any ImageLoading
  let environment: MediaEnvironment
  let source: ReadingZoomSource?
  let open: (Media) -> Void
  @Environment(\.readingServices.sensitiveMediaSettings) private var sensitiveSettings
  var body: some View {
    if post.mediaAccess(settings: sensitiveSettings?.settings(for: post.owner)).isAllowed,
      let media = post.readingMedia.first
    {
      Button {
        open(media)
      } label: {
        MediaPreviewTile(aspectRatio: 1) {
          if let url = media.previewURL, let resource = try? ImageVariantResolver.resolve(url) {
            RemoteImage(
              request: ImageRequest(
                resource: resource, access: .account(post.owner),
                environment: environment, maximumDimension: 600),
              loader: images, contentMode: .fill)
          } else {
            Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
              .background(.quaternary)
          }
        }
        .overlay(alignment: .bottomTrailing) {
          if media.kind != .image || post.readingMedia.count > 1 {
            HStack(spacing: 4) {
              if media.kind != .image { Image(systemName: "play.fill") }
              if post.readingMedia.count > 1 {
                Label("\(post.readingMedia.count)", systemImage: "square.on.square")
              }
            }.font(.footnote).padding(6)
              .mediaBadge(in: RoundedRectangle(cornerRadius: ReadingStyle.badgeRadius))
              .padding(4)
          }
        }
        .overlay(alignment: .topLeading) { VideoDurationBadge(media: media) }
        .contentShape(Rectangle())
        .modifier(ReadingZoomSourceModifier(source: source, owner: post.owner))
      }
      .buttonStyle(.plain)
      .accessibilityLabel(media.alt ?? String(localized: "Post media"))
      .accessibilityIdentifier("profile-media-tile")
      .modifier(
        MediaContextMenu(
          media: media, post: post, images: images,
          environment: environment, open: { open(media) }))
    }
  }
}

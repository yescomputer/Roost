import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import RoostMedia
import RoostText
import SwiftUI

struct PostCardView: View {
  let card: PostCard
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  let availableWidth: CGFloat
  let expanded: Bool
  var postID: PostIdentity? = nil
  var author: UserIdentity? = nil
  /// A link that shares its post with a quote takes the summary's compact row, so the quote
  /// stays the post's main card.
  var compact = false
  @Environment(\.displayScale) private var scale
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.readingDisplay.imageQuality) private var imageQuality
  @Environment(\.readingDisplay.typography) private var typography
  @Environment(\.openRoute) private var openRoute
  @Environment(\.readingServices.mediaLayout) private var mediaLayout
  @Environment(\.readingServices.audioSpaceCoordinator) private var audioSpaces

  // Revalidate persisted URLs at the presentation boundary as well as in the wire adapter.
  nonisolated static func destination(_ card: PostCard) -> URL? {
    SafeTextURL.parse(card.url.absoluteString)
  }

  var body: some View {
    if card.kind == .poll, let poll = card.poll, let url = Self.destination(card) {
      PostPollView(
        poll: poll, destination: url, owner: owner, images: images,
        environment: environment, availableWidth: availableWidth,
        target: postID.map { PollVoteTarget(owner: owner, post: $0, cardURI: poll.id) },
        author: author)
    } else {
      linkPreview
    }
  }

  private var canOpenAudioStreamsNatively: Bool {
    audioSpaces?.isAvailable == true
  }

  private func cardRoute(for url: URL) -> AppRoute? {
    guard canOpenAudioStreamsNatively else { return nil }
    switch card.kind {
    case .audioSpace:
      if let id = card.targetID, !id.isEmpty { return .space(id) }
    case .broadcast:
      if let id = card.targetID, !id.isEmpty { return .broadcast(id) }
    default:
      break
    }
    if case .route(let route) = LinkResolver.resolve(url) {
      switch route {
      case .space, .broadcast: return route
      default: break
      }
    }
    return nil
  }

  private func fallbackDestination(for url: URL) -> URL {
    if !canOpenAudioStreamsNatively, let id = card.targetID, !id.isEmpty {
      switch card.kind {
      case .audioSpace:
        if let canonical = CanonicalLink.space(id) { return canonical }
      case .broadcast:
        if let canonical = CanonicalLink.broadcast(id) { return canonical }
      default:
        break
      }
    }
    return url
  }

  @ViewBuilder private var linkPreview: some View {
    if let url = PostCardGeometry.visibleLinkURL(card) {
      if let route = cardRoute(for: url), let openRoute {
        Button {
          openRoute.open(route)
        } label: {
          cardBody(url)
        }
        .buttonStyle(.plain).pointerHighlight()
        .accessibilityIdentifier(
          card.kind == .audioSpace ? "post-space-card" : "post-broadcast-card")
      } else {
        Link(destination: fallbackDestination(for: url)) {
          cardBody(url)
        }
        .buttonStyle(.plain).pointerHighlight()
        .accessibilityIdentifier("post-link-card")
      }
    }
  }

  private var shownKind: PostCard.Kind {
    PostCardGeometry.shownKind(card: card, compact: compact)
  }

  @ViewBuilder private func cardBody(_ url: URL) -> some View {
    Group {
      switch shownKind {
      case .unknown, .poll:
        Label {
          Text(verbatim: card.title ?? card.summary ?? PostCardGeometry.displayHost(card, url: url))
        } icon: {
          Image(systemName: "link")
        }.font(typography.secondary).padding(ReadingStyle.cardInset)
      case .summary:
        let layout =
          dynamicType.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: PostCardGeometry.summarySpacing))
          : AnyLayout(HStackLayout(alignment: .center, spacing: PostCardGeometry.summarySpacing))
        layout {
          if let image = card.image {
            let thumbnail = PostCardGeometry.thumbnailSize
            preview(
              image, resource: try? ImageVariantResolver.resolve(image.url), dimension: thumbnail
            )
            .frame(width: thumbnail, height: thumbnail)
            .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.concentric()))
            .hairline(cornerRadius: ReadingStyle.concentric())
          }
          if dynamicType.isAccessibilitySize { text(url) } else { headline(url) }
        }.padding(ReadingStyle.cardInset)
      case .summaryLargeImage:
        VStack(alignment: .leading, spacing: 0) {
          if let image = card.image {
            coverImage(image)
          }
          if dynamicType.isAccessibilitySize {
            text(url).padding(ReadingStyle.cardInset)
          } else {
            headline(url).padding(ReadingStyle.cardInset)
          }
        }
      case .audioSpace:
        VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
          // A kind, not a link: the whole card is what opens.
          Label("Audio Space", systemImage: "waveform")
            .font(typography.caption.weight(.semibold)).foregroundStyle(.secondary)
          if let title = card.title, !title.isEmpty {
            Text(verbatim: title).font(typography.name)
              .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
          }
          if let summary = card.summary, !summary.isEmpty {
            Text(verbatim: summary).font(typography.secondary).foregroundStyle(.secondary)
              .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
          }
          Label(
            canOpenAudioStreamsNatively ? "Listen in Roost" : "Open on X",
            systemImage: canOpenAudioStreamsNatively ? "headphones" : "arrow.up.right.square"
          )
          .font(typography.metadata).foregroundStyle(.secondary)
        }.padding(ReadingStyle.cardInset)
      case .broadcast:
        VStack(alignment: .leading, spacing: 0) {
          if let image = card.image {
            coverImage(image)
          }
          VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
            Label("Live broadcast", systemImage: "dot.radiowaves.left.and.right")
              .font(typography.caption.weight(.semibold)).foregroundStyle(.secondary)
            if let title = card.title, !title.isEmpty {
              Text(verbatim: title).font(typography.name)
                .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
            }
            if let summary = card.summary, !summary.isEmpty {
              Text(verbatim: summary).font(typography.secondary).foregroundStyle(.secondary)
                .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
            }
            Label(
              canOpenAudioStreamsNatively ? "Watch in Roost" : "Open on X",
              systemImage: canOpenAudioStreamsNatively ? "play.tv" : "arrow.up.right.square"
            )
            .font(typography.metadata).foregroundStyle(.secondary)
          }.padding(ReadingStyle.cardInset)
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
    // The same card as a quoted post's, so the two read as one family when they stack.
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
    .readingCardSurface()
    .contentShape(RoundedRectangle(cornerRadius: ReadingStyle.cardRadius))
  }

  private func text(_ url: URL) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      if let title = card.title {
        Text(verbatim: title).font(typography.name)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 2)
      }
      if let summary = card.summary {
        Text(verbatim: summary).font(typography.secondary).foregroundStyle(.secondary)
          .readingLineSpacing(summary, size: typography.nameSize)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 3)
      }
      Label {
        Text(verbatim: PostCardGeometry.displayHost(card, url: url)).lineLimit(1)
      } icon: {
        Image(systemName: "link")
      }.font(typography.metadata).foregroundStyle(.secondary)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  /// A card reads as X's: the site above a two-line title. The summary is left to the page it
  /// links to; accessibility sizes keep the full text block.
  private func headline(_ url: URL) -> some View {
    VStack(alignment: .leading, spacing: PostCardGeometry.headlineSpacing) {
      Text(verbatim: PostCardGeometry.displayHost(card, url: url))
        .font(typography.metadata).foregroundStyle(.secondary).lineLimit(1)
      if let title = card.title ?? card.summary {
        Text(verbatim: title).font(typography.name).lineLimit(2)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  /// A cover whose shape fits the card's height range fills it. A tall, square or very wide one
  /// that cropping would cut is shown whole, so text and charts at its edges stay readable.
  private func coverImage(_ image: PostCard.Image) -> some View {
    let resource = try? ImageVariantResolver.resolve(image.url)
    let imageAspect = aspect(of: image, resource: resource)
    let fits = Self.coverFills(aspect: imageAspect, width: availableWidth)
    return preview(
      image, resource: resource, dimension: availableWidth, mode: fits ? .fill : .fit
    )
    .frame(maxWidth: .infinity)
    .frame(height: imageHeight(aspect: imageAspect))
    // A cover shown whole sits on the placeholder fill where it leaves the frame empty.
    .background(fits ? AnyShapeStyle(.clear) : AnyShapeStyle(ReadingStyle.placeholderFill))
    .clipped()
  }

  nonisolated static let coverHeights: ClosedRange<CGFloat> = PostCardGeometry.coverHeights
  /// Whether filling the cover's frame keeps the whole image, within a few percent.
  nonisolated static func coverFills(aspect: CGFloat, width: CGFloat) -> Bool {
    PostCardGeometry.coverFills(aspect: aspect, width: width)
  }

  @ViewBuilder private func preview(
    _ image: PostCard.Image, resource: RoostMedia.ImageResource?, dimension: CGFloat,
    mode: ContentMode = .fill
  ) -> some View {
    if let resource,
      let request = TimelineImageRequestPlanner.cardImageRequest(
        image: image, resource: resource, dimension: dimension, owner: owner,
        imageQuality: imageQuality, environment: environment, scale: scale)
    {
      let needsDimensionLock = (image.width ?? 0) <= 0 || (image.height ?? 0) <= 0
      // A card remains a single native link, including after an image failure. Avoid putting
      // a retry button inside that link; reopening the page can retry the optional image.
      RemoteImage(
        request: request,
        loader: images, contentMode: mode, showsRetryControl: false,
        onDecodedDimensions: needsDimensionLock
          ? { sourceWidth, sourceHeight in
            mediaLayout?.record(
              width: sourceWidth, height: sourceHeight, for: resource.identity, owner: owner)
          } : nil)
    }
  }

  private func aspect(of image: PostCard.Image, resource: RoostMedia.ImageResource?) -> CGFloat {
    let locked = resource.flatMap { mediaLayout?.aspectRatio(for: $0.identity, account: owner.id) }
    return PostCardGeometry.resolvedAspect(image: image, lockedAspect: locked)
  }

  private func imageHeight(aspect: CGFloat) -> CGFloat {
    PostCardGeometry.coverHeight(aspect: aspect, availableWidth: availableWidth)
  }
}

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

  private var informativePreview: Bool {
    if case .unknown = card.kind { return false }
    return true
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
    if let url = Self.destination(card),
      informativePreview || url.host?.lowercased() != "t.co" || card.title?.isEmpty == false
        || card.summary?.isEmpty == false
    {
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
    compact && card.kind == .summaryLargeImage ? .summary : card.kind
  }

  @ViewBuilder private func cardBody(_ url: URL) -> some View {
    Group {
      switch shownKind {
      case .unknown, .poll:
        Label {
          Text(verbatim: card.title ?? card.summary ?? url.host ?? url.absoluteString)
        } icon: {
          Image(systemName: "link")
        }.font(.subheadline).padding(12)
      case .summary:
        let layout =
          dynamicType.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
          : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        layout {
          if let image = card.image {
            preview(image, resource: try? ImageVariantResolver.resolve(image.url), dimension: 72)
              .frame(width: 72, height: 72).clipped()
          }
          text(url)
        }.padding(12)
      case .summaryLargeImage:
        VStack(alignment: .leading, spacing: 0) {
          if let image = card.image {
            coverImage(image)
          }
          text(url).padding(12)
        }
      case .audioSpace:
        VStack(alignment: .leading, spacing: 6) {
          Label("Audio Space", systemImage: "waveform")
            .font(.caption.weight(.semibold)).foregroundStyle(.tint)
          if let title = card.title, !title.isEmpty {
            Text(verbatim: title).font(ReadingStyle.name)
              .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
          }
          if let summary = card.summary, !summary.isEmpty {
            Text(verbatim: summary).font(.subheadline).foregroundStyle(.secondary)
              .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
          }
          Label(
            canOpenAudioStreamsNatively ? "Listen in Roost" : "Open on X",
            systemImage: canOpenAudioStreamsNatively ? "headphones" : "arrow.up.right.square"
          )
          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
        }.padding(12)
      case .broadcast:
        VStack(alignment: .leading, spacing: 0) {
          if let image = card.image {
            coverImage(image)
          }
          VStack(alignment: .leading, spacing: 6) {
            Label("Live broadcast", systemImage: "dot.radiowaves.left.and.right")
              .font(.caption.weight(.semibold)).foregroundStyle(.tint)
            if let title = card.title, !title.isEmpty {
              Text(verbatim: title).font(ReadingStyle.name)
                .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
            }
            if let summary = card.summary, !summary.isEmpty {
              Text(verbatim: summary).font(.subheadline).foregroundStyle(.secondary)
                .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
            }
            Label(
              canOpenAudioStreamsNatively ? "Watch in Roost" : "Open on X",
              systemImage: canOpenAudioStreamsNatively ? "play.tv" : "arrow.up.right.square"
            )
            .font(ReadingStyle.metadata).foregroundStyle(.secondary)
          }.padding(12)
        }
      }
    }
    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    .background(
      .quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius)
    )
    .clipShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
    .overlay { RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius).stroke(.quaternary) }
    .contentShape(RoundedRectangle(cornerRadius: ReadingStyle.mediaRadius))
  }

  private func text(_ url: URL) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      if let title = card.title {
        Text(verbatim: title).font(ReadingStyle.name)
          .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 2)
      }
      if let summary = card.summary {
        Text(verbatim: summary).font(.subheadline).foregroundStyle(.secondary)
          .readingLineSpacing(summary, size: 15)
          .lineLimit(expanded || dynamicType.isAccessibilitySize ? nil : 3)
      }
      Label {
        Text(verbatim: url.host ?? url.absoluteString).lineLimit(1)
      } icon: {
        Image(systemName: "link")
      }.font(ReadingStyle.metadata).foregroundStyle(.tint)
    }.frame(maxWidth: .infinity, alignment: .leading)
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
    .background(.quaternary.opacity(fits ? 0 : 0.5))
    .clipped()
  }

  nonisolated static let coverHeights: ClosedRange<CGFloat> = 100...260
  /// Whether filling the cover's frame keeps the whole image, within a few percent.
  nonisolated static func coverFills(aspect: CGFloat, width: CGFloat) -> Bool {
    guard aspect > 0, width > 0 else { return true }
    let natural = width / aspect
    return natural >= coverHeights.lowerBound * 0.95 && natural <= coverHeights.upperBound * 1.05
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
    if let width = image.width, let height = image.height, width > 0, height > 0 {
      return CGFloat(width) / CGFloat(height)
    } else if let resource,
      let locked = mediaLayout?.aspectRatio(for: resource.identity, account: owner.id)
    {
      return locked
    }
    return 1.91
  }

  private func imageHeight(aspect: CGFloat) -> CGFloat {
    let range = Self.coverHeights
    return min(
      range.upperBound, max(range.lowerBound, availableWidth / max(0.5, aspect)))
  }
}

import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Sizes shared by the profile, list and community headers.
nonisolated enum EntityHeaderMetrics {
  /// X's banners are three times as wide as they are tall, on the page and in the editors.
  static let bannerAspectRatio: CGFloat = 3
  /// X makes a community's banner 5:2 and people set its name in it, so it shows whole.
  static let communityBannerAspectRatio: CGFloat = 2.5
  /// The ring of page colour that sets a picture off the banner it overlaps.
  static let pictureRing: CGFloat = 3
  /// A list's or community's symbol in its header, the row's `entityIcon` grown.
  static let iconSize: CGFloat = 56
  /// A list's or community's rounded square: the control corner at row size, the media corner
  /// once grown for a header.
  static func iconCorner(size: CGFloat) -> CGFloat {
    size > ReadingStyle.minimumTap ? ReadingStyle.mediaRadius : ReadingStyle.controlRadius
  }
  static func iconShape(size: CGFloat) -> RoundedRectangle {
    RoundedRectangle(cornerRadius: iconCorner(size: size))
  }
}

/// The top of a profile, list or community page, in one order: an optional 3:1 banner; the
/// picture (an avatar, or the entity's symbol) with the page's actions at the end of its row;
/// the name and the handle or owner; then the page's own details (description, facts, counts,
/// statuses). Over a banner the picture rises by half its height inside a ring of page colour.
/// A landscape phone puts the name and actions beside the picture, so the first screen ends
/// with them in view; accessibility sizes stack everything at the column's leading edge.
struct EntityHeader<Picture: View, Actions: View, Identity: View, Details: View>: View {
  var banner: EntityBanner? = nil
  /// The picture's diameter, which sets how far it rises over a banner.
  let pictureSize: CGFloat
  /// A list's or community's square picture (`EntityIcon`) takes a ring of its own corner over a
  /// banner; nil for an avatar's circle.
  var squarePictureCorner: CGFloat? = nil
  @ViewBuilder let picture: Picture
  /// The page's actions, given whether they end the picture's row (main action last) or start
  /// a row of their own (main action first).
  @ViewBuilder let actions: (_ trailing: Bool) -> Actions
  @ViewBuilder let identity: Identity
  @ViewBuilder let details: Details
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.verticalSizeClass) private var verticalSizeClass

  var body: some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      if let banner { banner }
      if dynamicType.isAccessibilitySize {
        framedPicture.padding(.top, overlap)
        identity
        leadingActions
      } else if verticalSizeClass == .compact {
        HStack(alignment: .center, spacing: ReadingStyle.cardInset) {
          framedPicture
          VStack(alignment: .leading, spacing: ReadingStyle.inlineGap) {
            identity
            leadingActions
          }
        }
        .padding(.top, overlap)
      } else {
        // As on X, the actions end the picture's row instead of taking a row of their own.
        HStack(alignment: .bottom, spacing: ReadingStyle.columnSpacing) {
          framedPicture
          Spacer(minLength: ReadingStyle.columnSpacing)
          HStack(spacing: ReadingStyle.columnSpacing) { actions(true) }
            .controlSize(.regular).buttonBorderShape(.capsule)
        }
        .padding(.top, overlap)
        identity
      }
      details
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// Over a banner, the ringed picture's centre sits on the banner's lower edge.
  private var overlap: CGFloat {
    banner == nil ? 0 : -(pictureSize / 2 + EntityHeaderMetrics.pictureRing)
  }

  @ViewBuilder private var framedPicture: some View {
    if banner != nil {
      let ring = EntityHeaderMetrics.pictureRing
      if let corner = squarePictureCorner {
        picture.padding(ring).background(
          .background, in: RoundedRectangle(cornerRadius: corner + ring))
      } else {
        picture.padding(ring).background(.background, in: Circle())
      }
    } else {
      picture
    }
  }

  /// One row of capsules, wrapping to one under another when they do not fit.
  private var leadingActions: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: ReadingStyle.columnSpacing) { actions(false) }
      VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) { actions(false) }
    }
    .controlSize(.regular).buttonBorderShape(.capsule)
  }
}

/// An entity header's name in the header's title size, with an optional symbol after it (a
/// private list's lock).
struct EntityName: View {
  let name: String
  var verified = false
  var symbol: String? = nil
  var identifier: String? = nil
  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
      Text(verbatim: name).font(.title3.weight(.bold))
        .accessibilityIdentifier(identifier ?? "entity-name")
      VerifiedBadge(verified: verified, font: .subheadline)
      if let symbol {
        Image(systemName: symbol).font(.subheadline).foregroundStyle(.secondary)
      }
    }
    .accessibilityAddTraits(.isHeader)
  }
}

/// A list's or community's picture, as its directory row shows it and grown for the header: its
/// banner's centre when it has one, otherwise its symbol. A rounded square, not a circle — lists
/// and communities are not people, whose avatars are round.
struct EntityIcon: View {
  let symbol: String
  var size: CGFloat = EntityHeaderMetrics.iconSize
  var picture: EntityPicture? = nil
  @Environment(\.displayScale) private var scale
  @State private var pictureShown = false

  var body: some View {
    let shape = EntityHeaderMetrics.iconShape(size: size)
    // The symbol keeps its proportion to the square, so it never pokes out of it; it stays
    // under the picture while that loads or if it cannot be read.
    Image(systemName: symbol)
      .font(.system(size: size * 0.42, weight: .medium))
      .frame(width: size, height: size).foregroundStyle(.secondary)
      .background(ReadingStyle.placeholderFill, in: shape)
      .overlay {
        if let picture {
          RemoteImage(
            request: ImageRequest(
              resource: picture.resource, access: .account(picture.owner),
              environment: picture.environment,
              maximumDimension: ImageRequest.displayDimension(size * scale)),
            loader: picture.images, contentMode: .fill, showsRetryControl: false,
            onLoadedChange: { pictureShown = $0 }
          )
          .frame(width: size, height: size).opacity(pictureShown ? 1 : 0)
        }
      }
      .clipShape(shape)
      .hairline(in: shape)
      .accessibilityHidden(true)
  }
}

/// The picture an `EntityIcon` shows in place of its symbol: a community's banner.
struct EntityPicture {
  let resource: RoostMedia.ImageResource
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment

  init?(
    url: URL?, owner: AccountRef, images: any ImageLoading, environment: MediaEnvironment
  ) {
    guard let url, let resource = try? ImageVariantResolver.resolve(url) else { return nil }
    self.resource = resource
    self.owner = owner
    self.images = images
    self.environment = environment
  }
}

/// A 3:1 banner across the top of a header. On a phone it reaches the screen's edges; in a
/// wider column it keeps to the column with the media corner and hairline. A picture that fails
/// offers its own retry over the banner.
struct EntityBanner: View {
  let resource: RoostMedia.ImageResource
  let owner: AccountRef
  let images: any ImageLoading
  let environment: MediaEnvironment
  var label: String? = nil
  var identifier = "entity-banner"
  var aspectRatio = EntityHeaderMetrics.bannerAspectRatio
  @Environment(\.horizontalSizeClass) private var sizeClass
  @Environment(\.displayScale) private var scale

  var body: some View {
    let wide = sizeClass == .regular
    let corner = wide ? ReadingStyle.mediaRadius : 0
    // Negative padding offers the picture the bleed's width, so it keeps its shape at full width.
    Color.clear.aspectRatio(aspectRatio, contentMode: .fit)
      .overlay {
        GeometryReader { geometry in
          RemoteImage(
            request: ImageRequest(
              resource: resource, access: .account(owner), environment: environment,
              maximumDimension: ImageRequest.displayDimension(geometry.size.width * scale)),
            loader: images, contentMode: .fill, imageLabel: label
          )
          .frame(width: geometry.size.width, height: geometry.size.height)
        }
      }
      .background(ReadingStyle.placeholderFill)
      .clipShape(RoundedRectangle(cornerRadius: corner))
      .hairline(cornerRadius: corner)
      .padding(.horizontal, wide ? 0 : -ReadingStyle.pageInset)
      .accessibilityIdentifier(identifier)
  }
}

extension EntityBanner: Equatable {
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.resource == rhs.resource && lhs.owner == rhs.owner
  }
}

/// A count in a header: the number in semibold over the secondary noun, on one line, every count
/// in one size and in one order (Following, Followers, Posts; Members, Followers). One that opens
/// a page keeps a 44 pt target hanging above and below the line, so the line keeps its height.
struct CountLink: View {
  let value: Int
  let noun: Text
  var route: AppRoute? = nil
  var action: (() -> Void)? = nil
  var identifier: String? = nil
  /// Headers use the subheadline; the focused post's stats use its metadata size (D26).
  var font: Font = .subheadline
  @Environment(\.openRoute) private var openRoute

  var body: some View {
    if route != nil || action != nil {
      Button {
        if let action {
          action()
        } else if let route {
          openRoute?.open(route)
        }
      } label: {
        label.overhangingTarget()
      }
      .buttonStyle(.plain).pointerHighlight()
      .accessibilityIdentifier(identifier ?? "count-link")
    } else {
      label
    }
  }

  private var label: some View {
    HStack(alignment: .firstTextBaseline, spacing: ReadingStyle.inlineGap) {
      // A header shows one profile, list or community: its count rolls to a new value.
      ReadingCount(value: value).fontWeight(.semibold).foregroundStyle(.primary)
        .rollingCount(value)
      noun.foregroundStyle(.secondary)
    }
    .font(font)
    .accessibilityElement(children: .combine)
  }

  static func posts(_ count: Int) -> Text {
    count == 1 ? Text("Post (count)") : Text("Posts")
  }
  static func followers(_ count: Int) -> Text {
    count == 1 ? Text("Follower") : Text("Followers")
  }
  static func members(_ count: Int) -> Text {
    Text(verbatim: ReadingCountNoun.members.title(for: count))
  }
}

/// A header's counts along one line, wrapping when they must but never reordering.
struct CountRow<Content: View>: View {
  @ViewBuilder let content: Content
  var body: some View {
    FlowLayout(spacing: ReadingStyle.groupGap, lineSpacing: ReadingStyle.columnSpacing) {
      content
    }
  }
}

/// A state of the relationship that is not an action, such as Muted or Blocked: a small chip of
/// secondary footnote text after its symbol, in the tertiary fill.
struct StatusChip: View {
  let title: LocalizedStringKey
  let systemImage: String
  var body: some View {
    Label(title, systemImage: systemImage).labelStyle(.readingInline)
      .font(.footnote).foregroundStyle(.secondary)
      .padding(.horizontal, MediaBadgeMetrics.horizontalPadding)
      .padding(.vertical, MediaBadgeMetrics.verticalPadding)
      .background(.fill.tertiary, in: Capsule())
  }
}

/// An action in a header's row of capsules drawn as its symbol alone. The symbol is drawn as text
/// so it keeps the line's height, and the capsule is as tall as Follow's beside it.
struct EntityActionIcon: View {
  let title: LocalizedStringKey
  let systemImage: String
  var body: some View {
    Label {
      Text(title)
    } icon: {
      Text(Image(systemName: systemImage))
    }
    .labelStyle(.iconOnly)
  }
}

/// A header's More menu: the ellipsis in a bordered capsule in the label colour, like its
/// siblings that are not the page's main action (`quietCapsuleAction()`). A menu takes taps
/// only inside its own frame, so the 44 pt target is the label and the capsule within it is a
/// system bordered button shown for its look, not tapped.
struct EntityMoreMenu<Content: View>: View {
  var alignment: Alignment = .center
  let identifier: String
  @ViewBuilder let content: Content
  var body: some View {
    ReadingMenu {
      content
    } label: {
      Button {
      } label: {
        EntityActionIcon(title: "More", systemImage: "ellipsis")
      }
      .quietCapsuleAction().allowsHitTesting(false).accessibilityHidden(true)
      .minimumTapTarget(alignment: alignment)
    }
    .buttonStyle(.plain).accessibilityLabel(Text("More"))
    .accessibilityIdentifier(identifier)
  }
}

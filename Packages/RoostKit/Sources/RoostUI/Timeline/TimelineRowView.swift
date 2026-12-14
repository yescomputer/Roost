import Foundation
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

/// Controls whether `TimelineRowView` renders a complete row or the header / tail bookend of a
/// focal detail post whose expanded Article has been split into paragraph list items.
nonisolated enum TimelineRowSection: Hashable, Sendable {
  case full
  case articleHeader(focalChildIndex: Int)
  case articleTail(focalChildIndex: Int)
}

/// Its version is prepared off the main actor from the actual row value. Ordinary rows do
/// not read page-wide focus, scrolling, correction or disclosure state in their body.
struct TimelineRowView: View, Equatable {
  @Environment(\.readingDisplay.accent) private var readingAccent
  let row: TimelineEntryRow
  let version: UUID
  let focused: Bool
  let query: QueryIdentity
  let account: AccountRef
  let model: TimelinePageModel
  let renderingID: UUID
  let images: any ImageLoading
  let environment: MediaEnvironment
  let scope: ReadingZoomScope
  let zoomNamespace: Namespace.ID
  let revealedPosts: Set<String>
  let loads: [LoadDirection: DirectionLoadState]
  let readStartedAt: ContinuousClock.Instant?
  let canReadEarlier: Bool
  let windowLoading: Bool
  let showsWindowGaps: Bool
  /// The page's section controls, shown under its owner's header.
  let sectionControls: AnyView?
  let localSearchControls: AnyView?
  var mediaGrid = false
  var section: TimelineRowSection = .full
  let reveal: (String) -> Void
  let openMedia: (PostRowModel, Media, ReadingZoomSource?, MediaPlaybackPlacement?, Bool) -> Void
  @Environment(\.openRoute) private var openRoute
  @Environment(\.dynamicTypeSize) private var dynamicType
  @Environment(\.readingDisplay.density) private var density
  @Environment(\.readingDisplay.pageBackground) private var pageBackground
  /// An entity's round icon grows with the text, within bounds that keep it clear of the
  /// row's text.
  @ScaledMetric(relativeTo: .body) private var entityIconSize: CGFloat = 40
  private var layout: ReadingLayout { ReadingLayout(density) }

  static func == (lhs: Self, rhs: Self) -> Bool {
    // Opaque header controls are supplied by their owning page. Keep them updating until
    // they have their own explicit value identity; there are only bounded header rows.
    !lhs.hasDynamicHeader && !rhs.hasDynamicHeader
      && lhs.version == rhs.version && lhs.focused == rhs.focused
      && lhs.query == rhs.query && lhs.account == rhs.account
      && lhs.model === rhs.model && lhs.renderingID == rhs.renderingID
      && ObjectIdentifier(lhs.images) == ObjectIdentifier(rhs.images)
      && lhs.environment == rhs.environment && lhs.scope === rhs.scope
      && lhs.zoomNamespace == rhs.zoomNamespace && lhs.revealedPosts == rhs.revealedPosts
      && lhs.loads == rhs.loads && lhs.canReadEarlier == rhs.canReadEarlier
      && lhs.windowLoading == rhs.windowLoading
      && lhs.showsWindowGaps == rhs.showsWindowGaps
      && lhs.mediaGrid == rhs.mediaGrid
      && lhs.section == rhs.section
  }
  private var ownsPage: Bool {
    model.renderingID == renderingID && model.owns(query: query, account: account)
  }
  private var hasDynamicHeader: Bool {
    guard
      query.timeline == .user || query.timeline == .userName || query.timeline == .post
        || query.timeline == .community || query.timeline == .list
    else { return false }
    return row.children.contains { child in
      switch child.content {
      case .user(let user): isProfileOwner(user)
      case .post(let post): query.timeline == .post && post.id?.postID == query.owner
      case .community(let community): query.timeline == .community && community.id == query.owner
      case .list(let list): query.timeline == .list && list.id == query.owner
      default: false
      }
    }
  }
  private var topPadding: CGFloat {
    if mediaGrid { return 0 }
    switch section {
    case .full, .articleHeader: return layout.rowTop
    case .articleTail(let focalIndex):
      if row.children.indices.contains(focalIndex),
        case .post(let post) = row.children[focalIndex].content,
        let article = post.article,
        ArticleFooterView.hasContent(for: article)
      {
        return 8
      }
      return 0
    }
  }

  private var bottomPadding: CGFloat {
    if mediaGrid { return 0 }
    switch section {
    case .full, .articleTail: return layout.rowBottom
    case .articleHeader: return 8
    }
  }

  private var showsTopMetadata: Bool {
    if case .articleTail = section { return false }
    return true
  }

  private var showsBottomFooter: Bool {
    if case .articleHeader = section { return false }
    return true
  }

  private var displayedChildren: [TimelineRenderingChild] {
    let all = Array(row.renderingChildren)
    switch section {
    case .full:
      return all
    case .articleHeader(let focalIndex):
      guard focalIndex >= 0, focalIndex < all.count else { return all }
      return Array(all[0...focalIndex])
    case .articleTail(let focalIndex):
      guard focalIndex >= 0, focalIndex < all.count else { return all }
      return Array(all[focalIndex..<all.count])
    }
  }

  private func postSection(for childIndex: Int) -> TimelinePostSection {
    switch section {
    case .full: return .full
    case .articleHeader(let focalIndex):
      return childIndex == focalIndex ? .articleHeader : .full
    case .articleTail(let focalIndex):
      return childIndex == focalIndex ? .articleTail : .full
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: layout.moduleSpacing) {
        if showsTopMetadata, let title = row.moduleTitle { Text(title).font(.headline) }
        if showsTopMetadata, row.pinned, !mediaGrid,
          row.children.contains(where: {
            if case .post = $0.content { true } else { false }
          })
        {
          Label("Pinned", systemImage: "pin").font(.caption).foregroundStyle(.secondary)
        }
        if mediaGrid, row.children.count > 1 {
          LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4
          ) {
            children
          }
        } else {
          children
        }
        // Discover people is the page "Show more" opens; it does not link to itself.
        if showsBottomFooter, row.connectsPeople == true, query.timeline != .connectPeople {
          routeLink(.connectPeople) {
            Text("Show more").minimumTapTarget(alignment: .leading)
          }
          .accessibilityIdentifier("explore-who-to-follow-more")
        }
      }
      .padding(.horizontal, mediaGrid ? 0 : ReadingStyle.pageInset)
      .padding(.top, topPadding)
      .padding(.bottom, bottomPadding)
      .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading).frame(maxWidth: .infinity)
      if !mediaGrid, showsBottomFooter {
        Divider().frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
      }
    }
    .background(focused ? readingAccent.opacity(0.12) : .clear)
  }
  private var children: some View {
    let connections =
      mediaGrid ? [:] : TimelineConversationLayout.connections(for: row, timeline: query.timeline)
    // One VStack per child keeps ForEach on SwiftUI's fast path; its spacing matches the parent.
    return ForEach(displayedChildren) { rendered in
      let index = rendered.index
      let child = rendered.child
      let connection = connections[child.id] ?? .none
      let childPostSection = postSection(for: index)
      let previousIsGap =
        index > 0
        && {
          if case .gap = row.children[index - 1].content { true } else { false }
        }()
      VStack(alignment: .leading, spacing: layout.moduleSpacing) {
        if childPostSection != .articleTail {
          if showsWindowGaps, row.windowGaps.contains(child.id) {
            TimelineWindowGapView(
              canReadEarlier: canReadEarlier, isLoading: windowLoading,
              load: { if ownsPage { model.loadWindow() } })
          } else if connection.hasGapAbove, !previousIsGap, let target = connection.threadTarget {
            TimelineConversationGapCueView(target: target) { postID in
              if ownsPage { openRoute?.open(.post(postID)) }
            }
          }
        }
        childView(
          child.content,
          childIndex: index,
          occurrence: rendered.occurrence,
          entry: row.id, child: child.id,
          rowStateItem: rendered.id == .focal
            ? .focal(query, account) : .entry(row.id, child: child.id),
          renderingID: renderingID, unread: row.unread,
          scope: scope, connection: connection, postSection: childPostSection)
      }
    }
  }
  @ViewBuilder private func childView(
    _ content: TimelineRowContent, childIndex: Int, occurrence: OccurrenceIdentity?,
    entry: EntryIdentity,
    child: String, rowStateItem: TimelineRowStateKey.Item,
    renderingID: UUID, unread: Bool?, scope: ReadingZoomScope,
    connection: TimelineConversationConnection, postSection: TimelinePostSection
  ) -> some View {
    switch content {
    case .post(let post):
      RowStage {
        postChildView(
          post, occurrence: occurrence, entry: entry, child: child, rowStateItem: rowStateItem,
          renderingID: renderingID,
          scope: scope, connection: connection, postSection: postSection)
      }
    default:
      RowStage {
        nonPostChildView(
          content, childIndex: childIndex, entry: entry, child: child, unread: unread)
      }
    }
  }
  @ViewBuilder private func postChildView(
    _ post: PostRowModel, occurrence: OccurrenceIdentity?, entry: EntryIdentity, child: String,
    rowStateItem: TimelineRowStateKey.Item,
    renderingID: UUID, scope: ReadingZoomScope, connection: TimelineConversationConnection,
    postSection: TimelinePostSection
  ) -> some View {
    if let notice = post.filtered, let id = post.id, !revealedPosts.contains(id.postID) {
      HStack(spacing: 10) {
        Label("Hidden by filter: \(notice.summary)", systemImage: "line.3.horizontal.decrease")
          .font(.callout).foregroundStyle(.secondary)
        Spacer(minLength: 8)
        Button("Show") { if ownsPage { reveal(id.postID) } }.buttonStyle(.bordered)
          .accessibilityIdentifier("show-filtered-post")
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("filtered-post")
    } else {
      TimelinePostCell(
        post: post, occurrence: occurrence, model: model, renderingID: renderingID,
        images: images, environment: environment,
        // A post page shows its focal post in full; replies in its thread stay rows.
        expanded: query.timeline == .post && post.id?.postID == query.owner,
        openMedia: { media, source, revealed in
          guard ownsPage, scope.valid, scope.owner == account else { return }
          openMedia(
            post, media, source,
            post.id.map { MediaPlaybackPlacement(entry: entry, child: child, post: $0) },
            revealed)
        }, zoomScope: scope, zoomNamespace: zoomNamespace, entry: entry, child: child,
        rowStateItem: rowStateItem,
        mediaGrid: mediaGrid, conversationConnection: connection, section: postSection)
    }
    if query.timeline == .bookmarks {
      BookmarkRemovalNotice(post: post, rowStateItem: rowStateItem).id(post.id)
    }
    if postSection != .articleHeader, query.timeline == .post, post.id?.postID == query.owner {
      FocalReplyOrderControl()
    }
  }
  @ViewBuilder private func nonPostChildView(
    _ content: TimelineRowContent, childIndex: Int, entry: EntryIdentity, child: String,
    unread: Bool?
  ) -> some View {
    switch content {
    case .post:
      EmptyView()
    case .trend(let trend):
      ExploreTrendRow(
        trend: trend,
        position: model.trendPosition(
          entry: entry, child: row.preservesContext ? child : nil), owner: account)
    case .user(let user) where isProfileOwner(user):
      ProfileHeaderView(user: user, images: images, environment: environment, owner: account)
      sectionControls
    case .user(let user) where query.timeline == .relationshipDirectory:
      if let directory = RelationshipDirectory(rawValue: query.child ?? "") {
        RelationshipDirectoryRow(
          user: user, owner: account, directory: directory, images: images, environment: environment
        )
      }
    case .user(let user):
      HStack {
        routeLink(.user(.id(user.id))) {
          entityRowLayout(centered: false).callAsFunction {
            ReadingAvatar(
              url: user.avatar, owner: account, images: images, environment: environment)
            VStack(alignment: .leading, spacing: 2) {
              Text(user.name).font(ReadingStyle.name)
              if let username = user.username {
                Text("@\(username)").font(ReadingStyle.metadata).foregroundStyle(.secondary)
              }
              if let bio = user.bio { Text(bio).font(ReadingStyle.metadata).lineLimit(2) }
            }
          }.fullWidthTapTarget()
        }.buttonStyle(.plain).pointerHighlight()
          .accessibilityIdentifier("timeline-user")
        if [.explore, .exploreSegment, .connectPeople].contains(query.timeline) {
          ProfileFollowButton(user: user, owner: account, identifier: "recommendation-follow")
        }
      }
    case .list(let list) where query.timeline == .list && list.id == query.owner:
      ListHeaderView(
        list: list, owner: account, readStartedAt: readStartedAt, images: images,
        environment: environment)
    case .list(let list):
      HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
        routeLink(.list(list.id)) {
          entityRowLayout(centered: list.description == nil).callAsFunction {
            entityIcon("list.bullet")
            VStack(alignment: .leading, spacing: 4) {
              HStack(spacing: ReadingStyle.componentSpacing) {
                Text(list.name).font(ReadingStyle.name)
                if list.isPrivate == true {
                  Image(systemName: "lock.fill").font(.caption)
                }
              }
              if let description = list.description {
                Text(description).font(ReadingStyle.metadata).lineLimit(2)
              }
              let metadataLayout =
                dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 8))
              metadataLayout {
                if let owner = list.ownerUsername { Text("@\(owner)") }
                if let members = list.memberCount {
                  ReadingCount(value: members, noun: .members)
                }
                if query.timeline != .lists, let followers = list.subscriberCount {
                  ReadingCount(value: followers, noun: .followers)
                }
              }.font(.caption).foregroundStyle(.secondary)
            }
          }.fullWidthTapTarget()
        }.buttonStyle(.plain).pointerHighlight()
        // Suggested lists can be followed in place, as on X.
        if query.timeline == .listDiscovery {
          ListRowFollowButton(list: list, owner: account, readStartedAt: readStartedAt)
        }
      }
    case .community(let community)
    where query.timeline == .community && community.id == query.owner:
      CommunityHeaderView(
        community: community, owner: account, readStartedAt: readStartedAt)
      sectionControls
      localSearchControls
    case .community(let community):
      routeLink(.community(community.id)) {
        entityRowLayout(
          centered: query.timeline == .communities || community.description == nil
        ).callAsFunction {
          entityIcon("person.3.fill")
          VStack(alignment: .leading, spacing: 4) {
            Text(community.name).font(ReadingStyle.name)
            if let members = community.memberCount {
              ReadingCount(value: members, noun: .members)
                .font(.caption).foregroundStyle(.secondary)
            }
            // Suggested communities say what they are about; joined ones are already known.
            if query.timeline != .communities, let description = community.description {
              Text(description).font(ReadingStyle.metadata).lineLimit(2)
            }
          }
        }.fullWidthTapTarget()
      }.buttonStyle(.plain).pointerHighlight()
        .accessibilityIdentifier("timeline-community")
    case .topic(let topic):
      routeLink(.topic(topic.id)) {
        Label(topic.name, systemImage: "number").fullWidthTapTarget()
      }.buttonStyle(.plain).pointerHighlight()
    case .gap(let direction):
      directionControl(
        direction,
        title: TimelineConversationLayout.isConversationGap(at: childIndex, in: row)
          ? "Show more replies" : "Load more")
    case .notification(let notification):
      notificationRow(notification, unread: unread == true)
    case .label(let text): Text(text).font(.callout).foregroundStyle(.secondary)
    case .tile(let title, let link):
      Group {
        if let link {
          Link(title, destination: link)
        } else {
          Text(title).foregroundStyle(.secondary)
        }
      }
      .font(.callout).accessibilityIdentifier("timeline-tile")
    case .unavailable(let link):
      VStack(alignment: .leading) {
        if query.timeline == .postInteractions,
          [PostInteractionDirectory.likes.rawValue, PostInteractionDirectory.reposts.rawValue]
            .contains(query.child ?? "")
        {
          Label(
            "Some account information could not be displayed.", systemImage: "person.crop.circle"
          )
          .font(.callout).frame(minHeight: 44, alignment: .leading).accessibilityIdentifier(
            "unavailable-interaction-account")
        } else {
          Text("Content unavailable").foregroundStyle(.secondary)
        }
        if let link { Link("Open link", destination: link) }
      }
    }
  }
  /// Notifications use a post row's grid: the first person's avatar fills the avatar gutter at
  /// the page inset and the text starts where a post's text does, so the two lists share one
  /// left edge. The type is a badge on the avatar's corner, and a notification without people
  /// shows the type itself in the avatar's place. Other people in a grouped notification sit
  /// beside the text. An unread row shows one dot in the page inset beside the avatar, which
  /// VoiceOver reads as new. At accessibility sizes the avatar and the other people take a line
  /// above the text, as a post's header does, so the text keeps the full width.
  private func notificationRow(_ notification: NotificationRowModel, unread: Bool) -> some View {
    let people = notification.actors.filter(\.available)
    let others = Array(people.dropFirst())
    return Group {
      if dynamicType.isAccessibilitySize {
        VStack(alignment: .leading, spacing: layout.componentSpacing) {
          HStack(alignment: .center, spacing: layout.columnSpacing) {
            notificationGutter(notification, actor: people.first, unread: unread)
            notificationParticipants(others)
          }
          notificationContent(notification)
        }
      } else {
        HStack(alignment: .top, spacing: layout.columnSpacing) {
          notificationGutter(notification, actor: people.first, unread: unread)
          notificationContent(notification)
          notificationParticipants(others)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain).accessibilityIdentifier("timeline-notification")
  }

  private static let unreadDotSize: CGFloat = 8
  private static let badgeSize: CGFloat = 16
  private static let badgeRing: CGFloat = 2
  /// How far the badge hangs past the avatar's corner; it stays clear of the text column.
  private static let badgeOverhang: CGFloat = 4
  private static let participantAvatar: CGFloat = 24

  /// The avatar gutter. The unread dot is centred in the page inset to its leading side.
  private func notificationGutter(
    _ notification: NotificationRowModel, actor: UserRowModel?, unread: Bool
  ) -> some View {
    ZStack(alignment: .bottomTrailing) {
      if let actor {
        notificationAvatar(actor, diameter: ReadingStyle.avatar)
        notificationBadge(notification.icon)
          .offset(x: Self.badgeOverhang, y: Self.badgeOverhang)
      } else {
        notificationTypeAvatar(notification.icon)
      }
    }
    .frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
    .overlay(alignment: .leading) {
      if unread {
        unreadDot.offset(x: -(ReadingStyle.pageInset + Self.unreadDotSize) / 2)
      }
    }
  }

  private var unreadDot: some View {
    Circle().fill(.tint).frame(width: Self.unreadDotSize, height: Self.unreadDotSize)
      .accessibilityElement().accessibilityLabel(Text("New"))
      .accessibilityIdentifier("notification-unread")
      .accessibilitySortPriority(1)
  }

  /// Other people in a grouped notification overlap beside the text, apart from the post link.
  /// One more person opens their profile; several open a menu of everyone after the first.
  /// The control answers taps across 44 pt but sets only its visible height, so the row does
  /// not grow for it.
  @ViewBuilder private func notificationParticipants(_ others: [UserRowModel]) -> some View {
    let overhang = (44 - Self.participantAvatar) / 2
    if others.count == 1, let actor = others.first {
      notificationAvatar(actor, diameter: Self.participantAvatar)
    } else if others.count > 1 {
      Menu {
        ForEach(others, id: \.id) { actor in
          Button(actor.name) {
            guard ownsPage else { return }
            openRoute?.open(.user(.id(actor.id)))
          }
        }
      } label: {
        HStack(spacing: -Self.participantAvatar / 3) {
          ForEach(others.prefix(3), id: \.id) { actor in
            ReadingAvatar(
              url: actor.avatar, owner: account, images: images, environment: environment,
              diameter: Self.participantAvatar
            )
            .padding(1.5).background(pageStyle, in: Circle())
          }
        }
        .padding(overhang).contentShape(Rectangle())
      }
      .buttonStyle(.plain).padding(-overhang)
      .accessibilityLabel(Text("\(others.count) more people"))
      .accessibilityIdentifier("notification-more-actors")
    }
  }

  /// The text and its time form one block that is at least 44 pt tall, so a one-line
  /// notification is still easy to open without a gap between its text and its time.
  @ViewBuilder private func notificationContent(_ notification: NotificationRowModel) -> some View {
    if let target = notification.target {
      routeLink(.post(target)) {
        notificationBlock(notification)
          .frame(minHeight: 44, alignment: .topLeading).contentShape(Rectangle())
      }
      .buttonStyle(.plain).disabled(!ownsPage)
      .accessibilityIdentifier("notification-target")
    } else if let url = notification.url {
      Link(destination: url) {
        notificationBlock(notification)
          .frame(minHeight: 44, alignment: .topLeading).contentShape(Rectangle())
      }.buttonStyle(.plain).disabled(!ownsPage)
        .accessibilityIdentifier("notification-external-link")
    } else {
      notificationBlock(notification)
    }
  }

  private func notificationBlock(_ notification: NotificationRowModel) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      notificationMessage(notification)
      if let date = notification.createdAt {
        ReadingDate(date: date)
          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
          .accessibilityIdentifier("notification-time")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func notificationMessage(_ notification: NotificationRowModel) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
      Text(
        notificationLabel(
          notification.text, ownsLink: notification.target != nil || notification.url != nil)
      )
      .font(ReadingStyle.name)
      if let context = notification.contextText {
        Text(
          notificationLabel(
            context, ownsLink: notification.target != nil || notification.url != nil)
        )
        .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
        .accessibilityIdentifier("notification-post-context")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
  }

  private func notificationLabel(_ text: AttributedString, ownsLink: Bool)
    -> AttributedString
  {
    guard ownsLink else { return text }
    var label = text
    // The row's one post link owns this text; participants have separate profile controls.
    label.link = nil
    return label
  }

  /// Avatar beside a user, list or community row's text; stacked above it at accessibility sizes.
  /// A one-line title centres on its round icon; longer text starts level with its top.
  private func entityRowLayout(centered: Bool = false) -> AnyLayout {
    dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
      : AnyLayout(
        HStackLayout(alignment: centered ? .center : .top, spacing: ReadingStyle.columnSpacing))
  }

  /// The symbol keeps its proportion to the circle, so it never pokes out of it.
  private func entityIcon(_ symbol: String) -> some View {
    let size = min(entityIconSize, 64)
    return Image(systemName: symbol)
      .font(.system(size: size * 0.42, weight: .medium))
      .frame(width: size, height: size).foregroundStyle(.secondary)
      .background(.quaternary, in: Circle()).accessibilityHidden(true)
  }

  /// The visible avatar keeps its size in the grid; its link answers taps across 44 pt.
  private func notificationAvatar(_ actor: UserRowModel, diameter: CGFloat) -> some View {
    routeLink(.user(.id(actor.id))) {
      ReadingAvatar(
        url: actor.avatar, owner: account, images: images, environment: environment,
        diameter: diameter
      )
      .contentShape(Rectangle().inset(by: -max(0, 44 - diameter) / 2))
    }.buttonStyle(.plain).accessibilityLabel(Text(actor.name))
      .accessibilityIdentifier("notification-author")
  }

  /// Prefers the injected `openRoute` action so navigation works inside hosted `UICollectionView`
  /// cells outside SwiftUI's `NavigationStack` graph, falling back to `NavigationLink`.
  @ViewBuilder private func routeLink<Label: View>(
    _ route: AppRoute, @ViewBuilder label: () -> Label
  ) -> some View {
    if let openRoute {
      Button(action: { openRoute.open(route) }, label: label)
    } else {
      NavigationLink(value: route, label: label)
    }
  }

  /// Separates a badge or a stacked avatar from what it overlaps, on any page colour.
  private var pageStyle: AnyShapeStyle {
    pageBackground.map(AnyShapeStyle.init) ?? AnyShapeStyle(.background)
  }

  /// The type's symbol on its colour, ringed in the page colour so it stands off the avatar.
  /// Each type has its own shape, so the colour is never the only cue.
  private func notificationBadge(_ icon: String?) -> some View {
    Image(systemName: notificationSymbol(icon))
      .font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
      .frame(width: Self.badgeSize, height: Self.badgeSize)
      .background(notificationColor(icon), in: Circle())
      .padding(Self.badgeRing).background(pageStyle, in: Circle())
      .allowsHitTesting(false)
      .accessibilityElement().accessibilityLabel(Text(notificationName(icon)))
      .accessibilitySortPriority(2)
  }

  /// A notification without people shows its type at the avatar's size, so the grid holds.
  private func notificationTypeAvatar(_ icon: String?) -> some View {
    let color = notificationColor(icon)
    return Image(systemName: notificationSymbol(icon))
      .font(.system(size: ReadingStyle.avatar * 0.42, weight: .semibold))
      .foregroundStyle(color)
      .frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
      .background(color.opacity(0.15), in: Circle())
      .accessibilityElement().accessibilityLabel(Text(notificationName(icon)))
      .accessibilitySortPriority(2)
  }
  private func notificationColor(_ icon: String?) -> Color {
    switch icon {
    case "heart_icon": .pink
    case "retweet_icon": .green
    case "person_icon", "people_icon", "reply_icon", "tweet_icon", "mention_icon",
      "notification_icon":
      readingAccent
    case "recommendation_icon", "spaces_icon": .purple
    case "report_icon", "safety_icon": .orange
    default: .gray
    }
  }
  private func notificationName(_ icon: String?) -> String {
    switch icon {
    case "heart_icon": String(localized: "Like notification")
    case "retweet_icon": String(localized: "Repost notification")
    case "person_icon", "people_icon": String(localized: "Follow notification")
    case "reply_icon", "tweet_icon": String(localized: "Reply notification")
    case "mention_icon": String(localized: "Mention notification")
    case "recommendation_icon": String(localized: "Recommendation notification")
    case "report_icon", "safety_icon": String(localized: "Safety notification")
    case "spaces_icon": String(localized: "Space notification")
    default: String(localized: "Notification")
    }
  }
  private func notificationSymbol(_ icon: String?) -> String {
    switch icon {
    case "heart_icon": "heart.fill"
    case "retweet_icon": "arrow.2.squarepath"
    case "person_icon", "people_icon": "person.fill.badge.plus"
    case "reply_icon", "tweet_icon": "bubble.left.fill"
    case "mention_icon": "at"
    case "recommendation_icon": "sparkles"
    case "report_icon", "safety_icon": "exclamationmark.shield.fill"
    case "spaces_icon": "mic.fill"
    default: "bell.fill"
    }
  }

  /// User suggestions in the Posts response remain links, not additional profile headers.
  private func isProfileOwner(_ user: UserRowModel) -> Bool {
    if query.timeline == .user { return user.id.userID == query.owner }
    if query.timeline == .userName, let name = user.username, let owner = query.owner {
      return name.caseInsensitiveCompare(owner) == .orderedSame
    }
    return false
  }
  private func directionControl(_ direction: LoadDirection, title: LocalizedStringKey) -> some View
  {
    TimelineDirectionControl(
      state: loads[direction], title: title,
      load: {
        if ownsPage { model.load(direction) }
      })
  }
}

struct TimelineDirectionControl: View {
  let state: DirectionLoadState?
  let title: LocalizedStringKey
  let load: () -> Void
  var body: some View {
    if state.isLoading {
      ProgressView().frame(maxWidth: .infinity)
    } else if state != .exhausted {
      VStack(spacing: ReadingStyle.componentSpacing) {
        if case .failed(let failure) = state {
          Text(TimelineFailureLabel.key(failure)).font(.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        // After a failure the same control says what it does now.
        if case .failed = state {
          Button("Retry", action: load).buttonStyle(.bordered).frame(maxWidth: .infinity)
        } else {
          Button(title, action: load).buttonStyle(.bordered).frame(maxWidth: .infinity)
        }
      }
    }
  }
}

enum TimelineFailureLabel {
  static func key(_ failure: TimelineFailure) -> LocalizedStringKey {
    switch failure {
    case .unavailable: "This content can't be read in this version of Roost."
    case .transport: "Unable to load updates. Please try again."
    case .localThrottle: "Roost paused requests on this device. Wait before trying again."
    case .rateLimited: "X has paused these requests. Try again later."
    case .accountAccess:
      "X could not confirm access for this account. Check the account to continue."
    case .offline: "You're offline. Roost will try again when the network is back."
    case .decoding: "This content could not be read."
    case .cancelled, .superseded: "Loading stopped."
    case .verification: "Verification was not completed. Try again to continue."
    }
  }
}

/// Keep the current row in place, and only announce a confirmed true-to-false change.
private struct BookmarkRemovalNotice: View {
  let post: PostRowModel
  let rowStateItem: TimelineRowStateKey.Item?
  @State private var localRemoved = false
  @Environment(\.postActions.interactions) private var interactions
  @Environment(\.postContext.rowState) private var rowState

  private var stateKey: TimelineRowStateKey? {
    rowStateItem.map { TimelineRowStateKey(item: $0, placement: .post(post.id)) }
  }

  private var removed: Bool {
    if let rowState, let stateKey {
      return rowState.isBookmarkRemoved(for: stateKey)
    }
    return localRemoved
  }

  private func setRemoved(_ value: Bool) {
    if let rowState, let stateKey {
      rowState.setBookmarkRemoved(value, for: stateKey)
    } else {
      localRemoved = value
    }
  }

  var body: some View {
    Group {
      if removed, post.viewer[.bookmarked] != true,
        interactions?.isPending(.bookmark, of: post) != true
      {
        Text("Bookmark removed. Refresh to update this list.")
          .font(ReadingStyle.metadata).foregroundStyle(.secondary)
          .accessibilityIdentifier("bookmark-removed-notice")
      }
    }.onChange(of: post.viewer[.bookmarked], initial: true) { old, current in
      if current == true {
        setRemoved(false)
      } else if old == true && current == false {
        setRemoved(true)
      }
    }
  }
}

/// Reads `postContext.replyOrderControl` only on the focal post row so non-focal reply rows
/// never invalidate when the detail page writes a new `AnyView`.
struct FocalReplyOrderControl: View {
  @Environment(\.postContext.replyOrderControl) private var replyOrderControl

  var body: some View {
    replyOrderControl
  }
}

private struct RowStage<Content: View>: View {
  @ViewBuilder let content: () -> Content
  var body: some View { content() }
}

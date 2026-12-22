#if canImport(UIKit)
  import RoostDomain
  import RoostIdentity
  import SwiftUI

  /// Home's timelines in the navigation bar, between the account picture and New post, where
  /// other pages have their title: one glass capsule holding the timelines' row and, fixed at
  /// its end, the timeline options. The system gives the bar's middle no glass of its own, so the
  /// capsule is drawn here and the titles inside it are plain, the chosen one tinted (no glass
  /// on glass).
  struct HomeFeedBar: View {
    let feeds: [FeedStrip<HomeFeed>.Item]
    @Binding var selection: HomeFeed
    let reselect: () -> Void
    let options: HomeTimelineOptions
    var body: some View {
      HStack(spacing: 0) {
        FeedStrip(
          items: feeds, selection: $selection, selectedAction: { _ in reselect() },
          placement: .navigationBar)
        HomeTimelineOptionsMenu(options: options)
      }
      .floatingGlass(in: Capsule())
    }
  }

  /// At accessibility sizes the bar keeps its title and the timelines move to a row fixed over
  /// the page (`pageStatusBars`): a menu naming the chosen timeline (or the one timeline, which
  /// scrolls to the top when tapped), then the timeline options.
  struct HomeAccessibleFeedRow: View {
    let feeds: [FeedStrip<HomeFeed>.Item]
    @Binding var selection: HomeFeed
    let reselect: () -> Void
    let options: HomeTimelineOptions
    var body: some View {
      HStack(spacing: 0) {
        if feeds.count == 1, let feed = feeds.first {
          Button(action: reselect) {
            feed.title.frame(
              maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading
            )
            .contentShape(Rectangle())
          }.accessibilityIdentifier(feed.identifier)
        } else {
          ReadingMenu {
            Picker("Home timeline", selection: $selection) {
              ForEach(feeds) { feed in feed.title.tag(feed.id) }
            }
          } label: {
            HStack {
              feeds.first { $0.id == selection }?.title
              Image(systemName: "chevron.down")
            }.frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
              .contentShape(Rectangle())
          }.accessibilityIdentifier("home-feed-accessible-menu")
        }
        HomeTimelineOptionsMenu(options: options)
      }
      .padding(.vertical, ReadingStyle.componentSpacing)
      .readingColumn()
    }
  }

  /// What the timeline options act on: the chosen timeline's query when its post types can be
  /// hidden, the page's own action (Hidden topics on For You) and Manage timelines.
  struct HomeTimelineOptions {
    let query: QueryIdentity?
    let account: AccountRef
    let action: TimelineTitleMenuAction?
    let manage: () -> Void
    /// Following's order while Following shows: the same choice as in Settings.
    var followingOrder: FollowingOrderChoice? = nil
    /// The chosen timeline's post types can be hidden (not while it loads, nor for a timeline
    /// with no such choice).
    var showsPostTypes: Bool { query.map { TimelineContentFilters.supports($0) } ?? false }

    struct FollowingOrderChoice {
      let order: FollowingTimelineOrder
      let enabled: Bool
      let choose: (FollowingTimelineOrder) -> Void
    }
  }

  /// The post types the chosen timeline hides, its own action (Hidden topics on For You, the
  /// order on Following), then Manage timelines. Other pages keep these in their title menu;
  /// Home's title is its timelines' row.
  struct HomeTimelineOptionsMenu: View {
    let options: HomeTimelineOptions
    var body: some View {
      ReadingMenu {
        if let query = options.query, options.showsPostTypes {
          TimelineTypeFilterMenuContent(query: query, account: options.account)
        }
        if let action = options.action {
          Button(action.title, systemImage: action.systemImage, action: action.perform)
        }
        if let following = options.followingOrder {
          Picker(
            selection: Binding(get: { following.order }, set: { following.choose($0) })
          ) {
            Text("Latest").tag(FollowingTimelineOrder.latest)
            Text("Popular (Following order)").tag(FollowingTimelineOrder.popular)
          } label: {
            Label("Following order", systemImage: "arrow.up.arrow.down")
          }
          .pickerStyle(.menu)
          .disabled(!following.enabled)
          .accessibilityIdentifier("home-following-order")
        }
        Divider()
        // Every item has a symbol, as the post types above do (one menu, one way).
        Button("Manage timelines…", systemImage: "rectangle.stack", action: options.manage)
          .accessibilityIdentifier("home-manage-timelines")
      } label: {
        Label("Timeline options", systemImage: "ellipsis").labelStyle(.iconOnly)
          .font(.subheadline.weight(.semibold))
          .minimumTapTarget()
      }
      // A secondary tool: the label colour, not the accent (D32).
      .buttonStyle(.plain).foregroundStyle(.primary).secondaryToolbarTool()
      .accessibilityIdentifier("home-timeline-options")
    }
  }
#endif

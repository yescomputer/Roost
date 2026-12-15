#if canImport(UIKit)
  import RoostApplication
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  struct CommunityTimelinePage: View {
    private enum Segment: String, Hashable, CaseIterable { case latest, top, media }
    private struct SectionsToken: Hashable {
      let selected: Segment
      let canWrite: Bool
    }
    private struct BorrowedHeaderToken: Hashable {
      let account: AccountRef
      let community: String
    }

    let account: AccountRef
    let community: String
    let reading: ReadingServices
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.timelinePageVisible) private var active
    @State private var showingMedia = false
    @State private var visited: Set<Segment> = []
    @State private var latestModel = TimelinePageModel()
    @State private var topModel = TimelinePageModel()
    @State private var mediaModel = TimelinePageModel()
    @State private var keyboardSelection = ReadingKeyboardSelection()

    private var preferencesReady: Bool {
      reading.preferences.account == account && reading.preferences.accountState != .loading
    }

    private var selectedSegment: Segment {
      if showingMedia { return .media }
      return reading.preferences.communitySort(for: account) == .top ? .top : .latest
    }

    private static let media = "media"

    var body: some View {
      Group {
        if preferencesReady {
          ZStack {
            ForEach(Segment.allCases.filter(visited.contains), id: \.self) { segment in
              segmentPage(segment)
                .ownsNavigationChrome(false)
                .environment(\.timelinePageVisible, active && selectedSegment == segment)
                .opacity(selectedSegment == segment ? 1 : 0)
                .allowsHitTesting(selectedSegment == segment)
                .accessibilityHidden(selectedSegment != segment)
            }
          }
          .stackedTimelineNavigation(query: query(for: selectedSegment), account: account)
          .environment(\.readingKeyboardSelection, keyboardSelection)
          .onChange(of: selectedSegment, initial: true) {
            visited.insert(selectedSegment)
            keyboardSelection.select(query(for: selectedSegment), owner: account)
          }
          .onChange(of: account) {
            visited = [selectedSegment]
            keyboardSelection.select(query(for: selectedSegment), owner: account)
          }
          .onChange(of: community) {
            visited = [selectedSegment]
            keyboardSelection.select(query(for: selectedSegment), owner: account)
          }
        } else {
          ProgressView("Loading preferences…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      // The header names the community; the bar says what kind of page this is, as a
      // profile's and a list's do, and switches to the community name once the header scrolls out.
      .entityNavigationTitle("Community")
      .onChange(of: reading.communityUpdates.version(community: community, owner: account)) {
        showingMedia = false
        reading.preferences.set(
          .communitySort, value: CommunityTimelineSort.latest.rawValue, owner: account)
      }
    }

    private func segmentPage(_ segment: Segment) -> TimelinePageView {
      let model: TimelinePageModel
      switch segment {
      case .latest: model = latestModel
      case .top: model = topModel
      case .media: model = mediaModel
      }
      let fallbackTitleModel = latestModel.facts.entityTitle != nil ? latestModel : topModel
      let canWrite = reading.preferences.canWrite(.communitySort, owner: account)
      return TimelinePageView(
        query: query(for: segment), account: account, reader: reading.reader,
        images: reading.images, environment: reading.network.environment, seen: reading.seen,
        model: model, showsLoadedSearch: false
      )
      .ownerHeader(id: BorrowedHeaderToken(account: account, community: community)) {
        CommunityBorrowedHeader(
          latestModel: latestModel, topModel: topModel, community: community, account: account)
      }
      .fallbackEntityTitle(from: fallbackTitleModel)
      .sectionControls(id: SectionsToken(selected: selectedSegment, canWrite: canWrite)) {
        sections
      }
      .profileMediaGrid(segment == .media && !dynamicType.isAccessibilitySize)
    }

    private func query(for segment: Segment) -> QueryIdentity {
      switch segment {
      case .latest:
        QueryIdentity(
          account: account.id, timeline: .community, owner: community,
          sort: CommunityTimelineSort.latest.rawValue)
      case .top:
        QueryIdentity(
          account: account.id, timeline: .community, owner: community,
          sort: CommunityTimelineSort.top.rawValue)
      case .media:
        QueryIdentity(account: account.id, timeline: .communityMedia, owner: community)
      }
    }

    private var sections: some View {
      Picker(
        "Sort",
        selection: Binding(
          get: {
            showingMedia ? Self.media : reading.preferences.communitySort(for: account).rawValue
          },
          set: { value in
            showingMedia = value == Self.media
            if value != Self.media {
              reading.preferences.set(.communitySort, value: value, owner: account)
            }
          })
      ) {
        Text("Latest").tag(CommunityTimelineSort.latest.rawValue)
        Text("Top").tag(CommunityTimelineSort.top.rawValue)
        Text("Media").tag(Self.media)
      }
      .categoryPickerStyle()
      .disabled(!reading.preferences.canWrite(.communitySort, owner: account))
      .accessibilityIdentifier("community-sections")
    }
  }

  /// Borrows the community header already loaded by Latest or Top so switching to an unloaded
  /// segment (Top or Media) keeps the header and section controls in place.
  private struct CommunityBorrowedHeader: View {
    let latestModel: TimelinePageModel
    let topModel: TimelinePageModel
    let community: String
    let account: AccountRef

    var body: some View {
      if let resolved = resolvedHeader {
        CommunityHeaderView(
          community: resolved.summary, owner: account, readStartedAt: resolved.readStartedAt)
      }
    }

    private var resolvedHeader:
      (summary: CommunitySummary, readStartedAt: ContinuousClock.Instant?)?
    {
      for candidate in [latestModel, topModel] {
        if let summary = candidate.rows.lazy.flatMap(\.children).compactMap({
          child -> CommunitySummary? in
          if case .community(let value) = child.content, value.id == community { return value }
          return nil
        }).first {
          return (summary, candidate.state?.lastRefresh?.startedAt)
        }
      }
      return nil
    }
  }
  /// Which timeline Home shows: the home timeline in one of its orders, or a pinned one.
  enum HomeFeed: Hashable {
    case home(HomeTimelineSort)
    case pinned(String)
  }
  /// The home timeline, or a pinned list or community chosen in the strip above it. Choosing an
  /// order saves it for the account; a pinned choice lasts while the scene and the pin do.
  struct HomeTimelinePage: View {
    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.timelineOverlayPresented) private var overlayPresented
    @State private var showingTopics = false
    @State private var topicNoticeDismissed = false
    /// A title's capsule: its line of text and 6 pt above and below.
    @ScaledMetric(relativeTo: .subheadline) private var titleLine: CGFloat = 18
    private var toolDiameter: CGFloat { titleLine + 12 }
    let account: AccountRef
    let reading: ReadingServices
    let pinned: [PinnedTimelineItem]
    let navigation: SceneNavigation
    let manage: () -> Void
    private var shownPin: PinnedTimelineItem? {
      pinned.first { $0.id == navigation.homePinned }
    }
    private var preferencesReady: Bool {
      reading.preferences.account == account && reading.preferences.accountState != .loading
    }
    var body: some View {
      feedWithStrip
        // Hidden Topics covers Home as any sheet does: reads stay active under it.
        .environment(\.timelineOverlayPresented, overlayPresented || showingTopics)
        .sheet(isPresented: $showingTopics) {
          NavigationStack {
            SnoozeTopicsView(
              owner: account, preferences: reading.preferences, model: reading.snoozeTopics
            )
            .toolbar {
              ToolbarItem(placement: .confirmationAction) {
                ModalDoneButton { showingTopics = false }.accessibilityIdentifier("snooze-done")
              }
            }
          }
          .id(account)
        }
    }
    /// The strip is a bar over the timeline: posts scroll under it behind a hard edge, so text
    /// never shows through its titles, and the reading anchor and bar hiding keep working on the
    /// same scroll view.
    private var feedWithStrip: some View {
      feed.safeAreaBar(edge: .top, spacing: 0) { strip }
        .topBarScrollEdge()
    }
    private var strip: some View {
      HStack(spacing: 0) {
        if dynamicType.isAccessibilitySize, feeds.count == 1, let feed = feeds.first {
          Button {
            navigation.reselect(.home)
          } label: {
            feed.title.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle()).padding(.horizontal, ReadingStyle.pageInset)
          }.accessibilityIdentifier(feed.identifier)
        } else if dynamicType.isAccessibilitySize {
          Menu {
            Picker("Home timeline", selection: selection) {
              ForEach(feeds) { feed in feed.title.tag(feed.id) }
            }
          } label: {
            HStack {
              feeds.first { $0.id == selection.wrappedValue }?.title
              Image(systemName: "chevron.down")
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle()).padding(.horizontal, ReadingStyle.pageInset)
          }.accessibilityIdentifier("home-feed-accessible-menu")
        } else {
          FeedStrip(
            items: feeds, selection: selection,
            selectedAction: { _ in navigation.reselect(.home) })
        }
        // The strip's one tool is a glass circle as tall as the titles' capsules, inside a 44 pt
        // target. Its edge sits on the page's margin, under the bar's compose button and over
        // the rows' menus; what a timeline hides lives in its title menu.
        Button(action: manage) {
          Label("Add timeline", systemImage: "plus").labelStyle(.iconOnly)
            .font(.subheadline.weight(.semibold))
            .frame(width: toolDiameter, height: toolDiameter)
            .floatingGlass(in: Circle(), interactive: true)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .accessibilityIdentifier("home-manage-timelines")
        .padding(.trailing, max(0, ReadingStyle.pageInset - max(0, 44 - toolDiameter) / 2))
      }
      // With the bars hidden while reading, the strip is the top edge: it takes the bar's
      // material and a separator so posts don't run into it. Observed in a dedicated leaf
      // modifier so toggling chrome never re-evaluates `HomeTimelinePage`, `FeedStrip`, or
      // `TimelinePageView`, and keeps the material mounted to avoid mid-scroll blur churn.
      .modifier(HomeStripChromeSurface(account: account))
    }
    @ViewBuilder private var feed: some View {
      if let shownPin {
        pinnedPage(shownPin)
      } else if let query = reading.preferences.homeQuery(for: account) {
        timeline(query)
      } else if let query = reading.preferences.homeFallbackQuery(for: account) {
        // Unreadable topic choices never block Home: it opens and a notice offers a retry.
        timeline(query).safeAreaInset(edge: .bottom, spacing: 0) { topicNotice }
      } else {
        loadingPreferences
      }
    }
    @ViewBuilder private var topicNotice: some View {
      if !topicNoticeDismissed {
        FeedbackBanner(
          message: String(
            localized: "Saved topic choices could not be read, so hidden topics may show."),
          action: .init(title: "Retry", perform: { reading.preferences.retryAccount() }),
          tone: .unknown, dismiss: { topicNoticeDismissed = true }
        )
        .accessibilityIdentifier("home-topic-choices-unavailable")
      }
    }
    private var feeds: [FeedStrip<HomeFeed>.Item] {
      let orders = reading.preferences.canWrite(.homeSort, owner: account)
      let home: [FeedStrip<HomeFeed>.Item] = [
        .init(
          id: .home(.ranked), title: Text("For You"), identifier: "home-feed-ranked",
          enabled: orders),
        .init(
          id: .home(.latest), title: Text("Following"), identifier: "home-feed-latest",
          enabled: orders),
      ]
      return home.filter {
        !reading.preferences.hidesForYou(for: account) || $0.id != .home(.ranked)
      }
        + pinned.map {
          .init(id: .pinned($0.id), title: Text(verbatim: $0.title), identifier: "home-feed-pinned")
        }
    }
    private var selection: Binding<HomeFeed> {
      Binding(
        get: {
          shownPin.map { .pinned($0.id) } ?? .home(reading.preferences.homeSort(for: account))
        },
        set: { feed in
          switch feed {
          case .home(let sort):
            navigation.showPinned(nil)
            if reading.preferences.homeSort(for: account) != sort {
              reading.preferences.set(.homeSort, value: sort.rawValue, owner: account)
            }
          case .pinned(let id): navigation.showPinned(id)
          }
        })
    }
    /// A pinned timeline reads through the same query as its own page, so both share one snapshot.
    @ViewBuilder private func pinnedPage(_ item: PinnedTimelineItem) -> some View {
      switch item.route {
      case .list(let id):
        timeline(QueryIdentity(account: account.id, timeline: .list, owner: id, sort: "latest"))
      case .community(let id):
        if preferencesReady {
          timeline(
            QueryIdentity(
              account: account.id, timeline: .community, owner: id,
              sort: reading.preferences.communitySort(for: account).rawValue))
        } else {
          loadingPreferences
        }
      case .topic(let id):
        timeline(QueryIdentity(account: account.id, timeline: .topic, owner: id))
      case .customTimeline(let id):
        timeline(QueryIdentity(account: account.id, timeline: .custom, owner: id.uuidString))
      default: EmptyView()
      }
    }
    private func timeline(_ query: QueryIdentity) -> some View {
      let page = TimelinePageView(
        query: query, account: account, reader: reading.reader, images: reading.images,
        environment: reading.network.environment, seen: reading.seen
      )
      // Home's feed strip is a SwiftUI `safeAreaBar`, which does not inset a hosted UIKit
      // collection view; keep all feeds displayed inside Home on the legacy scroll container
      // until the Home strip container is migrated together in the final wave.
      .useLegacyScrollContainer(true)
      // Topics are hidden for For You only, so its title menu is where they are chosen.
      guard selection.wrappedValue == .home(.ranked) else { return page }
      return page.titleMenuAction(
        TimelineTitleMenuAction(
          id: "hidden-topics", title: "Hidden topics", systemImage: "tag.slash"
        ) { showingTopics = true })
    }
    private var loadingPreferences: some View {
      ProgressView("Loading preferences…").frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// Isolates the Home strip's `.bar` backdrop and bottom hairline from `HomeTimelinePage.body`.
  private struct HomeStripChromeSurface: ViewModifier {
    let account: AccountRef
    @Environment(\.readingServices.readingChromeCoordinator) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var barsHidden: Bool { chrome?.hides(owner: account, tab: .home, depth: 0) == true }
    func body(content: Content) -> some View {
      content
        .background {
          Rectangle().fill(.bar).ignoresSafeArea(edges: .top)
            .opacity(barsHidden ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) {
          Divider()
            .opacity(barsHidden ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: barsHidden)
    }
  }
#endif

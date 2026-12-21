#if canImport(UIKit)
  import RoostApplication
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostMedia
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
          PageState(loading: Text("Loading preferences…"))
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
          latestModel: latestModel, topModel: topModel, community: community, account: account,
          images: reading.images, environment: reading.network.environment)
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
    let images: any ImageLoading
    let environment: MediaEnvironment

    var body: some View {
      if let resolved = resolvedHeader {
        CommunityHeaderView(
          community: resolved.summary, owner: account, readStartedAt: resolved.readStartedAt,
          images: images, environment: environment)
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
  /// The home timeline, or a pinned list or community chosen in the navigation bar. Choosing an
  /// order saves it for the account; a pinned choice lasts while the scene and the pin do.
  struct HomeTimelinePage: View {
    private struct RetentionSyncKey: Equatable {
      let account: AccountRef
      let selected: HomeFeed?
      let pinIDs: [String]
      let hidesForYou: Bool
      let followingOrder: FollowingTimelineOrder
    }

    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.timelineOverlayPresented) private var overlayPresented
    @Environment(\.timelinePageVisible) private var active
    @Environment(\.socialActions.listManagement) private var listManagement
    @State private var showingTopics = false
    @State private var retention: HomeSegmentRetentionPolicy
    @State private var activeList = HomeActiveListBridge()
    @State private var keyboardSelection = ReadingKeyboardSelection()
    let account: AccountRef
    let reader: TimelineReader
    let images: any ImageLoading
    let mediaEnvironment: MediaEnvironment
    let seen: (any SeenStoring)?
    let preferences: PreferencesModel
    let snoozeTopics: SnoozeTopicsModel?
    let pinned: [PinnedTimelineItem]
    let navigation: SceneNavigation
    let manage: () -> Void

    init(
      account: AccountRef,
      reading: ReadingServices,
      pinned: [PinnedTimelineItem],
      navigation: SceneNavigation,
      retentionLimit: Int = HomeSegmentRetentionPolicy.defaultLimit,
      manage: @escaping () -> Void
    ) {
      self.init(
        account: account,
        reader: reading.reader,
        images: reading.images,
        mediaEnvironment: reading.network.environment,
        seen: reading.seen,
        preferences: reading.preferences,
        snoozeTopics: reading.snoozeTopics,
        pinned: pinned,
        navigation: navigation,
        retentionLimit: retentionLimit,
        manage: manage)
    }

    init(
      account: AccountRef,
      reader: TimelineReader,
      images: any ImageLoading,
      mediaEnvironment: MediaEnvironment,
      seen: (any SeenStoring)? = nil,
      preferences: PreferencesModel,
      snoozeTopics: SnoozeTopicsModel? = nil,
      pinned: [PinnedTimelineItem],
      navigation: SceneNavigation,
      retentionLimit: Int = HomeSegmentRetentionPolicy.defaultLimit,
      manage: @escaping () -> Void
    ) {
      self.account = account
      self.reader = reader
      self.images = images
      self.mediaEnvironment = mediaEnvironment
      self.seen = seen
      self.preferences = preferences
      self.snoozeTopics = snoozeTopics
      self.pinned = pinned
      self.navigation = navigation
      self.manage = manage
      _retention = State(initialValue: HomeSegmentRetentionPolicy(limit: retentionLimit))
    }

    private var shownPin: PinnedTimelineItem? {
      pinned.first { $0.id == navigation.homePinned }
    }
    private var preferencesReady: Bool {
      preferences.account == account && preferences.accountState != .loading
    }
    private var hidesForYou: Bool {
      preferences.hidesForYou(for: account)
    }
    private var availablePinIDs: Set<String> {
      Set(pinned.map(\.id))
    }
    private var followingOrder: FollowingTimelineOrder {
      preferences.followingOrder(for: account)
    }
    private var selectedFeed: HomeFeed {
      shownPin.map { .pinned($0.id) }
        ?? .home(preferences.homeSort(for: account), following: followingOrder)
    }
    private var activeResolution: HomeSegmentQueryResolution {
      resolveQuery(for: selectedFeed)
    }
    private var activeNavigationQuery: QueryIdentity? {
      guard let query = activeResolution.query else { return nil }
      if query.timeline == .list,
        let owner = query.owner,
        listManagement?.deleted.contains(owner) == true
      {
        return nil
      }
      return query
    }
    private var hiddenTopicsMenuAction: TimelineTitleMenuAction? {
      guard selectedFeed == .home(.ranked) else { return nil }
      return TimelineTitleMenuAction(
        id: "hidden-topics", title: "Hidden topics", systemImage: "tag.slash"
      ) { showingTopics = true }
    }
    private var retentionSyncKey: RetentionSyncKey {
      RetentionSyncKey(
        account: account,
        selected: activeResolution.query != nil ? selectedFeed : nil,
        pinIDs: pinned.map(\.id),
        hidesForYou: hidesForYou,
        followingOrder: followingOrder)
    }

    var body: some View {
      feedWithTimelines
        // The post types and Hidden topics are in the timeline options, not a title menu.
        .stackedTimelineNavigation(query: nil, account: account)
        .environment(\.readingKeyboardSelection, keyboardSelection)
        .onChange(of: retentionSyncKey, initial: true) { old, new in
          if old.account == new.account, let previous = old.selected, previous != new.selected {
            retention.recordAnchor(
              activeList.currentActiveAnchor(), for: previous, account: old.account)
          }
          _ = retention.synchronize(
            account: new.account,
            selected: new.selected,
            availablePinIDs: Set(new.pinIDs),
            hidesForYou: new.hidesForYou,
            followingOrder: new.followingOrder)
          if let query = activeResolution.query {
            keyboardSelection.select(query, owner: account)
          }
        }
        .onChange(of: activeResolution.query) {
          if let query = activeResolution.query {
            keyboardSelection.select(query, owner: account)
          }
        }
        // Hidden Topics covers Home as any sheet does: reads stay active under it.
        .environment(\.timelineOverlayPresented, overlayPresented || showingTopics)
        .sheet(isPresented: $showingTopics) {
          if let snoozeTopics {
            NavigationStack {
              SnoozeTopicsView(
                owner: account, preferences: preferences, model: snoozeTopics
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
    }

    /// Home's timelines take the navigation bar's middle, where other pages have their title;
    /// the lists start under the bar like any page's. At accessibility sizes the bar keeps its
    /// title and the timelines are a row fixed over the page. Both are always applied, so a
    /// change of text size keeps the timelines' lists.
    private var feedWithTimelines: some View {
      let options = HomeTimelineOptions(
        query: activeNavigationQuery, account: account, action: hiddenTopicsMenuAction,
        manage: manage, followingOrder: followingOrderChoice)
      let reselect = { navigation.reselect(.home) }
      let accessible = dynamicType.isAccessibilitySize
      return
        feedWithNotice
        .pageStatusBars(edge: .top) {
          if accessible {
            HomeAccessibleFeedRow(
              feeds: feeds, selection: selection, reselect: reselect, options: options)
          }
        }
        .toolbar {
          if !accessible {
            ToolbarItem(placement: .principal) {
              HomeFeedBar(
                feeds: feeds, selection: selection, reselect: reselect, options: options)
            }
            // The row draws its own capsule, so the bar adds no glass behind it (the iOS 27
            // Simulator gives the bar's middle none; hidden here so no version groups it).
            .sharedBackgroundVisibility(.hidden)
          }
        }
    }

    private var feedWithNotice: some View {
      feed
        // The scene's one bottom notice host shows the topic fallback notice, after any
        // newer notice, so two banners never stack.
        .preference(
          key: HomeTopicFallbackNoticeKey.self, value: activeResolution.usesTopicFallback)
    }

    private var feed: some View {
      let activeFeed: HomeFeed? = activeResolution.query != nil ? selectedFeed : nil
      let instances = retention.stableOrderedInstances(
        for: account,
        including: activeFeed,
        availablePinIDs: availablePinIDs,
        hidesForYou: hidesForYou,
        followingOrder: followingOrder)
      let resolved: [(instance: HomeSegmentInstanceID, query: QueryIdentity)] = instances.compactMap
      { instance in
        guard let query = resolveQuery(for: instance.feed).query else { return nil }
        return (instance, query)
      }
      return ZStack {
        ForEach(resolved, id: \.instance) { entry in
          let isSelected = entry.instance.feed == selectedFeed
          TimelinePageView(
            query: entry.query, account: account, reader: reader, images: images,
            environment: mediaEnvironment, seen: seen
          )
          .ownsNavigationChrome(false)
          // With the timelines in its place, the bar shows no title or subtitle.
          .navigationTitleShown(dynamicType.isAccessibilitySize)
          .initialViewportFallback(
            retention.savedAnchor(for: entry.instance.feed, account: account)
          )
          // Choosing Popular reads it afresh from the top; Latest keeps its own position.
          .readsOnOpen(retention.readsOnOpen(entry.instance.feed, account: account))
          .homeActiveListBridge(activeList)
          .environment(\.timelinePageVisible, active && isSelected)
          .keptPage(selected: isSelected)
        }
        if activeResolution.query == nil {
          loadingPreferences
        }
      }
    }

    private func resolveQuery(for feed: HomeFeed) -> HomeSegmentQueryResolution {
      HomeSegmentQueryResolution.resolve(
        feed: feed,
        account: account,
        pinned: pinned,
        preferencesReady: preferencesReady,
        communitySort: preferences.communitySort(for: account),
        homeQuery: { preferences.homeQuery(for: account, sort: $0, order: $1) },
        homeFallbackQuery: { preferences.homeFallbackQuery(for: account, sort: $0, order: $1) })
    }

    private var feeds: [FeedStrip<HomeFeed>.Item] {
      Self.feedItems(
        pinned: pinned, hidesForYou: hidesForYou,
        choosesOrder: preferences.canWrite(.homeSort, owner: account), following: followingOrder)
    }

    /// The Following order, offered in the timeline options while Following shows.
    private var followingOrderChoice: HomeTimelineOptions.FollowingOrderChoice? {
      guard selectedFeed == .home(.latest) || selectedFeed == .followingPopular else { return nil }
      return HomeTimelineOptions.FollowingOrderChoice(
        order: followingOrder,
        enabled: preferences.canWrite(.followingOrder, owner: account)
      ) { [preferences, account] order in
        guard preferences.followingOrder(for: account) != order else { return }
        preferences.set(.followingOrder, value: order.rawValue, owner: account)
      }
    }

    /// For You and Following (unless For You is hidden), then the pinned timelines. The bar
    /// shows the two built-in ones by shorter names; menus, settings and VoiceOver keep the full
    /// ones.
    static func feedItems(
      pinned: [PinnedTimelineItem], hidesForYou: Bool, choosesOrder: Bool,
      following: FollowingTimelineOrder = .latest
    ) -> [FeedStrip<HomeFeed>.Item] {
      let home: [FeedStrip<HomeFeed>.Item] = [
        .init(
          id: .home(.ranked), title: Text("For You"), identifier: "home-feed-ranked",
          enabled: choosesOrder, barTitle: Text("For You (Home bar)")),
        .init(
          id: .home(.latest, following: following), title: Text("Following"),
          identifier: "home-feed-latest",
          enabled: choosesOrder, barTitle: Text("Following (Home bar)")),
      ]
      return home.filter { !hidesForYou || $0.id != .home(.ranked) }
        + pinned.map {
          .init(id: .pinned($0.id), title: Text(verbatim: $0.title), identifier: "home-feed-pinned")
        }
    }

    private var selection: Binding<HomeFeed> {
      Binding(
        get: { selectedFeed },
        set: { feed in
          let previous = selectedFeed
          if previous != feed {
            retention.recordAnchor(
              activeList.currentActiveAnchor(), for: previous, account: account)
          }
          switch feed {
          case .home, .followingPopular:
            let sort: HomeTimelineSort = if case .home(let sort) = feed { sort } else { .latest }
            navigation.showPinned(nil)
            if preferences.homeSort(for: account) != sort {
              preferences.set(.homeSort, value: sort.rawValue, owner: account)
            }
          case .pinned(let id):
            navigation.showPinned(id)
          }
        })
    }

    private var loadingPreferences: some View {
      PageState(loading: Text("Loading preferences…"))
    }
  }

  /// Whether Home shows For You without the saved topic choices, which the scene's notice host
  /// reports at the lowest priority.
  struct HomeTopicFallbackNoticeKey: SwiftUI.PreferenceKey {
    nonisolated static let defaultValue = false
    nonisolated static func reduce(value: inout Bool, nextValue: () -> Bool) {
      value = value || nextValue()
    }
  }

  /// Home's For You is shown without the saved topic choices, so hidden topics may appear.
  struct HomeTopicFallbackNotice: View {
    let retry: () -> Void
    let dismiss: () -> Void
    var body: some View {
      FeedbackBanner(
        message: String(
          localized: "Saved topic choices could not be read, so hidden topics may show."),
        action: .init(title: "Retry", perform: retry),
        tone: .unknown, dismiss: dismiss
      )
      .accessibilityIdentifier("home-topic-choices-unavailable")
    }
  }
#endif

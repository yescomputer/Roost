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
  /// The home timeline, or a pinned list or community chosen in the strip above it. Choosing an
  /// order saves it for the account; a pinned choice lasts while the scene and the pin do.
  struct HomeTimelinePage: View {
    private struct RetentionSyncKey: Equatable {
      let account: AccountRef
      let selected: HomeFeed?
      let pinIDs: [String]
      let hidesForYou: Bool
    }

    @Environment(\.dynamicTypeSize) private var dynamicType
    @Environment(\.timelineOverlayPresented) private var overlayPresented
    @Environment(\.timelinePageVisible) private var active
    @Environment(\.socialActions.listManagement) private var listManagement
    @State private var showingTopics = false
    @State private var topicNoticeDismissed = false
    @State private var stripHeight: CGFloat = 0
    @State private var topicNoticeHeight: CGFloat = 0
    @State private var retention: HomeSegmentRetentionPolicy
    @State private var stripBridge = HomeStripBridge()
    @State private var keyboardSelection = ReadingKeyboardSelection()
    /// A title's capsule: its line of text and 6 pt above and below.
    @ScaledMetric(relativeTo: .subheadline) private var titleLine: CGFloat = 18
    private var toolDiameter: CGFloat { titleLine + 12 }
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
    private var selectedFeed: HomeFeed {
      shownPin.map { .pinned($0.id) } ?? .home(preferences.homeSort(for: account))
    }
    private var activeResolution: HomeSegmentQueryResolution {
      resolveQuery(for: selectedFeed)
    }
    private var showsTopicFallbackNotice: Bool {
      activeResolution.usesTopicFallback && !topicNoticeDismissed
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
        hidesForYou: hidesForYou)
    }

    var body: some View {
      feedWithStrip
        .stackedTimelineNavigation(
          query: activeNavigationQuery,
          account: account,
          titleMenuAction: hiddenTopicsMenuAction
        )
        .environment(\.readingKeyboardSelection, keyboardSelection)
        .onChange(of: retentionSyncKey, initial: true) { old, new in
          if old.account == new.account, let previous = old.selected, previous != new.selected {
            retention.recordAnchor(
              stripBridge.currentActiveAnchor(), for: previous, account: old.account)
          }
          let result = retention.synchronize(
            account: new.account,
            selected: new.selected,
            availablePinIDs: Set(new.pinIDs),
            hidesForYou: new.hidesForYou)
          if result.accountChanged {
            topicNoticeDismissed = false
            topicNoticeHeight = 0
          }
          if let query = activeResolution.query {
            keyboardSelection.select(query, owner: account)
          }
        }
        .onChange(of: activeResolution.query) {
          if let query = activeResolution.query {
            keyboardSelection.select(query, owner: account)
          }
        }
        .onChange(of: showsTopicFallbackNotice) {
          if !showsTopicFallbackNotice, topicNoticeHeight != 0 {
            topicNoticeHeight = 0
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

    /// The strip floats over the timeline inside a UIKit container carrying
    /// `UIScrollEdgeElementContainerInteraction` for the active list's hard top edge, while its
    /// measured height is forwarded into the active controller's additional safe area.
    private var feedWithStrip: some View {
      feed
        .safeAreaInset(edge: .top, spacing: 0) {
          HomeStripHostRepresentable(bridge: stripBridge, content: strip)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
              let next = HomeScrollControllerMetrics.sanitizedInsetHeight(height)
              if abs(stripHeight - next) > 0.5 {
                stripHeight = next
              }
              stripBridge.updateStripHeight(next)
            }
            // With the bars hidden while reading, the strip is the top edge: it takes the bar's
            // material and a separator so posts don't run into it. Observed in a dedicated leaf
            // modifier so toggling chrome never re-evaluates `HomeTimelinePage`, `FeedStrip`, or
            // `TimelinePageView`, and keeps the material mounted to avoid mid-scroll blur churn.
            .modifier(HomeStripChromeSurface(account: account))
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          if showsTopicFallbackNotice {
            topicNotice
              .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                let next = HomeScrollControllerMetrics.sanitizedInsetHeight(height)
                if abs(topicNoticeHeight - next) > 0.5 {
                  topicNoticeHeight = next
                }
              }
          }
        }
    }

    private var strip: some View {
      HStack(spacing: 0) {
        if dynamicType.isAccessibilitySize, feeds.count == 1, let feed = feeds.first {
          Button {
            navigation.reselect(.home)
          } label: {
            feed.title.frame(
              maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading
            )
            .contentShape(Rectangle())
            .padding(.horizontal, ReadingStyle.pageInset)
            .padding(.vertical, 6)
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
            }.frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
              .contentShape(Rectangle())
              .padding(.horizontal, ReadingStyle.pageInset)
              .padding(.vertical, 6)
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
            .minimumTapTarget()
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .accessibilityIdentifier("home-manage-timelines")
        .padding(.trailing, max(0, ReadingStyle.pageInset - max(0, 44 - toolDiameter) / 2))
      }
    }

    private var feed: some View {
      let activeFeed: HomeFeed? = activeResolution.query != nil ? selectedFeed : nil
      let instances = retention.stableOrderedInstances(
        for: account,
        including: activeFeed,
        availablePinIDs: availablePinIDs,
        hidesForYou: hidesForYou)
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
          .extraSafeAreaInsets(
            top: stripHeight,
            bottom: isSelected && showsTopicFallbackNotice ? topicNoticeHeight : 0
          )
          .hardTopScrollEdge(true)
          .initialViewportFallback(
            retention.savedAnchor(for: entry.instance.feed, account: account)
          )
          .homeStripBridge(stripBridge)
          .environment(\.timelinePageVisible, active && isSelected)
          .opacity(isSelected ? 1 : 0)
          .allowsHitTesting(isSelected)
          .accessibilityHidden(!isSelected)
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
        homeQuery: { preferences.homeQuery(for: account, sort: $0) },
        homeFallbackQuery: { preferences.homeFallbackQuery(for: account, sort: $0) })
    }

    private var topicNotice: some View {
      FeedbackBanner(
        message: String(
          localized: "Saved topic choices could not be read, so hidden topics may show."),
        action: .init(title: "Retry", perform: { preferences.retryAccount() }),
        tone: .unknown, dismiss: { topicNoticeDismissed = true }
      )
      .accessibilityIdentifier("home-topic-choices-unavailable")
    }

    private var feeds: [FeedStrip<HomeFeed>.Item] {
      let orders = preferences.canWrite(.homeSort, owner: account)
      let home: [FeedStrip<HomeFeed>.Item] = [
        .init(
          id: .home(.ranked), title: Text("For You"), identifier: "home-feed-ranked",
          enabled: orders),
        .init(
          id: .home(.latest), title: Text("Following"), identifier: "home-feed-latest",
          enabled: orders),
      ]
      return home.filter {
        !hidesForYou || $0.id != .home(.ranked)
      }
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
              stripBridge.currentActiveAnchor(), for: previous, account: account)
          }
          switch feed {
          case .home(let sort):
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
          Rectangle().fill(.bar).ignoresSafeArea(edges: [.top, .horizontal])
            .opacity(barsHidden ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay(alignment: .bottom) {
          Divider().ignoresSafeArea(edges: .horizontal)
            .opacity(barsHidden ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .animation(reduceMotion ? nil : ReadingStyle.fade, value: barsHidden)
    }
  }
#endif

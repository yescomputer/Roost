import Foundation
public import RoostApplication
public import RoostDomain
public import RoostIdentity
public import RoostMedia
public import SwiftUI

nonisolated struct MediaDeepLinkSelection: Equatable, Sendable {
  let post: PostIdentity
  let media: Media
  let collection: [Media]
  var appearance: PostAppearance? = nil
  var playbackPlacement: MediaPlaybackPlacement? = nil
  /// The post's checked access, which opens the gallery without waiting for the validator.
  var access: MediaAccess? = nil
}

public struct TimelinePageView: View {
  struct Input: Hashable {
    let query: QueryIdentity
    let account: AccountRef
    let reader: ObjectIdentifier
    let filtersSettled: Bool
    let initialMedia: MediaRoute?
  }
  /// Stable fallback when a row has not yet been assigned a projection version, preventing
  /// fresh `UUID()` allocations from defeating `TimelineRowView.==` or diffable signature equality.
  nonisolated static let missingRowVersion = UUID(
    uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
  nonisolated static func namesEntity(_ query: QueryIdentity) -> Bool {
    [.user, .userName, .userPosts, .list, .community, .communityMedia].contains(query.timeline)
  }
  let query: QueryIdentity
  let account: AccountRef
  let reader: TimelineReader
  let images: any ImageLoading
  let environment: MediaEnvironment
  let initialMedia: MediaRoute?
  let seen: (any SeenStoring)?
  /// Controls for the page's sections, hosted as a single sticky supplementary view after the
  /// owner header (or at the top without one).
  var sectionControlsContent: AnyView?
  /// Optional equatable key for `sectionControlsContent`; when `nil`, updates reconfigure it.
  var sectionControlsToken: AnyHashable?
  /// The owner's header for a page whose rows do not carry it, such as a community's media.
  var ownerHeaderContent: AnyView?
  /// Optional equatable key for `ownerHeaderContent`; when `nil`, updates reconfigure the header.
  var ownerHeaderToken: AnyHashable?
  /// Optional sibling page model (e.g. a profile's Posts model) providing the entity title when
  /// a secondary section displays a borrowed header.
  var fallbackEntityTitleModel: TimelinePageModel?
  /// Whether the navigation bar shows the page's title, and with it the "Showing cached
  /// content" subtitle; Home's bar shows its timelines instead, so that notice takes the top bar.
  var navigationTitleShown = true
  /// Optional fallback anchor restored on first display when an evicted segment reopens.
  var initialFallbackAnchor: ViewportAnchor?
  /// The page was opened by choosing it and reads once at opening, however fresh its cache.
  var readsOnOpen = false
  #if canImport(UIKit)
    /// Tells Home which of its kept timelines is showing, for the reading position it keeps.
    var homeActiveListBridge: HomeActiveListBridge?
  #endif
  /// The page's own action, after the post types in its title menu.
  var titleMenuActionItem: TimelineTitleMenuAction?
  var showsLoadedSearch = true
  var loadedContentOnly = false
  var ownsNavigationChrome = true
  #if DEBUG
    @Environment(\.readingDiagnostics.debugProbeSink) var debugProbeSink

    func recordTimelineStackDepth(_ label: String) {
      debugProbeSink.recordViewStackDepth(label)
    }
  #else
    func recordTimelineStackDepth(_ label: String) {}
  #endif
  var mediaGrid = false
  var profilePostSort = ProfileTimelineSort.latest
  var createList: (() -> Void)?
  var listCreationDisabled = false
  @Environment(\.readingAccount.followingCount) var followingCount
  @Environment(\.readingAccount.sessionRecovery) var sessionRecovery
  @Environment(\.readingServices) var readingServices
  @Environment(\.postActions) var postActions
  @Environment(\.socialActions) var socialActions
  @FocusState var localSearchFocused: Bool
  @State var homeReselection = HomeReselectionState()
  @Environment(\.accessibilityReduceMotion) var reduceMotion
  @Environment(\.scenePhase) var scenePhase
  @Environment(\.timelinePageVisible) var pageVisible
  @Environment(\.timelineExposureEnabled) var exposureEnabled
  @Environment(\.openRoute) var openRoute
  @Environment(\.readingKeyboardSelection) var keyboardSelection
  @Environment(\.readingKeyboardTab) var keyboardTab
  @Environment(\.readingKeyboardDepth) var keyboardDepth
  @Environment(\.readingTopRequest) var topRequest
  @Environment(\.timelineFilters) var filters
  @Environment(\.networkPath.isSatisfied) var networkSatisfied
  @Environment(\.dynamicTypeSize) var dynamicType
  @Environment(\.readingDisplay.density) var density
  @Environment(\.readingDisplay.typography) var typography
  @Environment(\.readingDisplay.lineHeight) var readingLineHeight
  @State var retainedPreheatedPost: (post: PostRowModel, revision: UInt64)?
  /// Measured height of the SwiftUI bottom new-posts bar inset forwarded to the collection controller.
  @State var bottomNewPostsBarHeight: CGFloat = 0
  @State var scrollRequest: TimelineListScrollRequest?
  @State var managementPageRevision = PostManagementPageRevision()
  /// Posts collapsed by a warning rule that the person chose to show on this page.
  @State var revealed: Set<String> = []
  /// Shown copies of the page body. Switching a search between post and people results swaps
  /// the body's branch, and the new copy can appear before the old one disappears; a single
  /// flag set false by the old copy left the shown page inactive, loading forever.
  @State var appearances = 0
  var onScreen: Bool { appearances > 0 }
  @State var mediaItem: GalleryItem?
  var readingPreferences: PreferencesModel? { readingServices.preferences }
  var keyboard: ReadingKeyboardCoordinator? { readingServices.readingKeyboard }
  var notificationAttention: NotificationAttention? { readingServices.notificationAttention }
  var notificationPreferences: PreferencesModel? { readingServices.preferences }
  var listFollows: ListFollowModel? { socialActions.listFollows }
  var listManagement: ListManagementModel? { socialActions.listManagement }
  var communityPostUpdates: CommunityPostUpdates? { readingServices.communityPostUpdates }
  var postManagementUpdates: PostManagementUpdates? { postActions.managementUpdates }
  var memberships: CommunityMembershipModel? { socialActions.memberships }
  var sensitiveSettings: SensitiveMediaSettingsModel? { readingServices.sensitiveMediaSettings }
  var feedback: TimelineFeedbackModel? { postActions.timelineFeedback }
  var postDetailPreheat: PostDetailPreheatCoordinator? { readingServices.postDetailPreheat }
  var articlePositions: ArticleReadingPositionStore? { readingServices.articlePositions }
  @State var mediaRenderingID: UUID?
  @State var handledMedia = false
  @State var mediaInput: Input?
  private let externalModel: TimelinePageModel?
  @State private var ownedModelBox = OwnedTimelinePageModel()
  var model: TimelinePageModel { externalModel ?? ownedModelBox.model }
  @State private var measurementsStorage = TimelineScrollMeasurements()
  var measurements: TimelineScrollMeasurements { measurementsStorage }
  @State private var scopesStorage = TimelinePageScopes()
  var zoomScope: ReadingZoomScope { scopesStorage.zoom(for: account) }
  var localResultZoomScope: ReadingZoomScope { scopesStorage.localZoom(for: account) }
  var playbackResumeScope: MediaPlaybackResumeScope { scopesStorage.playback(for: account) }
  var localPlaybackResumeScope: MediaPlaybackResumeScope {
    scopesStorage.localPlayback(for: account)
  }
  func invalidatePagePlaybackScopes() { scopesStorage.invalidatePlayback() }
  func resetPageScopes() { scopesStorage.reset(for: account) }
  public init(
    query: QueryIdentity, account: AccountRef, reader: TimelineReader, images: any ImageLoading,
    environment: MediaEnvironment, initialMedia: MediaRoute? = nil, seen: (any SeenStoring)? = nil,
    model: TimelinePageModel? = nil,
    showsLoadedSearch: Bool = true
  ) {
    self.externalModel = model
    self.showsLoadedSearch = showsLoadedSearch
    self.query = query
    self.account = account
    self.reader = reader
    self.images = images
    self.environment = environment
    self.initialMedia = initialMedia
    self.seen = seen
  }
  func sectionControls<Controls: View>(@ViewBuilder _ content: () -> Controls) -> Self {
    var page = self
    page.sectionControlsContent = AnyView(content())
    page.sectionControlsToken = nil
    return page
  }
  func sectionControls<ID: Hashable, Controls: View>(
    id: ID, @ViewBuilder _ content: () -> Controls
  ) -> Self {
    var page = self
    page.sectionControlsContent = AnyView(content())
    page.sectionControlsToken = AnyHashable(id)
    return page
  }
  func ownerHeader<Header: View>(@ViewBuilder _ content: () -> Header) -> Self {
    var page = self
    page.ownerHeaderContent = AnyView(content())
    page.ownerHeaderToken = nil
    return page
  }
  func ownerHeader<ID: Hashable, Header: View>(id: ID, @ViewBuilder _ content: () -> Header)
    -> Self
  {
    var page = self
    page.ownerHeaderContent = AnyView(content())
    page.ownerHeaderToken = AnyHashable(id)
    return page
  }
  func fallbackEntityTitle(from model: TimelinePageModel) -> Self {
    var page = self
    page.fallbackEntityTitleModel = model
    return page
  }
  func navigationTitleShown(_ shown: Bool) -> Self {
    var page = self
    page.navigationTitleShown = shown
    return page
  }
  func initialViewportFallback(_ anchor: ViewportAnchor?) -> Self {
    var page = self
    page.initialFallbackAnchor = anchor
    return page
  }
  func readsOnOpen(_ reads: Bool) -> Self {
    var page = self
    page.readsOnOpen = reads
    return page
  }
  #if canImport(UIKit)
    func homeActiveListBridge(_ bridge: HomeActiveListBridge?) -> Self {
      var page = self
      page.homeActiveListBridge = bridge
      return page
    }
  #endif
  func titleMenuAction(_ action: TimelineTitleMenuAction) -> Self {
    var page = self
    page.titleMenuActionItem = action
    return page
  }
  func profileMediaGrid(_ enabled: Bool) -> Self {
    var page = self
    page.mediaGrid = enabled
    return page
  }
  func profilePostSort(_ sort: ProfileTimelineSort) -> Self {
    var page = self
    page.profilePostSort = sort
    return page
  }
  func listCreationAction(disabled: Bool, _ action: (() -> Void)?) -> Self {
    var page = self
    page.createList = action
    page.listCreationDisabled = disabled
    return page
  }
  func useLoadedContentOnly(_ enabled: Bool) -> Self {
    var page = self
    page.loadedContentOnly = enabled
    return page
  }
  /// Disables direct navigation subtitle and title-menu modifiers when multiple pages share
  /// one navigation bar inside a host ZStack; the host renders them for the active page.
  func ownsNavigationChrome(_ enabled: Bool) -> Self {
    var page = self
    page.ownsNavigationChrome = enabled
    return page
  }
  func readingPolicyLifecycle<Content: View>(_ content: Content) -> some View {
    let renderingID = model.renderingID
    return
      content
      .modifier(
        ReadingChromeVisibility(
          page: zoomScope.id, owner: account, surface: measurements.surface,
          supportsChrome: ReadingChromeState.supports(query),
          active: chromeIsActive)
      )
      .modifier(
        TimelineRowStatePolicySync(
          rowState: model.rowState, localSearchRowState: model.localSearchRowState)
      )
      .onChange(of: readingProjection) { model.applyReadingProjection(readingProjection) }
      .onChange(of: automaticRefresh) {
        model.automaticRefresh(automaticRefresh, renderingID: renderingID)
      }
      .onChange(of: loadedContentOnly) { model.useLoadedContentOnly(loadedContentOnly) }
      .onChange(of: readingPreferences?.homeReselection) { homeReselection.reset() }
      .onChange(of: readingPreferences?.homeChrome) { resetReadingChrome() }
      .onChange(of: reduceMotion) { resetReadingChrome() }
      .onChange(of: model.isSearchingLoadedPosts) { resetReadingChrome() }
      // Hidden bars come back when the page itself is left, not under a transient overlay.
      .onChange(of: readIsActive) { if !readIsActive { resetReadingChrome() } }
  }
  var homeRoot: Bool { keyboardTab == .home && keyboardDepth == 0 }
  var chromeMode: HomeChrome { readingPreferences?.homeChrome ?? .titleAndTabs }
  func syncReadingChrome(animated: Bool) {
    let request = ReadingChromeRequest(
      page: zoomScope.id, owner: account, tab: keyboardTab, depth: keyboardDepth,
      hidden: ReadingChromeState.supports(query) && measurements.surface.chromeHidden
        && chromeIsActive && !reduceMotion,
      active: chromeIsActive)
    // The title bar slides with motion, the tab bar's own spring beside it; Reduce Motion
    // never hides them.
    if animated {
      withAnimation(ReadingStyle.motion(reduced: reduceMotion)) {
        readingServices.readingChromeCoordinator?.update(request)
      }
    } else {
      readingServices.readingChromeCoordinator?.update(request)
    }
  }
  var supportsLocalSearch: Bool {
    LoadedPostSearch.showsOriginalRows(for: query)
  }
  var localSearchPlaceholder: String {
    query.timeline == .bookmarks
      ? String(localized: "Search loaded bookmarks")
      : String(localized: "Search loaded community posts")
  }
  var localSearchScope: String {
    query.timeline == .bookmarks
      ? String(localized: "Search covers only loaded or cached bookmarks on this device.")
      : String(localized: "Search covers only loaded or cached posts in this community.")
  }
  var manualRefreshShowsLatest: Bool {
    switch query.timeline {
    // Ranked Following always returns to its top (`TimelineStore` replaces it on refresh).
    case .home where query.isFollowingPopular: return true
    case .home where query.sort == "latest":
      return readingPreferences?.followingPosition == .showNewest
    case .home where query.sort == "ranked", .topic, .list:
      return readingPreferences?.otherPosition != .keepPosition
    default: return atTop
    }
  }

  var automaticRefresh: Bool {
    query.timeline == .notifications || readingPreferences?.automaticRefresh != false
  }
  var readingProjection: ReadingProjectionOptions {
    var options =
      readingPreferences?.readingProjection(for: account, home: homeRoot, query: query)
      ?? ReadingProjectionOptions()
    if query.timeline == .home, query.sort == "ranked", let feedback, !feedback.states.isEmpty {
      options.recommendations = HiddenRecommendations(
        states: feedback.states, query: query, owner: account, generation: pageState?.generation)
    }
    options.hiddenPostTypes = hiddenPostTypes
    return options
  }
  var hiddenPostTypes: Set<TimelinePostType> {
    readingPreferences?.hiddenPostTypes(for: query, owner: account) ?? []
  }
  var canSetPostTypes: Bool {
    readingPreferences?.canWrite(.timelineContentFilters, owner: account) == true
  }
  var listDeleted: Bool {
    query.timeline == .list
      && query.owner.map { listManagement?.deleted.contains($0) == true } == true
  }
  @ViewBuilder func timelineTypeControls<Content: View>(_ content: Content) -> some View {
    if TimelineContentFilters.supports(query) && !listDeleted {
      let inset = content.pageStatusBars(edge: .top) {
        VStack(spacing: 0) {
          if !hiddenPostTypes.isEmpty {
            PageStatusBar(
              systemImage: "line.3.horizontal.decrease.circle",
              Text("Post types are hidden in this timeline.")
            ) {
              PageStatusBarButton("Show all", identifier: "timeline-clear-type-filters") {
                readingPreferences?.setHiddenPostTypes([], for: query, owner: account)
              }
              .disabled(!canSetPostTypes)
            }
          }
          if readingPreferences?.writeFailed == true {
            PageStatusBar(tone: .failure, Text("Settings could not be saved."))
          }
        }
        .animation(
          ReadingStyle.motion(reduced: reduceMotion),
          value: [hiddenPostTypes.isEmpty, readingPreferences?.writeFailed == true]
        )
      }
      if ownsNavigationChrome {
        inset.toolbarTitleMenu {
          Group {
            TimelineTypeFilterMenuContent(query: query, account: account)
            if let titleMenuActionItem {
              Divider()
              Button(
                titleMenuActionItem.title, systemImage: titleMenuActionItem.systemImage,
                action: titleMenuActionItem.perform)
            }
          }.menuItemColors()
        }
      } else {
        inset
      }
    } else {
      content
    }
  }
  /// The page's own profile or list, as its header names it.
  var entityTitle: String? { pageFacts.entityTitle }
  /// Whether the page shows its rows; a detail page hides entity-only rows while it loads.
  var showsRows: Bool {
    model.owns(query: query, account: account)
      && !PostDetailPreheatDisplay.shouldSuppressEntityOnlyRows(
        isPostDetail: query.timeline == .post, cacheState: model.cacheState,
        pagePhase: pagePhase, refreshFailure: refreshFailure)
  }
  /// Lists come in `TimelinePageFacts.ownListsFirst` order from the presentation.
  var rows: [TimelineEntryRow] {
    guard showsRows else { return [] }
    return supportsLocalSearch ? model.localSearchRows : model.rows
  }
  /// What the shown rows say about the page, worked out with them.
  var pageFacts: TimelinePageFacts { showsRows ? model.facts : TimelinePageFacts() }
  var pageState: TimelineState? {
    model.owns(query: query, account: account) ? model.state : nil
  }
  var pagePhase: TimelinePagePhase {
    model.owns(query: query, account: account) ? model.phase : .opening
  }
  var listHeader: ListSummary? { query.timeline == .list ? pageFacts.listHeader : nil }
  public var body: some View {
    TimelineStage { articleReading }
  }
  private var articleReading: some View {
    #if canImport(UIKit)
      let nav: ArticleNavigation? = articleNavigation()
      let toolbarTarget = focalArticleToolbarTarget
      let toolbarNav = toolbarTarget != nil ? nav : nil
    #else
      let nav: ArticleNavigation? = nil
      let toolbarTarget: (article: ArticlePreview, scope: ArticleScrollScope)? = nil
      let toolbarNav: ArticleNavigation? = nil
    #endif
    return TimelineStage {
      pageBody
    }
    .environment(\.articleNavigation, nav)
    .modifier(
      ArticleReadingPageToolbar(
        article: toolbarTarget?.article,
        scrollScope: toolbarTarget?.scope,
        navigation: toolbarNav)
    )
    .modifier(
      PostReplyBarHost(
        enabled: query.timeline == .post, post: focalPostRow, account: account))
  }
  var pageBody: some View {
    localSearchKeyboardDismiss(
      timelineTypeControls(
        TimelineStage {
          readingPolicyLifecycle(
            postManagementLifecycle(
              TimelineStage {
                keyboardLifecycle(TimelineStage { timelineBody })
              }))
        })
    )
    // With the header out of view, the bar names whose profile or which list this is.
    // Observed in a leaf modifier so crossing the threshold never rebuilds `TimelinePageView`.
    .modifier(
      TimelineEntityTitlePreference(
        enabled: Self.namesEntity(query) && exposureEnabled,
        surface: measurements.surface, title: entityTitle,
        fallbackModel: fallbackEntityTitleModel)
    )
    .transformEnvironment(\.postContext) {
      $0.pollPostRefresh = PollPostRefreshAction(reader: reader, owner: account)
    }
    .onChange(of: pageState?.revision) {
      if query.timeline == .notifications {
        notificationAttention?.update(pageState, owner: account)
        recordViewedNotifications()
      }
    }
    .onChange(of: exposureIsActive) { recordViewedNotifications() }
    .onChange(of: notificationPreferences?.accountState) { recordViewedNotifications() }
    // A confirmed follow or join already shows; only a lost answer or a retry reads again.
    .onChange(of: listFollows?.readRequests) {
      if query.timeline == .list { model.reload() }
    }
    .onChange(of: listManagement?.readBarrier(for: query)) {
      if let barrier = listManagement?.readBarrier(for: query),
        query.owner.map({ listManagement?.deleted.contains($0) == true }) != true
      {
        model.reload(notBefore: barrier)
      }
    }
    .onChange(of: communityPostUpdates?.version(community: query.owner ?? "", owner: account)) {
      if query.timeline == .community { model.reload() }
    }
    .onChange(of: memberships?.readRequests) {
      if query.timeline == .community || query.timeline == .communities { model.reload() }
    }
  }

  @ViewBuilder func localSearchKeyboardDismiss<Content: View>(_ content: Content) -> some View {
    if supportsLocalSearch {
      content.scrollDismissesKeyboard(.interactively)
    } else {
      content
    }
  }

  func recordViewedNotifications() {
    guard let tab = NotificationTab(query: query), exposureIsActive,
      model.owns(query: query, account: account),
      !visibleNotifications.isEmpty
    else { return }
    let notificationIDs = model.notificationSourceIDs(for: visibleNotifications, in: rows)
    guard !notificationIDs.isEmpty else { return }
    notificationPreferences?.viewedNotifications(
      notificationIDs, owner: account, tab: tab)
  }
  var managementPage: Bool {
    if [TimelineKind.post, .hiddenReplies].contains(query.timeline) { return true }
    if query.timeline == .user { return query.owner == account.id.userID }
    guard query.timeline == .userName else { return false }
    return pageFacts.showsAccount
  }
  func postManagementLifecycle<Content: View>(_ content: Content) -> some View {
    content.transformEnvironment(\.postContext) { $0.managedConversationRoot = managementRoot }
      .onChange(of: postManagementUpdates?.version(query, owner: account)) {
        synchronizeManagementRevision()
      }
      .onChange(of: managementPage) { synchronizeManagementRevision() }
      .onAppear { synchronizeManagementRevision() }
      .modifier(
        OwnProfileRecheckModifier(
          query: query, account: account, showsAccount: pageFacts.showsAccount,
          updates: postManagementUpdates, model: model, isVisible: onScreen && pageVisible,
          isForeground: scenePhase == .active,
          isOffline: !networkSatisfied || refreshFailure == .offline,
          refreshFailure: refreshFailure, sessionRecoveryActive: sessionRecovery != nil)
      )
  }
  func synchronizeManagementRevision() {
    guard managementPage, let postManagementUpdates else { return }
    if managementPageRevision.changed(
      query: query, owner: account, version: postManagementUpdates.version(query, owner: account)),
      model.owns(query: query, account: account)
    {
      let section = ProfileRecheckSection.forOwnProfile(
        query: query, account: account, showsAccount: pageFacts.showsAccount)
      model.reload(
        suppressingNewPost: postManagementUpdates.pendingPresentPost(for: section, owner: account))
    }
  }
  var managementRoot: PostIdentity? {
    guard let id = query.owner else { return nil }
    if query.timeline == .hiddenReplies { return PostIdentity(postID: id) }
    guard query.timeline == .post else { return nil }
    return pageFacts.managementRoot
  }

  /// Keep keyboard lifecycle inference separate from scrolling, loading and sheet presentation.
  func keyboardLifecycle<Content: View>(_ content: Content) -> some View {
    content
      .onChange(of: filters) {
        if filters.settled { model.applyFilters(filters) }
        updateKeyboardClaim()
      }
      .onChange(of: revealed) { updateKeyboardClaim() }
      .onChange(of: keyboardPageActive, initial: true) { updateKeyboardClaim() }
      .onChange(of: keyboard?.activeOwner) { updateKeyboardClaim() }
      .onChange(of: keyboardSelection?.query) { updateKeyboardClaim() }
      .onChange(of: keyboardSelection?.owner) { updateKeyboardClaim() }
      .onChange(of: model.focus.entry) {
        if keyboardPageActive, let entry = model.focus.entry {
          let renderID = model.renderingIdentity(for: entry)
          let itemID: TimelineListItemID =
            (supportsLocalSearch && model.isSearchingLoadedPosts)
            ? .localSearchRow(renderID) : .row(renderID)
          enqueueScrollRequest(
            .item(
              itemID,
              alignment: .center,
              animated: !reduceMotion))
        }
      }
  }

  var timelineBody: some View {
    let renderingID = model.renderingID
    return pageLifecycle(
      TimelineStage {
        #if canImport(UIKit)
          searchPresentation(
            collectionNavigationLifecycle(collectionTimelineContent(renderingID: renderingID)),
            renderingID: renderingID)
        #else
          // Minimal placeholder for macOS host-test compilation; reading pages run only on iOS UIKit.
          EmptyView()
        #endif
      }, renderingID: renderingID)
  }

  var preheatedDisplay: PostDetailPreheatDisplay {
    let candidate: PostRowModel? = {
      if let retained = retainedPreheatedPost,
        retained.post.owner == account,
        retained.post.id?.postID == query.owner,
        (postDetailPreheat?.invalidationRevision ?? retained.revision) == retained.revision
      {
        return retained.post
      }
      guard let focalID = query.owner else { return nil }
      return postDetailPreheat?.snapshot(for: PostIdentity(postID: focalID), owner: account)
    }()
    return PostDetailPreheatDisplay.resolve(
      isPostDetail: query.timeline == .post,
      focalPostID: query.owner,
      account: account,
      hasRows: !rows.isEmpty,
      detailDeletedByYou: model.detailDeletedByYou,
      pagePhase: pagePhase,
      cacheState: model.cacheState,
      isRefreshing: pageState?.loads[.refresh].isLoading == true || model.awaitingRefresh,
      refreshFailure: refreshFailure,
      hasFreshRefresh: pageState?.lastRefresh != nil,
      preheated: candidate)
  }

  var showsInlineDetailRecovery: Bool {
    guard query.timeline == .post, let failure = refreshFailure,
      PostDetailPreheatDisplay.isRecoverableFailure(failure), Self.canRetry(failure)
    else { return false }
    if rows.isEmpty { return preheatedDisplay.post != nil }
    return model.cacheState == .entityOnly
  }

}

struct TimelineTitleMenuAction: Equatable {
  let id: String
  let title: LocalizedStringKey
  let systemImage: String
  let perform: @MainActor () -> Void
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.id == rhs.id && lhs.systemImage == rhs.systemImage
  }
}

/// Lazily allocates an owned `TimelinePageModel` only when no external model was provided.
@MainActor final class OwnedTimelinePageModel {
  private var storage: TimelinePageModel?
  var model: TimelinePageModel {
    if let storage { return storage }
    let created = TimelinePageModel()
    storage = created
    return created
  }
  var existing: TimelinePageModel? { storage }
}

/// Owns a page's zoom and inline-playback scopes lazily so `TimelinePageView.init` allocates
/// nothing; only `reset(for:)` bumps `revision` to trigger a view update.
@MainActor @Observable final class TimelinePageScopes {
  private var revision: UInt64 = 0
  @ObservationIgnored private var zoomStorage: ReadingZoomScope?
  @ObservationIgnored private var localZoomStorage: ReadingZoomScope?
  @ObservationIgnored private var playbackStorage: MediaPlaybackResumeScope?
  @ObservationIgnored private var localPlaybackStorage: MediaPlaybackResumeScope?

  func zoom(for account: AccountRef) -> ReadingZoomScope {
    _ = revision
    if let zoomStorage { return zoomStorage }
    let created = ReadingZoomScope(owner: account)
    zoomStorage = created
    return created
  }
  func localZoom(for account: AccountRef) -> ReadingZoomScope {
    _ = revision
    if let localZoomStorage { return localZoomStorage }
    let created = ReadingZoomScope(owner: account)
    localZoomStorage = created
    return created
  }
  func playback(for account: AccountRef) -> MediaPlaybackResumeScope {
    _ = revision
    if let playbackStorage { return playbackStorage }
    let created = MediaPlaybackResumeScope(owner: account)
    playbackStorage = created
    return created
  }
  func localPlayback(for account: AccountRef) -> MediaPlaybackResumeScope {
    _ = revision
    if let localPlaybackStorage { return localPlaybackStorage }
    let created = MediaPlaybackResumeScope(owner: account)
    localPlaybackStorage = created
    return created
  }
  func invalidatePlayback() {
    playbackStorage?.invalidate()
    localPlaybackStorage?.invalidate()
  }
  func reset(for account: AccountRef) {
    zoomStorage?.invalidate()
    zoomStorage = ReadingZoomScope(owner: account)
    localZoomStorage?.invalidate()
    localZoomStorage = ReadingZoomScope(owner: account)
    playbackStorage?.invalidate()
    playbackStorage = MediaPlaybackResumeScope(owner: account)
    localPlaybackStorage?.invalidate()
    localPlaybackStorage = MediaPlaybackResumeScope(owner: account)
    revision &+= 1
  }
}

private struct TimelineEntityTitlePreference: ViewModifier {
  let enabled: Bool
  let surface: TimelineScrollSurfaceState
  let title: String?
  let fallbackModel: TimelinePageModel?
  func body(content: Content) -> some View {
    let resolvedTitle = title ?? fallbackModel?.facts.entityTitle
    let shown = enabled && resolvedTitle != nil && surface.headerScrolledOut
    content.preference(key: EntityNavigationTitleKey.self, value: shown ? resolvedTitle : nil)
  }
}

nonisolated struct TimelineReadingStatusInputs: Equatable, Sendable {
  let hasContent: Bool
  let offline: Bool
  let saved: Bool
  let failed: Bool
  /// The bar shows the page's title at all (Home's shows its timelines instead).
  var titleShown = true
  @MainActor func placement(
    supportsChrome: Bool, exposureIsActive: Bool, reduceMotion: Bool,
    surface: TimelineScrollSurfaceState
  ) -> ReadingStatusPlacement {
    // Only a passive stale-cache notice switches between subtitle and top bar when the title
    // hides; short-circuit before reading `surface.chromeHidden` for fresh online timelines.
    let titleHidden =
      !titleShown
      || (hasContent && saved && !offline && !failed && supportsChrome && exposureIsActive
        && !reduceMotion) && surface.chromeHidden
    return .resolve(
      hasContent: hasContent, offline: offline, saved: saved, failed: failed,
      titleHidden: titleHidden)
  }
}

struct TimelineReadingStatusNavigation: ViewModifier {
  let ownsNavigationChrome: Bool
  let exposureEnabled: Bool
  let surface: TimelineScrollSurfaceState
  let inputs: TimelineReadingStatusInputs
  let supportsChrome: Bool
  let exposureIsActive: Bool
  let reduceMotion: Bool
  private var showsSavedSubtitle: Bool {
    inputs.placement(
      supportsChrome: supportsChrome, exposureIsActive: exposureIsActive,
      reduceMotion: reduceMotion, surface: surface) == .savedSubtitle
  }
  func body(content: Content) -> some View {
    if ownsNavigationChrome {
      content.navigationSubtitle(
        showsSavedSubtitle ? Text("Showing cached content") : Text(verbatim: ""))
    } else {
      content.preference(
        key: TimelineNavigationSubtitleKey.self,
        value: exposureEnabled && showsSavedSubtitle)
    }
  }
}

struct TimelineReadingStatusBar<Status: View>: View {
  let surface: TimelineScrollSurfaceState
  let inputs: TimelineReadingStatusInputs
  let supportsChrome: Bool
  let exposureIsActive: Bool
  let reduceMotion: Bool
  @ViewBuilder let status: () -> Status
  private var showsBar: Bool {
    inputs.placement(
      supportsChrome: supportsChrome, exposureIsActive: exposureIsActive,
      reduceMotion: reduceMotion, surface: surface) == .bar
  }
  /// The bar comes and goes with motion whether the inputs changed (offline, a failure) or
  /// the title bar hid and moved "Showing cached content" here from its subtitle; the list
  /// under it moves alike (`applyAdditionalSafeAreaInsets`).
  var body: some View {
    let showsBar = showsBar
    VStack(spacing: 0) {
      if showsBar { status() }
    }
    .animation(
      ReadingStyle.motion(reduced: reduceMotion), value: Shown(bar: showsBar, inputs: inputs))
  }
  nonisolated private struct Shown: Equatable {
    let bar: Bool
    let inputs: TimelineReadingStatusInputs
  }
}

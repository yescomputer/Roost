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
  struct ScrollMetrics: Equatable {
    let offset: CGFloat
    let normalizedOffset: CGFloat
    let nearBottom: Bool
    let range: ScrollOffsetRange?
    let containerWidth: CGFloat
    let containerHeight: CGFloat
    let visibleRectHeight: CGFloat
    let bottomInset: CGFloat
  }
  static func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
    geometry.visibleRect.maxY >= geometry.contentSize.height - 300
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
  /// Additional top safe-area inset owned by an enclosing container (such as Home's feed strip).
  var extraTopInsetHeight: CGFloat = 0
  /// Additional bottom safe-area inset owned by an enclosing container (such as Home's topic notice).
  var extraBottomInsetHeight: CGFloat = 0
  /// Uses UIKit's `.hard` top scroll edge effect so content never bleeds through an overlaid strip.
  var usesHardTopScrollEdge = false
  /// Optional fallback anchor restored on first display when an evicted segment reopens.
  var initialFallbackAnchor: ViewportAnchor?
  #if canImport(UIKit)
    /// Coordinates Home's floating strip scroll-edge interaction and height with the active list.
    var homeStripBridge: HomeStripBridge?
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

    func recordTimelineScrollEvent(
      _ fields: @autoclosure () -> [String: String], syncModel: Bool = false
    ) {
      if syncModel { model.debugProbeSink = debugProbeSink }
      guard let scroll = debugProbeSink.scroll else { return }
      scroll(fields())
    }
  #else
    func recordTimelineStackDepth(_ label: String) {}
    func recordTimelineScrollEvent(
      _ fields: @autoclosure () -> [String: String], syncModel: Bool = false
    ) {}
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
  @Environment(\.horizontalSizeClass) var sizeClass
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
  /// Measured height of the SwiftUI top status bar inset forwarded to the UIKit controller.
  @State var topStatusBarHeight: CGFloat = 0
  /// Measured height of the SwiftUI post-type filter banner inset forwarded to the UIKit controller.
  @State var typeControlsBarHeight: CGFloat = 0
  @State var uiKitScrollRequest: TimelineListScrollRequest?
  @State var managementPageRevision = PostManagementPageRevision()
  /// Posts collapsed by a warning rule that the person chose to show on this page.
  @State var refreshFeedback: UInt64 = 0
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
  @State var position = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
  @State var localResultPosition = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
  @State private var measurementsStorage = TimelineScrollMeasurements()
  var measurements: TimelineScrollMeasurements { measurementsStorage }
  @Namespace var coordinateSpace
  @Namespace var contentCoordinateSpace
  @Namespace var zoomNamespace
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
  func extraSafeAreaInsets(top: CGFloat = 0, bottom: CGFloat = 0) -> Self {
    var page = self
    page.extraTopInsetHeight = top
    page.extraBottomInsetHeight = bottom
    return page
  }
  func hardTopScrollEdge(_ enabled: Bool = true) -> Self {
    var page = self
    page.usesHardTopScrollEdge = enabled
    return page
  }
  func initialViewportFallback(_ anchor: ViewportAnchor?) -> Self {
    var page = self
    page.initialFallbackAnchor = anchor
    return page
  }
  #if canImport(UIKit)
    func homeStripBridge(_ bridge: HomeStripBridge?) -> Self {
      var page = self
      page.homeStripBridge = bridge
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
          hidesTabs: sizeClass != .regular && chromeMode == .titleAndTabs,
          active: exposureIsActive)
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
        && exposureIsActive && !reduceMotion,
      hidesTabs: sizeClass != .regular && chromeMode == .titleAndTabs,
      active: exposureIsActive)
    if animated {
      withAnimation(.easeInOut(duration: 0.25)) {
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
  var automaticRefresh: Bool {
    query.timeline == .notifications || readingPreferences?.automaticRefresh != false
  }
  var readingProjection: ReadingProjectionOptions {
    var options =
      readingPreferences?.readingProjection(for: account, home: homeRoot)
      ?? ReadingProjectionOptions()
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
      let inset = content.safeAreaInset(edge: .top, spacing: 0) {
        VStack(spacing: 0) {
          if !hiddenPostTypes.isEmpty {
            HStack {
              Text("Post types are hidden in this timeline.").font(.caption)
              Spacer()
              Button {
                readingPreferences?.setHiddenPostTypes([], for: query, owner: account)
              } label: {
                Text("Show all").minimumTapTarget()
              }.disabled(!canSetPostTypes)
                .accessibilityIdentifier("timeline-clear-type-filters")
            }.padding(.horizontal, ReadingStyle.pageInset).background(.bar)
          }
          if readingPreferences?.writeFailed == true {
            Text("Settings could not be saved.").font(.caption).foregroundStyle(.secondary)
              .padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 6)
              .frame(maxWidth: .infinity, alignment: .leading).background(.bar)
          }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
          guard usesUIKitContainer else { return }
          let next = height.isFinite && height > 0.5 ? height : 0
          if abs(typeControlsBarHeight - next) > 0.5 {
            typeControlsBarHeight = next
          }
        }
      }
      if ownsNavigationChrome {
        inset.toolbarTitleMenu {
          TimelineTypeFilterMenuContent(query: query, account: account)
          if let titleMenuActionItem {
            Divider()
            Button(
              titleMenuActionItem.title, systemImage: titleMenuActionItem.systemImage,
              action: titleMenuActionItem.perform)
          }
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
      let nav: ArticleNavigation? = usesUIKitContainer ? articleNavigationForUIKit() : nil
    #else
      let nav: ArticleNavigation? = nil
    #endif
    let toolbarTarget = usesUIKitContainer ? focalArticleToolbarTarget : nil
    return TimelineStage {
      pageBody
    }
    .environment(\.articleNavigation, nav)
    .modifier(
      ArticleReadingPageToolbar(
        article: toolbarTarget?.article,
        scrollScope: toolbarTarget?.scope,
        navigation: toolbarTarget != nil ? nav : nil)
    )
  }
  var pageBody: some View {
    localSearchControls(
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

  @ViewBuilder func localSearchControls<Content: View>(_ content: Content) -> some View {
    if supportsLocalSearch {
      content
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: model.localSearchText) {
          guard !usesUIKitContainer else { return }
          clearCorrection()
          if model.isSearchingLoadedPosts {
            localResultPosition.scrollTo(edge: .top)
          } else {
            model.visibleEntries(localOriginalVisible, renderingID: model.renderingID)
          }
        }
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
  }
  func synchronizeManagementRevision() {
    guard managementPage, let postManagementUpdates else { return }
    if managementPageRevision.changed(
      query: query, owner: account, version: postManagementUpdates.version(query, owner: account)),
      model.owns(query: query, account: account)
    {
      model.reload()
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
          if usesUIKitContainer {
            let renderID = model.renderingIdentity(for: entry)
            let itemID: TimelineListItemID =
              (supportsLocalSearch && model.isSearchingLoadedPosts)
              ? .localSearchRow(renderID) : .row(renderID)
            enqueueUIKitScrollRequest(
              .item(
                itemID,
                alignment: .center,
                animated: !reduceMotion))
          } else {
            clearCorrection()
            withAnimation(reduceMotion ? nil : .default) {
              if model.isSearchingLoadedPosts {
                localResultPosition.scrollTo(
                  id: model.renderingIdentity(for: entry), anchor: .center)
              } else {
                position.scrollTo(id: model.renderingIdentity(for: entry), anchor: .center)
              }
            }
          }
        }
      }
  }

  var timelineBody: some View {
    let renderingID = model.renderingID
    return pageLifecycle(
      TimelineStage {
        #if canImport(UIKit)
          if usesUIKitContainer {
            searchPresentation(
              uiKitNavigationLifecycle(uiKitTimelineContent(renderingID: renderingID)),
              renderingID: renderingID)
          } else {
            scrollLifecycle(
              searchPresentation(
                navigationLifecycle(
                  timelineContent(renderingID: renderingID), renderingID: renderingID),
                renderingID: renderingID), renderingID: renderingID)
          }
        #else
          scrollLifecycle(
            searchPresentation(
              navigationLifecycle(
                timelineContent(renderingID: renderingID), renderingID: renderingID),
              renderingID: renderingID), renderingID: renderingID)
        #endif
      }, renderingID: renderingID)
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
  @MainActor func placement(
    supportsChrome: Bool, exposureIsActive: Bool, reduceMotion: Bool,
    surface: TimelineScrollSurfaceState
  ) -> ReadingStatusPlacement {
    // Only a passive stale-cache notice switches between subtitle and top bar when the title
    // hides; short-circuit before reading `surface.chromeHidden` for fresh online timelines.
    let titleHidden =
      (hasContent && saved && !offline && !failed && supportsChrome && exposureIsActive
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
  var body: some View {
    if showsBar { status() }
  }
}

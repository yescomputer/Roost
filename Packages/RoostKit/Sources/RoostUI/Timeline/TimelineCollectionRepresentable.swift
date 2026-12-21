#if canImport(UIKit)
  import Foundation
  import RoostApplication
  import RoostDomain
  import RoostIdentity
  import RoostMedia
  import SwiftUI
  import UIKit

  /// Lightweight equatable fingerprint per item so `reconfigureItems` runs only for items whose
  /// rendered content or interactive state actually changed.
  @MainActor
  enum TimelineListItemSignature: Equatable {
    case retainedFeedback(FeedbackState)
    case ownerHeader(token: AnyHashable?)
    case localSearchCommunityHeader(community: CommunitySummary)
    case communityLocalSearchControls
    case localSearchHeader(timeline: TimelineKind, matchingCount: Int, loadedCount: Int)
    case earlierWindowFallback(canReadEarlier: Bool, isLoading: Bool)
    case row(
      version: UUID,
      focused: Bool,
      revealedPosts: Set<String>,
      loads: [LoadDirection: DirectionLoadState],
      canReadEarlier: Bool,
      windowLoading: Bool,
      showsWindowGaps: Bool,
      isPreheated: Bool,
      mediaGrid: Bool,
      section: TimelineRowSection
    )
    case preheatedFocal(
      postID: PostIdentity?, revision: UInt64, density: ReadingDensity, section: TimelinePostSection
    )
    case articleBlock(
      postID: PostIdentity?, revision: UInt64, block: ArticleBlock, focused: Bool, isPreheated: Bool
    )
    case deletedPostDetail
    case publishedReplyNotice(PostIdentity)
    case inlineLoading
    case inlineRetry(failure: TimelineFailure, disabled: Bool)
    case detailEmptyReplies(DetailRepliesEmptyState)
    case listEmptyPosts(listID: String, empty: ListTimelineEmptyState)
    case profileEmptySection(titleKey: String, systemImage: String)
    case emptyState(
      phase: TimelinePagePhase,
      postDeleted: Bool,
      refreshing: Bool,
      searching: Bool,
      refreshFailure: TimelineFailure?,
      listDeleted: Bool,
      entriesRemain: Bool,
      followingCount: Int?,
      hasFilteredReplies: Bool,
      retryDisabled: Bool,
      listCreationDisabled: Bool,
      fillsAvailableHeight: Bool
    )
    case appendContinuation(state: DirectionLoadState?, disabled: Bool)
    case loadedFilterStatus(LoadedPostFilterStatusPayload)
    case laterWindow(disabled: Bool)
    case postInteractionVisibility
  }

  @MainActor
  struct BuiltListSnapshot {
    var items: [TimelineListItemID] = []
    var itemModes: [TimelineListItemID: TimelineListItemLayoutMode] = [:]
    var contents: [TimelineListItemID: TimelineListItemContent] = [:]
    var signatures: [TimelineListItemID: TimelineListItemSignature] = [:]
    var rowVersions: [TimelineListItemID: UUID] = [:]
    var hasStickySectionControls = false
    var stickyAfterItemID: TimelineListItemID?
    var entityHeaderItemID: TimelineListItemID?
  }

  @MainActor
  struct TimelineSnapshotBuildKey: Equatable {
    let query: QueryIdentity
    let account: AccountRef
    let renderingID: UUID
    let isLocalSearch: Bool
    let showsRows: Bool
    let rowsRevision: UInt64
    let localRowsRevision: UInt64
    let presentationRevision: UUID
    let rowCount: Int
    let detailDeletedByYou: Bool
    let hasSectionControls: Bool
    let mediaGrid: Bool
    let isAccessibilitySize: Bool
    let sensitiveMedia: SensitiveMediaSettings?
    let orphanedFeedback: [FeedbackState]
    let showsLoadedSearch: Bool
    let matchingLocalPostCount: Int
    let loadedLocalPostCount: Int
    let filterScanPhase: LoadedPostFilterScan.Phase
    let containsOwnerHeader: Bool
    let hasOwnerHeader: Bool
    let ownerHeaderToken: AnyHashable?
    let preheatedPostID: PostIdentity?
    let preheatedRevision: UInt64?
    let preheatedLoading: Bool
    let preheatedFailure: TimelineFailure?
    let density: ReadingDensity
    let hasActiveLoad: Bool
    let cooldownWaiting: Bool
    let networkSatisfied: Bool
    let awaitingRefresh: Bool
    let pagePhase: TimelinePagePhase
    let refreshFailure: TimelineFailure?
    let pageStateRevision: UInt64?
    let pageStateGeneration: UInt64?
    let pageStateLoads: [LoadDirection: DirectionLoadState]?
    let lastRefreshStartedAt: ContinuousClock.Instant?
    let hasEarlierWindow: Bool
    let hasLaterWindow: Bool
    let windowWasTrimmed: Bool
    let listDeleted: Bool
    let canManageList: Bool
    let followingCount: Int?
    let hasFilteredReplies: Bool
    let hasCreateList: Bool
    let listCreationDisabled: Bool
    let emptyAvailableHeight: Int
    let publishedReply: PostIdentity?
    let focusEntry: EntryIdentity?
    let revealed: Set<String>
    let profilePostSort: ProfileTimelineSort
    let cacheState: TimelineCacheState
    let containsPost: Bool
    let containsAvailableProfileOwner: Bool
    let ownerPostCount: Int?

    init(
      query: QueryIdentity, account: AccountRef, renderingID: UUID, isLocalSearch: Bool,
      showsRows: Bool, model: TimelinePageModel, rowCount: Int, hasSectionControls: Bool,
      mediaGrid: Bool, isAccessibilitySize: Bool, sensitiveMedia: SensitiveMediaSettings?,
      orphanedFeedback: [FeedbackState], showsLoadedSearch: Bool, hasOwnerHeader: Bool,
      ownerHeaderToken: AnyHashable?, preheated: PostDetailPreheatDisplay, density: ReadingDensity,
      networkSatisfied: Bool, pagePhase: TimelinePagePhase, refreshFailure: TimelineFailure?,
      pageState: TimelineState?, listDeleted: Bool, canManageList: Bool, followingCount: Int?,
      hasCreateList: Bool, listCreationDisabled: Bool, emptyAvailableHeight: Int,
      publishedReply: PostIdentity?, revealed: Set<String>, profilePostSort: ProfileTimelineSort,
      ownerPostCount: Int?
    ) {
      self.query = query
      self.account = account
      self.renderingID = renderingID
      self.isLocalSearch = isLocalSearch
      self.showsRows = showsRows
      self.rowsRevision = model.rowsRevision
      self.localRowsRevision = model.storedLocalRowsRevision
      self.presentationRevision = model.presentationRevision
      self.rowCount = rowCount
      self.detailDeletedByYou = model.detailDeletedByYou
      self.hasSectionControls = hasSectionControls
      self.mediaGrid = mediaGrid
      self.isAccessibilitySize = isAccessibilitySize
      self.sensitiveMedia = sensitiveMedia
      self.orphanedFeedback = orphanedFeedback
      self.showsLoadedSearch = showsLoadedSearch
      self.matchingLocalPostCount = model.matchingLocalPostCount
      self.loadedLocalPostCount = model.loadedLocalPostCount
      self.filterScanPhase = model.filterScan.phase
      self.containsOwnerHeader = model.containsOwnerHeader
      self.hasOwnerHeader = hasOwnerHeader
      self.ownerHeaderToken = ownerHeaderToken
      self.preheatedPostID = preheated.post?.id
      self.preheatedRevision = preheated.post?.revision
      switch preheated {
      case .loading:
        self.preheatedLoading = true
        self.preheatedFailure = nil
      case .recoverableFailure(_, let failure):
        self.preheatedLoading = false
        self.preheatedFailure = failure
      default:
        self.preheatedLoading = false
        self.preheatedFailure = nil
      }
      self.density = density
      self.hasActiveLoad = model.hasActiveLoad
      self.cooldownWaiting = model.cooldown.waiting
      self.networkSatisfied = networkSatisfied
      self.awaitingRefresh = model.awaitingRefresh
      self.pagePhase = pagePhase
      self.refreshFailure = refreshFailure
      self.pageStateRevision = pageState?.revision
      self.pageStateGeneration = pageState?.generation
      self.pageStateLoads = pageState?.loads
      self.lastRefreshStartedAt = pageState?.lastRefresh?.startedAt
      self.hasEarlierWindow = pageState?.earlierWindow != nil
      self.hasLaterWindow = pageState?.laterWindow != nil
      self.windowWasTrimmed = pageState?.windowWasTrimmed == true
      self.listDeleted = listDeleted
      self.canManageList = canManageList
      self.followingCount = followingCount
      self.hasFilteredReplies = model.hasFilteredReplies
      self.hasCreateList = hasCreateList
      self.listCreationDisabled = listCreationDisabled
      self.emptyAvailableHeight = emptyAvailableHeight
      self.publishedReply = publishedReply
      self.focusEntry = model.focus.entry
      self.revealed = revealed
      self.profilePostSort = profilePostSort
      self.cacheState = model.cacheState
      self.containsPost = model.containsPost
      self.containsAvailableProfileOwner = model.containsAvailableProfileOwner
      self.ownerPostCount = ownerPostCount
    }
  }

  @MainActor
  struct TimelineCachedListSnapshot {
    let key: TimelineSnapshotBuildKey
    let built: BuiltListSnapshot
    let version: UInt64
  }

  /// Complete immutable update snapshot delivered from `TimelineCollectionRepresentable` to
  /// `TimelineCollectionViewController` on each SwiftUI update pass.
  @MainActor
  struct TimelineCollectionInput {
    let query: QueryIdentity
    let account: AccountRef
    let model: TimelinePageModel
    let renderingID: UUID
    let rows: [TimelineEntryRow]
    let pageState: TimelineState?
    let cacheState: TimelineCacheState
    let isDetailPage: Bool
    let isPageVisible: Bool
    let isPageActive: Bool
    let isLocalSearch: Bool
    let localSearchText: String
    let profilePostSort: ProfileTimelineSort
    let dismissesKeyboardInteractively: Bool
    let usesHardTopScrollEdge: Bool
    let supportsReadingChrome: Bool
    let readingChromeEnabled: Bool
    let readingChromeMode: HomeChrome
    let readingChromeResetSequence: UInt64
    let surface: TimelineScrollSurfaceState
    let items: [TimelineListItemID]
    let itemModes: [TimelineListItemID: TimelineListItemLayoutMode]
    let contents: [TimelineListItemID: TimelineListItemContent]
    let signatures: [TimelineListItemID: TimelineListItemSignature]
    let rowVersions: [TimelineListItemID: UUID]
    let sectionControlsContent: AnyView?
    let sectionControlsToken: AnyHashable?
    let stickyAfterItemID: TimelineListItemID?
    let namesEntity: Bool
    let entityHeaderItemID: TimelineListItemID?
    let dependencies: TimelineHostedCellDependencies
    let environment: TimelineHostedEnvironment
    let locale: Locale
    let galleryItem: GalleryItem?
    let refreshAction: RefreshAction?
    let topStatusInsetHeight: CGFloat
    let bottomStatusInsetHeight: CGFloat
    /// Floating glass over the bottom (the new-posts capsule): it takes safe area so the last
    /// row clears it, but the rows scroll on behind it with the soft edge.
    let bottomFloatingInsetHeight: CGFloat
    let initialFallbackAnchor: ViewportAnchor?
    let homeActiveListBridge: HomeActiveListBridge?
    let scrollRequest: TimelineListScrollRequest?
    let articlePositions: ArticleReadingPositionStore?
    let onGalleryDismissed: @MainActor (UUID) -> Void
    let onViewportSizeChanged: @MainActor (_ width: CGFloat, _ height: CGFloat) -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void
    let onReadingChromeHiddenChanged: @MainActor (Bool) -> Void
    var snapshotVersion: UInt64 = 0
  }

  /// SwiftUI bridge embedding `TimelineCollectionViewController` into `TimelinePageView`.
  ///
  /// Injects explicit app environment values field by field (preserving UIKit cell traits) and
  /// forwards `context.environment.refresh` and `context.environment.dismiss`.
  struct TimelineCollectionRepresentable: UIViewControllerRepresentable {
    let snapshotVersion: UInt64
    let query: QueryIdentity
    let account: AccountRef
    let model: TimelinePageModel
    let renderingID: UUID
    let rows: [TimelineEntryRow]
    let pageState: TimelineState?
    let cacheState: TimelineCacheState
    let isDetailPage: Bool
    let isPageVisible: Bool
    let isPageActive: Bool
    let isLocalSearch: Bool
    let localSearchText: String
    let profilePostSort: ProfileTimelineSort
    let dismissesKeyboardInteractively: Bool
    let usesHardTopScrollEdge: Bool
    let supportsReadingChrome: Bool
    let readingChromeEnabled: Bool
    let readingChromeMode: HomeChrome
    let readingChromeResetSequence: UInt64
    let surface: TimelineScrollSurfaceState
    let items: [TimelineListItemID]
    let itemModes: [TimelineListItemID: TimelineListItemLayoutMode]
    let contents: [TimelineListItemID: TimelineListItemContent]
    let signatures: [TimelineListItemID: TimelineListItemSignature]
    let rowVersions: [TimelineListItemID: UUID]
    let sectionControlsContent: AnyView?
    let sectionControlsToken: AnyHashable?
    let stickyAfterItemID: TimelineListItemID?
    let namesEntity: Bool
    let entityHeaderItemID: TimelineListItemID?
    let dependencies: TimelineHostedCellDependencies
    let rowState: TimelineRowStateStore
    let playbackResumeScope: MediaPlaybackResumeScope
    let articleNavigation: ArticleNavigation
    let pageVisible: Bool
    let inlinePlaybackEnabled: Bool
    let managedConversationRoot: PostIdentity?
    let pollPostRefresh: PollPostRefreshAction
    let replyOrderToken: String
    let bottomFloatingInsetHeight: CGFloat
    let initialFallbackAnchor: ViewportAnchor?
    let homeActiveListBridge: HomeActiveListBridge?
    let scrollRequest: TimelineListScrollRequest?
    let articlePositions: ArticleReadingPositionStore?
    let galleryItem: GalleryItem?
    let onGalleryDismissed: @MainActor (UUID) -> Void
    let onBindController: @MainActor (TimelineCollectionViewController?) -> Void
    let onViewportSizeChanged: @MainActor (_ width: CGFloat, _ height: CGFloat) -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void
    let onReadingChromeHiddenChanged: @MainActor (Bool) -> Void
    /// The bars over the list: it ignores the SwiftUI safe area, so it reserves them itself.
    @Environment(\.readingDisplay.pageBars) private var pageBars

    func makeUIViewController(context: Context) -> TimelineCollectionViewController {
      let controller = TimelineCollectionViewController()
      onBindController(controller)
      controller.applyInput(makeInput(context: context))
      return controller
    }

    func updateUIViewController(
      _ controller: TimelineCollectionViewController, context: Context
    ) {
      onBindController(controller)
      controller.applyInput(makeInput(context: context))
    }

    static func dismantleUIViewController(
      _ controller: TimelineCollectionViewController, coordinator: ()
    ) {
      controller.tearDown()
    }

    private func makeInput(context: Context) -> TimelineCollectionInput {
      let dismissAction = context.environment.dismiss
      let hostedEnvironment = TimelineHostedEnvironment(
        from: context.environment,
        rowState: rowState,
        playbackResumeScope: playbackResumeScope,
        articleNavigation: articleNavigation,
        pageVisible: pageVisible,
        inlinePlaybackEnabled: inlinePlaybackEnabled,
        managedConversationRoot: managedConversationRoot,
        pollPostRefresh: pollPostRefresh,
        replyOrderToken: replyOrderToken,
        dismissPage: { dismissAction() })

      return TimelineCollectionInput(
        query: query,
        account: account,
        model: model,
        renderingID: renderingID,
        rows: rows,
        pageState: pageState,
        cacheState: cacheState,
        isDetailPage: isDetailPage,
        isPageVisible: isPageVisible,
        isPageActive: isPageActive,
        isLocalSearch: isLocalSearch,
        localSearchText: localSearchText,
        profilePostSort: profilePostSort,
        dismissesKeyboardInteractively: dismissesKeyboardInteractively,
        usesHardTopScrollEdge: usesHardTopScrollEdge,
        supportsReadingChrome: supportsReadingChrome,
        readingChromeEnabled: readingChromeEnabled,
        readingChromeMode: readingChromeMode,
        readingChromeResetSequence: readingChromeResetSequence,
        surface: surface,
        items: items,
        itemModes: itemModes,
        contents: contents,
        signatures: signatures,
        rowVersions: rowVersions,
        sectionControlsContent: sectionControlsContent,
        sectionControlsToken: sectionControlsToken,
        stickyAfterItemID: stickyAfterItemID,
        namesEntity: namesEntity,
        entityHeaderItemID: entityHeaderItemID,
        dependencies: dependencies,
        environment: hostedEnvironment,
        locale: context.environment.locale,
        galleryItem: galleryItem,
        refreshAction: context.environment.refresh,
        // The page's own status bars and the segments or bars of the page holding it.
        topStatusInsetHeight: pageBars.top,
        bottomStatusInsetHeight: pageBars.bottom,
        bottomFloatingInsetHeight: bottomFloatingInsetHeight,
        initialFallbackAnchor: initialFallbackAnchor,
        homeActiveListBridge: homeActiveListBridge,
        scrollRequest: scrollRequest,
        articlePositions: articlePositions,
        onGalleryDismissed: onGalleryDismissed,
        onViewportSizeChanged: onViewportSizeChanged,
        onScrollSettled: onScrollSettled,
        onVisibleEntriesChanged: onVisibleEntriesChanged,
        onAtTopChanged: onAtTopChanged,
        onReadingChromeHiddenChanged: onReadingChromeHiddenChanged,
        snapshotVersion: snapshotVersion)
    }
  }
#endif

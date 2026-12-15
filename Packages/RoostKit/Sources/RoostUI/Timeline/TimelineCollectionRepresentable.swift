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
    case localSearchHeader(isBookmarks: Bool, matchingCount: Int, loadedCount: Int)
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
    case laterWindow(disabled: Bool)
    case postInteractionVisibility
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
    let refreshAction: RefreshAction?
    let extraTopInsetHeight: CGFloat
    let topStatusInsetHeight: CGFloat
    let bottomStatusInsetHeight: CGFloat
    let initialFallbackAnchor: ViewportAnchor?
    let homeStripBridge: HomeStripBridge?
    let scrollRequest: TimelineListScrollRequest?
    let articlePositions: ArticleReadingPositionStore?
    let onViewportMetricsChanged:
      @MainActor (
        _ normalizedOffset: CGFloat,
        _ rawOffset: CGFloat,
        _ containerWidth: CGFloat,
        _ containerHeight: CGFloat,
        _ visibleHeight: CGFloat,
        _ contentHeight: CGFloat
      ) -> Void
    let onViewportSizeChanged: @MainActor (_ width: CGFloat, _ height: CGFloat) -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void
    let onReadingChromeHiddenChanged: @MainActor (Bool) -> Void
  }

  /// SwiftUI bridge embedding `TimelineCollectionViewController` into `TimelinePageView`.
  ///
  /// Injects explicit app environment values field by field (preserving UIKit cell traits) and
  /// forwards `context.environment.refresh` and `context.environment.dismiss`.
  struct TimelineCollectionRepresentable: UIViewControllerRepresentable {
    let query: QueryIdentity
    let account: AccountRef
    let model: TimelinePageModel
    let renderingID: UUID
    let rows: [TimelineEntryRow]
    let pageState: TimelineState?
    let cacheState: TimelineCacheState
    let isDetailPage: Bool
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
    let extraTopInsetHeight: CGFloat
    let topStatusInsetHeight: CGFloat
    let bottomStatusInsetHeight: CGFloat
    let initialFallbackAnchor: ViewportAnchor?
    let homeStripBridge: HomeStripBridge?
    let scrollRequest: TimelineListScrollRequest?
    let articlePositions: ArticleReadingPositionStore?
    let onBindController: @MainActor (TimelineCollectionViewController?) -> Void
    let onViewportMetricsChanged:
      @MainActor (
        _ normalizedOffset: CGFloat,
        _ rawOffset: CGFloat,
        _ containerWidth: CGFloat,
        _ containerHeight: CGFloat,
        _ visibleHeight: CGFloat,
        _ contentHeight: CGFloat
      ) -> Void
    let onViewportSizeChanged: @MainActor (_ width: CGFloat, _ height: CGFloat) -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void
    let onReadingChromeHiddenChanged: @MainActor (Bool) -> Void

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
        refreshAction: context.environment.refresh,
        extraTopInsetHeight: extraTopInsetHeight,
        topStatusInsetHeight: topStatusInsetHeight,
        bottomStatusInsetHeight: bottomStatusInsetHeight,
        initialFallbackAnchor: initialFallbackAnchor,
        homeStripBridge: homeStripBridge,
        scrollRequest: scrollRequest,
        articlePositions: articlePositions,
        onViewportMetricsChanged: onViewportMetricsChanged,
        onViewportSizeChanged: onViewportSizeChanged,
        onScrollSettled: onScrollSettled,
        onVisibleEntriesChanged: onVisibleEntriesChanged,
        onAtTopChanged: onAtTopChanged,
        onReadingChromeHiddenChanged: onReadingChromeHiddenChanged)
    }
  }
#endif

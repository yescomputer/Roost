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
    case row(
      version: UUID,
      focused: Bool,
      revealedPosts: Set<String>,
      loads: [LoadDirection: DirectionLoadState],
      canReadEarlier: Bool,
      windowLoading: Bool,
      isPreheated: Bool
    )
    case preheatedFocal(postID: PostIdentity?, revision: UInt64, density: ReadingDensity)
    case deletedPostDetail
    case publishedReplyNotice(PostIdentity)
    case inlineLoading
    case inlineRetry(failure: TimelineFailure, disabled: Bool)
    case detailEmptyReplies(DetailRepliesEmptyState)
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
      listCreationDisabled: Bool
    )
    case appendContinuation(state: DirectionLoadState?, disabled: Bool)
    case laterWindow(disabled: Bool)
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
    let items: [TimelineListItemID]
    let contents: [TimelineListItemID: TimelineListItemContent]
    let signatures: [TimelineListItemID: TimelineListItemSignature]
    let rowVersions: [TimelineListItemID: UUID]
    let dependencies: TimelineHostedCellDependencies
    let environment: TimelineHostedEnvironment
    let refreshAction: RefreshAction?
    let topStatusInsetHeight: CGFloat
    let scrollRequest: TimelineListScrollRequest?
    let hasPendingArticleRestore: @MainActor () -> Bool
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
    let onUserScrollBegan: @MainActor () -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onArticleBlockFrameInContent:
      @MainActor (ArticleScrollScope, String, String, CGRect) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void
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
    let items: [TimelineListItemID]
    let contents: [TimelineListItemID: TimelineListItemContent]
    let signatures: [TimelineListItemID: TimelineListItemSignature]
    let rowVersions: [TimelineListItemID: UUID]
    let dependencies: TimelineHostedCellDependencies
    let rowState: TimelineRowStateStore
    let playbackResumeScope: MediaPlaybackResumeScope
    let articleNavigation: ArticleNavigation
    let pageVisible: Bool
    let inlinePlaybackEnabled: Bool
    let managedConversationRoot: PostIdentity?
    let pollPostRefresh: PollPostRefreshAction
    let replyOrderToken: String
    let topStatusInsetHeight: CGFloat
    let scrollRequest: TimelineListScrollRequest?
    let hasPendingArticleRestore: @MainActor () -> Bool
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
    let onUserScrollBegan: @MainActor () -> Void
    let onScrollSettled: @MainActor () -> Void
    let onVisibleEntriesChanged: @MainActor ([EntryIdentity]) -> Void
    let onArticleBlockFrameInContent:
      @MainActor (ArticleScrollScope, String, String, CGRect) -> Void
    let onAtTopChanged: @MainActor (Bool) -> Void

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
        items: items,
        contents: contents,
        signatures: signatures,
        rowVersions: rowVersions,
        dependencies: dependencies,
        environment: hostedEnvironment,
        refreshAction: context.environment.refresh,
        topStatusInsetHeight: topStatusInsetHeight,
        scrollRequest: scrollRequest,
        hasPendingArticleRestore: hasPendingArticleRestore,
        onViewportMetricsChanged: onViewportMetricsChanged,
        onViewportSizeChanged: onViewportSizeChanged,
        onUserScrollBegan: onUserScrollBegan,
        onScrollSettled: onScrollSettled,
        onVisibleEntriesChanged: onVisibleEntriesChanged,
        onArticleBlockFrameInContent: onArticleBlockFrameInContent,
        onAtTopChanged: onAtTopChanged)
    }
  }
#endif

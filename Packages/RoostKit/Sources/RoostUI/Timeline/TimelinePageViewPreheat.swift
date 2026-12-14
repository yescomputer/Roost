import RoostApplication
import RoostDomain
import RoostIdentity
import SwiftUI

extension TimelinePageView {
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

  @ViewBuilder func detailInlineRecovery(_ failure: TimelineFailure) -> some View {
    VStack(alignment: .leading, spacing: ReadingStyle.columnSpacing) {
      Label(message(failure), systemImage: "exclamationmark.circle")
        .font(.footnote).foregroundStyle(.secondary)
        .accessibilityIdentifier("timeline-failure")
      Button {
        model.load(.refresh)
      } label: {
        Text("Retry").minimumTapTarget()
      }
      .buttonStyle(.bordered)
      .disabled(model.hasActiveLoad || model.cooldown.waiting || !networkSatisfied)
      .accessibilityIdentifier("timeline-retry")
    }
    .padding(.vertical, 16)
    .readingColumn()
  }

  @ViewBuilder func emptyOrPreheatedContent(searchResults: Bool) -> some View {
    if !searchResults, let preheated = preheatedDisplay.post {
      let layout = ReadingLayout(density)
      let contentSpace = contentCoordinateSpace
      VStack(alignment: .leading, spacing: 0) {
        TimelinePostView(
          post: preheated, images: images, environment: environment, expanded: true,
          openMedia: { media, revealed in
            let settings = sensitiveSettings?.settings(for: account)
            guard preheated.mediaAccess(settings: settings, revealed: revealed).isAllowed
            else { return }
            let playbackContext = preheated.id.map {
              playbackResumeScope.context(
                MediaPlaybackPlacement(
                  entry: EntryIdentity(query: query, entryID: $0.postID), child: $0.postID,
                  post: $0))
            }
            presentGallery(
              GalleryItem(
                media: media, owner: account, source: nil,
                collection: preheated.readingMedia, post: preheated.id,
                appearance: preheated.appearance, playbackContext: playbackContext,
                revealed: revealed, access: preheated.mediaAccess(settings: settings)))
          },
          zoomScope: zoomScope, zoomNamespace: zoomNamespace,
          rowStateItem: .focal(query, account)
        )
        .padding(.horizontal, ReadingStyle.pageInset)
        .padding(.top, layout.rowTop)
        .padding(.bottom, layout.rowBottom)
        .frame(maxWidth: ReadingStyle.readingWidth, alignment: .leading)
        .frame(maxWidth: .infinity)
        Divider().frame(maxWidth: ReadingStyle.readingWidth).frame(maxWidth: .infinity)
      }
      .id(TimelineRowRenderingIdentity.focal(query, account))
      .onGeometryChange(
        for: CGFloat.self,
        of: { $0.frame(in: .named(contentSpace)).minY },
        action: { y in
          preheatedFocalContentY = y
          preheatedFocalOffset = max(0, measurements.normalizedScrollOffset - y)
        })
      switch preheatedDisplay {
      case .loading:
        DelayedLoadingIndicator()
      case .recoverableFailure(_, let failure) where Self.canRetry(failure):
        detailInlineRecovery(failure)
      default:
        EmptyView()
      }
    } else {
      TimelineEmptyStateView(
        query: query, pagePhase: pagePhase,
        postDeleted: model.detailDeletedByYou,
        refreshing: pageState?.loads[.refresh].isLoading == true
          || (refreshFailure == nil && model.awaitingRefresh),
        searching: model.isSearchingLoadedPosts, refreshFailure: refreshFailure,
        listDeleted: query.owner.map { listManagement?.deleted.contains($0) == true }
          == true,
        entriesRemain: pageState?.entries.contains {
          if case .item(.cursor) = $0.content { return false }
          return true
        } == true,
        followingCount: followingCount,
        hasFilteredReplies: model.hasFilteredReplies,
        retry: { model.load(.refresh) }, retryDisabled: model.cooldown.waiting,
        createList: createList,
        listCreationDisabled: listCreationDisabled,
        fillsAvailableHeight: query.timeline == .search
          || (!hasRemoteContinuation && pageState?.laterWindow == nil
            && query.timeline != .postInteractions)
      )
    }
  }

  /// Ancestors that arrive above a detail page's focal post push it down, and the reading
  /// position moves the page back so the post stays where the reader saw it. A thread with few
  /// replies below the post is too short to scroll that far, so the page keeps enough room
  /// after the thread for the post to reach the top of the screen, as X does. The room is
  /// measured against the thread's end, not the content's height, so it never feeds on itself.
  func updateDetailTrailingSpace() {
    guard query.timeline == .post else { return }
    var needed: CGFloat = 0
    if let focal = model.focalEntry, let focalY = model.contentPositions[focal], focalY > 1,
      let end = measurements.detailThreadEnd,
      let visible = measurements.scrollRange?.visibleHeight
    {
      let anchorOffset = correction.map { $0.entryID == focal.entryID ? max(0, $0.offset) : 0 } ?? 0
      needed = max(0, CGFloat(visible + anchorOffset) - (end - CGFloat(focalY))).rounded(.up)
    }
    guard abs(needed - detailTrailingSpace) > 1 else { return }
    detailTrailingSpace = needed
  }
}

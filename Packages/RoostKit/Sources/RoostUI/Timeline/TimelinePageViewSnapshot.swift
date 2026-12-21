import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension TimelinePageView {
  /// O(1) lookup of the focal post's expanded Article and its scroll scope so the enclosing page
  /// can host the Article text-size and outline toolbar items in the navigation bar.
  var focalArticleToolbarTarget: (article: ArticlePreview, scope: ArticleScrollScope)? {
    guard query.timeline == .post, let focalPostID = query.owner else { return nil }
    if let focalEntry = model.focalEntry,
      let rowIndex = model.rowIndices[focalEntry],
      rows.indices.contains(rowIndex)
    {
      let row = rows[rowIndex]
      for child in row.children {
        if case .post(let post) = child.content, post.id?.postID == focalPostID,
          let article = post.article, article.body != nil
        {
          return (
            article,
            ArticleScrollScope(
              owner: post.owner, post: post.id, entry: row.id, child: child.id)
          )
        }
      }
    }
    if let preheated = preheatedDisplay.post, let article = preheated.article, article.body != nil {
      return (
        article,
        ArticleScrollScope(owner: preheated.owner, post: preheated.id, entry: nil, child: nil)
      )
    }
    return nil
  }

  func enqueueScrollRequest(_ kind: TimelineListScrollRequest.Kind) {
    measurements.nextScrollRequestSequence &+= 1
    scrollRequest = TimelineListScrollRequest(
      sequence: measurements.nextScrollRequestSequence, kind: kind)
  }
}

#if canImport(UIKit)
  extension TimelinePageView {
    func collectionTimelineContent(renderingID: UUID) -> some View {
      let isLocalSearch = supportsLocalSearch && model.isSearchingLoadedPosts
      let currentRows: [TimelineEntryRow] = {
        guard showsRows else { return [] }
        if isLocalSearch { return model.rows }
        let baseRows = supportsLocalSearch ? model.localSearchRows : model.rows
        if profilePostSort == .popular {
          return pageFacts.popularRows ?? baseRows
        }
        if query.timeline == .home {
          return model.feedUpdates.project(baseRows)
        }
        return baseRows
      }()
      let (built, snapshotVersion) = resolveListSnapshot(
        rows: currentRows, renderingID: renderingID, isLocalSearch: isLocalSearch)
      let replyOrderToken =
        "\(query.sort)-\(readingPreferences?.disabledKeys.contains(.replySort) == true)"
      let activeZoomScope = isLocalSearch ? localResultZoomScope : zoomScope
      let activePlaybackScope = isLocalSearch ? localPlaybackResumeScope : playbackResumeScope
      let activeRowState = isLocalSearch ? model.localSearchRowState : model.rowState
      let dependencies = TimelineHostedCellDependencies(
        query: query,
        account: account,
        model: model,
        renderingID: renderingID,
        images: images,
        mediaEnvironment: environment,
        zoomScope: activeZoomScope,
        onReveal: { revealed.insert($0) },
        onOpenMedia: { post, media, zoomOrigin, placement, isRevealed in
          let settings = sensitiveSettings?.settings(for: account)
          guard post.mediaAccess(settings: settings, revealed: isRevealed).isAllowed else {
            return
          }
          presentGallery(
            GalleryItem(
              media: media, owner: account, zoomOrigin: zoomOrigin, collection: post.readingMedia,
              post: post.id, appearance: post.appearance,
              playbackContext: placement.map { activePlaybackScope.context($0) },
              revealed: isRevealed, access: post.mediaAccess(settings: settings)))
        },
        onOpenPreheatedMedia: { preheated, media, zoomOrigin, isRevealed in
          let settings = sensitiveSettings?.settings(for: account)
          guard preheated.mediaAccess(settings: settings, revealed: isRevealed).isAllowed else {
            return
          }
          let playbackContext = preheated.id.map {
            playbackResumeScope.context(
              MediaPlaybackPlacement(
                entry: EntryIdentity(query: query, entryID: $0.postID), child: $0.postID,
                post: $0))
          }
          presentGallery(
            GalleryItem(
              media: media, owner: account, zoomOrigin: zoomOrigin,
              collection: preheated.readingMedia,
              post: preheated.id, appearance: preheated.appearance,
              playbackContext: playbackContext, revealed: isRevealed,
              access: preheated.mediaAccess(settings: settings)))
        },
        onOpenPublishedReply: { reply in
          openRoute?.open(.post(reply))
        },
        onRetryRefresh: {
          model.retryRefresh()
        },
        onLoadOlder: {
          if model.renderingID == renderingID, model.owns(query: query, account: account) {
            model.load(.append)
          }
        },
        onLoadEarlierWindow: {
          model.loadWindow()
        },
        onLoadLaterWindow: {
          model.loadWindow(later: true)
        },
        onRecordStackDepth: { label in
          recordTimelineStackDepth(label)
        }
      )

      let active = onScreen && exposureEnabled && scenePhase == .active
      let currentArticleNavigation = articleNavigation()
      let dismissesKeyboard =
        supportsLocalSearch || query.timeline == .search || query.timeline == .communitySearch
        || query.timeline == .bookmarks
      let supportsChrome = ReadingChromeState.supports(query)
      let chromeEnabled = supportsChrome && exposureIsActive && !reduceMotion && !isLocalSearch

      // Keep the representable's `.ignoresSafeArea()` inside a safe-area-respecting `ZStack` so
      // `TimelineNewPostsOverlay` stays above the bottom tab bar, safe area, keyboard, and bottom
      // notice banners while the `UICollectionView` still extends behind system bars.
      return ZStack {
        TimelineCollectionRepresentable(
          snapshotVersion: snapshotVersion,
          query: query,
          account: account,
          model: model,
          renderingID: renderingID,
          rows: currentRows,
          pageState: pageState,
          cacheState: model.cacheState,
          isDetailPage: query.timeline == .post,
          isPageVisible: onScreen && pageVisible,
          isPageActive: active,
          isLocalSearch: isLocalSearch,
          localSearchText: model.localSearchText,
          profilePostSort: isLocalSearch ? .latest : profilePostSort,
          dismissesKeyboardInteractively: dismissesKeyboard,
          usesHardTopScrollEdge: keyboardDepth == 0 && dynamicType.isAccessibilitySize,
          supportsReadingChrome: supportsChrome,
          readingChromeEnabled: chromeEnabled,
          readingChromeMode: chromeMode,
          readingChromeResetSequence: measurements.nextChromeResetSequence,
          surface: measurements.surface,
          items: built.items,
          itemModes: built.itemModes,
          contents: built.contents,
          signatures: built.signatures,
          rowVersions: built.rowVersions,
          sectionControlsContent: built.hasStickySectionControls ? sectionControlsContent : nil,
          sectionControlsToken: built.hasStickySectionControls ? sectionControlsToken : nil,
          stickyAfterItemID: built.stickyAfterItemID,
          namesEntity: Self.namesEntity(query),
          entityHeaderItemID: built.entityHeaderItemID,
          dependencies: dependencies,
          rowState: activeRowState,
          playbackResumeScope: activePlaybackScope,
          articleNavigation: currentArticleNavigation,
          pageVisible: pageVisible,
          inlinePlaybackEnabled: onScreen && exposureIsActive,
          managedConversationRoot: managementRoot,
          pollPostRefresh: PollPostRefreshAction(reader: reader, owner: account),
          replyOrderToken: replyOrderToken,
          bottomFloatingInsetHeight: bottomNewPostsBarHeight,
          initialFallbackAnchor: initialFallbackAnchor,
          homeActiveListBridge: homeActiveListBridge,
          scrollRequest: scrollRequest,
          articlePositions: articlePositions,
          galleryItem: mediaItem,
          onGalleryDismissed: { dismissedID in
            handleGalleryDismissed(dismissedID)
          },
          onBindController: { controller in
            measurements.collectionController = controller
          },
          onViewportSizeChanged: { _, height in
            guard model.owns(query: query, account: account), model.renderingID == renderingID
            else { return }
            measurements.containerHeight = height
          },
          onScrollSettled: {
            guard model.owns(query: query, account: account), model.renderingID == renderingID
            else { return }
            model.saveViewport()
          },
          onVisibleEntriesChanged: { entries in
            guard onScreen, exposureEnabled, model.owns(query: query, account: account),
              model.renderingID == renderingID
            else { return }
            model.visibleEntries(entries, renderingID: renderingID)
            if query.timeline == .notifications {
              let nextVisible = entries.map(\.entryID)
              if visibleNotifications != nextVisible {
                visibleNotifications = nextVisible
                recordViewedNotifications()
              }
            }
          },
          onAtTopChanged: { nextAtTop in
            if atTop != nextAtTop { atTop = nextAtTop }
          },
          onReadingChromeHiddenChanged: { hidden in
            guard onScreen, exposureEnabled else { return }
            if measurements.surface.chromeHidden != hidden {
              measurements.surface.chromeHidden = hidden
              syncReadingChrome(animated: !reduceMotion)
            }
          }
        )
        .ignoresSafeArea()
        .accessibilityHidden(!pageVisible)
      }
    }

    func articleNavigation() -> ArticleNavigation {
      let forwarder = measurements.articleNavigationForwarder ?? ArticleNavigation.Forwarder()
      measurements.articleNavigationForwarder = forwarder
      let controller = measurements.collectionController
      let reduceMotion = self.reduceMotion
      forwarder.scroll = { [weak controller] target in
        controller?.scrollToArticleAnchor(target, animated: !reduceMotion)
      }
      return ArticleNavigation(forwarder: forwarder)
    }

    func collectionNavigationLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .environment(\.timelinePageVisible, pageVisible)
        .onChange(of: pageVisible) {
          if !pageVisible { homeReselection.reset() }
        }
        .onChange(of: topRequest) {
          guard topRequest != nil, keyboardDepth == 0, onScreen, exposureEnabled,
            scenePhase == .active, model.owns(query: query, account: account)
          else { return }
          let controller = measurements.collectionController
          let command = HomeReselectionCommand.resolve(
            state: &homeReselection,
            mode: readingPreferences?.homeReselection ?? .topThenRefresh,
            isHomeRoot: homeRoot,
            atTop: controller?.isAtTopForReselection ?? atTop,
            animating: controller?.isAnimatingProgrammaticScroll ?? false,
            anchor: model.currentViewport,
            reduceMotion: reduceMotion)
          switch command {
          case .none:
            break
          case .scrollToTop(let animated, let clearNewPosts, let refreshLatest):
            resetReadingChrome()
            if clearNewPosts { model.clearNewPostNotice() }
            // At the top, the refresh shows as a pull would; from further down the scroll to
            // the newest posts is what shows.
            if refreshLatest, controller?.isAtTopForReselection ?? atTop, let controller {
              controller.refreshVisibly { [model] in
                await model.refresh(showLatest: manualRefreshShowsLatest)
              }
            } else {
              enqueueScrollRequest(.top(animated: animated))
              if refreshLatest { model.load(.refresh, showLatest: manualRefreshShowsLatest) }
            }
          case .restoreAnchor(let anchor):
            resetReadingChrome()
            enqueueScrollRequest(.anchor(anchor))
          }
        }
    }

    private func resolveListSnapshot(
      rows: [TimelineEntryRow], renderingID: UUID, isLocalSearch: Bool
    ) -> (BuiltListSnapshot, UInt64) {
      let sensitiveMedia = sensitiveSettings?.settings(for: account)
      let orphanedFeedback: [FeedbackState] =
        (!isLocalSearch && query.timeline == .home && query.sort == "ranked")
        ? (feedback?.orphaned(
          query: query, generation: pageState?.generation, entries: pageState?.entries ?? []) ?? [])
        : []
      let preheated = rows.isEmpty && !isLocalSearch ? preheatedDisplay : .none
      let publishedReply: PostIdentity? =
        query.timeline == .post && !rows.isEmpty
        ? postManagementUpdates?.publishedReply(
          for: query, owner: account,
          isVisible: { Self.containsAvailablePost($0, in: rows) })
        : nil
      let canManageList =
        !isLocalSearch
        && (listHeader.map { listManagement?.canManage($0, owner: account) == true } ?? false)
      let canCache = ownerHeaderContent == nil || ownerHeaderToken != nil
      let key = TimelineSnapshotBuildKey(
        query: query, account: account, renderingID: renderingID, isLocalSearch: isLocalSearch,
        showsRows: showsRows, model: model, rowCount: rows.count,
        hasSectionControls: sectionControlsContent != nil, mediaGrid: mediaGrid,
        isAccessibilitySize: dynamicType.isAccessibilitySize, sensitiveMedia: sensitiveMedia,
        orphanedFeedback: orphanedFeedback, showsLoadedSearch: showsLoadedSearch,
        hasOwnerHeader: ownerHeaderContent != nil, ownerHeaderToken: ownerHeaderToken,
        preheated: preheated, density: density, networkSatisfied: networkSatisfied,
        pagePhase: pagePhase, refreshFailure: refreshFailure, pageState: pageState,
        listDeleted: listDeleted, canManageList: canManageList, followingCount: followingCount,
        hasCreateList: createList != nil, listCreationDisabled: listCreationDisabled,
        emptyAvailableHeight:
          rows.isEmpty ? Int(max(200, measurements.containerHeight).rounded()) : 0,
        publishedReply: publishedReply, revealed: revealed, profilePostSort: profilePostSort,
        ownerPostCount: ownerPostCount)
      if canCache, let cached = measurements.cachedListSnapshot, cached.key == key {
        return (cached.built, cached.version)
      }
      let built = buildListSnapshot(
        rows: rows, renderingID: renderingID, isLocalSearch: isLocalSearch)
      measurements.nextListSnapshotVersion &+= 1
      let version = max(1, measurements.nextListSnapshotVersion)
      measurements.cachedListSnapshot =
        canCache ? TimelineCachedListSnapshot(key: key, built: built, version: version) : nil
      return (built, version)
    }

    private func isOwnerHeaderRow(_ row: TimelineEntryRow) -> (isHeader: Bool, isCommunity: Bool) {
      for child in row.children {
        switch child.content {
        case .user(let user):
          if query.timeline == .user && user.id.userID == query.owner { return (true, false) }
          if query.timeline == .userName, let name = user.username, let owner = query.owner,
            name.caseInsensitiveCompare(owner) == .orderedSame
          {
            return (true, false)
          }
        case .list(let list):
          if query.timeline == .list && list.id == query.owner { return (true, false) }
        case .community(let community):
          if query.timeline == .community && community.id == query.owner { return (true, true) }
        default:
          break
        }
      }
      return (false, false)
    }

    private func buildListSnapshot(
      rows: [TimelineEntryRow], renderingID: UUID, isLocalSearch: Bool
    ) -> BuiltListSnapshot {
      var result = BuiltListSnapshot()
      let availableHeight = max(200, measurements.containerHeight)

      if model.detailDeletedByYou {
        let id = TimelineListItemID.deletedPostDetail
        result.items = [id]
        result.contents[id] = .deletedPostDetail
        result.signatures[id] = .deletedPostDetail
        return result
      }

      result.hasStickySectionControls = !isLocalSearch && sectionControlsContent != nil
      let useMediaGrid = !isLocalSearch && mediaGrid && !dynamicType.isAccessibilitySize
      let sensitiveMedia = sensitiveSettings?.settings(for: account)

      if !isLocalSearch, query.timeline == .home, query.sort == "ranked", let feedback {
        let orphaned = feedback.orphaned(
          query: query, generation: pageState?.generation, entries: pageState?.entries ?? [])
        for feedbackState in orphaned {
          let id = TimelineListItemID.retainedFeedback(feedbackState.position)
          result.items.append(id)
          result.contents[id] = .retainedFeedback(feedbackState.position)
          result.signatures[id] = .retainedFeedback(feedbackState)
        }
      }

      if isLocalSearch {
        if query.timeline == .community {
          if let community = Self.firstCommunity(in: model.localSearchRows) {
            result.items.append(.localSearchCommunityHeader)
            result.contents[.localSearchCommunityHeader] = .localSearchCommunityHeader(
              .init(community: community, readStartedAt: pageState?.lastRefresh?.startedAt))
            result.signatures[.localSearchCommunityHeader] = .localSearchCommunityHeader(
              community: community)
          }
          if showsLoadedSearch {
            result.items.append(.communityLocalSearchControls)
            result.contents[.communityLocalSearchControls] = .communityLocalSearchControls(
              .init(placeholder: localSearchPlaceholder, scope: localSearchScope))
            result.signatures[.communityLocalSearchControls] = .communityLocalSearchControls
          }
        }
        let headerID = TimelineListItemID.localSearchHeader
        result.items.append(headerID)
        result.contents[headerID] = .localSearchHeader(
          .init(
            timeline: query.timeline,
            matchingCount: model.matchingLocalPostCount,
            loadedCount: model.loadedLocalPostCount))
        result.signatures[headerID] = .localSearchHeader(
          timeline: query.timeline,
          matchingCount: model.matchingLocalPostCount,
          loadedCount: model.loadedLocalPostCount)
      } else if !model.containsOwnerHeader {
        if let ownerHeaderContent {
          result.items.append(.ownerHeader)
          result.contents[.ownerHeader] = .ownerHeader(ownerHeaderContent)
          result.signatures[.ownerHeader] = .ownerHeader(token: ownerHeaderToken)
          result.stickyAfterItemID = .ownerHeader
          if Self.namesEntity(query) {
            result.entityHeaderItemID = .ownerHeader
          }
        }
      }

      if rows.isEmpty {
        if !isLocalSearch, let preheated = preheatedDisplay.post {
          if let split = TimelineArticleSplitPlan.resolvePreheated(
            post: preheated, query: query, account: account),
            let article = preheated.article,
            let body = article.body
          {
            let renderCache = measurements.articleRenderCache
            renderCache.prepare(for: article)
            let rowStateItem = TimelineRowStateKey.Item.focal(query, account)
            for segment in split.segments {
              let id = segment.itemID
              result.items.append(id)
              switch segment {
              case .header:
                result.contents[id] = .preheatedFocal(
                  .init(post: preheated, density: density, section: .articleHeader))
                result.signatures[id] = .preheatedFocal(
                  postID: preheated.id, revision: preheated.revision, density: density,
                  section: .articleHeader)
              case .block(_, let blockIndex, _):
                let block = body.blocks[blockIndex]
                let rendered = renderCache.renderedText(for: block, articleID: article.id)
                result.contents[id] = .articleBlock(
                  .init(
                    post: preheated, block: block, rendered: rendered, focused: false,
                    entry: nil, child: nil, rowStateItem: rowStateItem))
                result.signatures[id] = .articleBlock(
                  postID: preheated.id, revision: preheated.revision, block: block, focused: false,
                  isPreheated: true)
              case .tail:
                result.contents[id] = .preheatedFocal(
                  .init(post: preheated, density: density, section: .articleTail))
                result.signatures[id] = .preheatedFocal(
                  postID: preheated.id, revision: preheated.revision, density: density,
                  section: .articleTail)
              }
            }
          } else {
            let focalID = TimelineListItemID.row(.focal(query, account))
            result.items.append(focalID)
            result.contents[focalID] = .preheatedFocal(
              .init(post: preheated, density: density, section: .full))
            result.signatures[focalID] = .preheatedFocal(
              postID: preheated.id, revision: preheated.revision, density: density, section: .full)
          }
          switch preheatedDisplay {
          case .loading:
            result.items.append(.inlineLoading)
            result.contents[.inlineLoading] = .inlineLoading
            result.signatures[.inlineLoading] = .inlineLoading
          case .recoverableFailure(_, let failure) where Self.canRetry(failure):
            let disabled = model.hasActiveLoad || model.cooldown.waiting || !networkSatisfied
            result.items.append(.inlineRetry)
            result.contents[.inlineRetry] = .inlineRetry(
              .init(failure: failure, disabled: disabled))
            result.signatures[.inlineRetry] = .inlineRetry(failure: failure, disabled: disabled)
          default:
            break
          }
        } else if pagePhase != .opening,
          let status = loadedFilterStatus(isLocalSearch: isLocalSearch, empty: true)
        {
          result.items.append(.loadedFilterStatus)
          result.contents[.loadedFilterStatus] = .loadedFilterStatus(status)
          result.signatures[.loadedFilterStatus] = .loadedFilterStatus(status)
        } else {
          let id = TimelineListItemID.emptyState
          let refreshing =
            pageState?.loads[.refresh].isLoading == true
            || (refreshFailure == nil && model.awaitingRefresh)
          let listDeleted =
            query.owner.map { listManagement?.deleted.contains($0) == true } == true
          let entriesRemain =
            pageState?.entries.contains {
              if case .item(.cursor) = $0.content { return false }
              return true
            } == true
          // A page with only its section controls above (Explore's categories) still centres
          // its state in the space under them; a header or controls with content of their own
          // keep the state right under that content.
          let hasHeaderAbove =
            result.items.contains(.ownerHeader)
            || result.items.contains(.localSearchCommunityHeader)
            || result.items.contains(.communityLocalSearchControls)
          let fills =
            !hasHeaderAbove
            && (query.timeline == .search
              || (!hasRemoteContinuation && pageState?.laterWindow == nil
                && query.timeline != .postInteractions))
          result.items.append(id)
          result.contents[id] = .emptyState(
            .init(
              query: query, pagePhase: pagePhase, postDeleted: model.detailDeletedByYou,
              refreshing: refreshing, searching: model.isSearchingLoadedPosts,
              refreshFailure: refreshFailure, listDeleted: listDeleted,
              entriesRemain: entriesRemain, followingCount: followingCount,
              hasFilteredReplies: model.hasFilteredReplies,
              retryDisabled: model.cooldown.waiting, createList: createList,
              listCreationDisabled: listCreationDisabled,
              fillsAvailableHeight: fills, minHeight: availableHeight))
          result.signatures[id] = .emptyState(
            phase: pagePhase, postDeleted: model.detailDeletedByYou, refreshing: refreshing,
            searching: model.isSearchingLoadedPosts, refreshFailure: refreshFailure,
            listDeleted: listDeleted, entriesRemain: entriesRemain,
            followingCount: followingCount, hasFilteredReplies: model.hasFilteredReplies,
            retryDisabled: model.cooldown.waiting, listCreationDisabled: listCreationDisabled,
            fillsAvailableHeight: fills)
        }
      } else {
        if !isLocalSearch, offersWindowNavigationFallback {
          let canEarlier = pageState?.earlierWindow != nil
          let loading = model.hasActiveLoad
          result.items.append(.earlierWindowFallback)
          result.contents[.earlierWindowFallback] = .earlierWindowFallback(
            .init(canReadEarlier: canEarlier, isLoading: loading))
          result.signatures[.earlierWindowFallback] = .earlierWindowFallback(
            canReadEarlier: canEarlier, isLoading: loading)
        }
        let publishedReply = postManagementUpdates?.publishedReply(
          for: query, owner: account,
          isVisible: { Self.containsAvailablePost($0, in: rows) })
        var seenIDs: Set<TimelineListItemID> = []
        result.items.reserveCapacity(rows.count + 6)

        for row in rows {
          let renderID = row.renderingIdentity
          let itemID: TimelineListItemID =
            isLocalSearch ? .localSearchRow(renderID) : .row(renderID)
          guard !seenIDs.contains(itemID) else { continue }
          let version =
            row.foldedEntries.isEmpty
            ? model.rowVersion(row.id, original: supportsLocalSearch && !isLocalSearch)
              ?? Self.missingRowVersion
            : model.feedUpdates.version
          let focused = model.focus.entry == row.id
          let hasWindowGap = !isLocalSearch && !row.windowGaps.isEmpty
          let headerMatch: (isHeader: Bool, isCommunity: Bool) =
            isLocalSearch ? (false, false) : isOwnerHeaderRow(row)
          if headerMatch.isHeader {
            if result.stickyAfterItemID == nil {
              result.stickyAfterItemID = itemID
            }
            if Self.namesEntity(query), result.entityHeaderItemID == nil {
              result.entityHeaderItemID = itemID
            }
          }
          let rowIsGridTile =
            useMediaGrid && ProfileMediaGridSection.canTile(row, settings: sensitiveMedia)
          let directions = Set(
            row.children.compactMap { child -> LoadDirection? in
              if case .gap(let direction) = child.content { return direction }
              return nil
            })
          let loads = directions.reduce(into: [LoadDirection: DirectionLoadState]()) {
            $0[$1] = pageState?.loads[$1]
          }
          let revealedPosts: Set<String> =
            revealed.isEmpty
            ? []
            : revealed.intersection(
              row.children.compactMap { child -> String? in
                if case .post(let post) = child.content { return post.id?.postID }
                return nil
              })
          let canReadEarlier = hasWindowGap && pageState?.earlierWindow != nil
          let windowLoading = hasWindowGap && model.hasActiveLoad

          if !isLocalSearch,
            let split = TimelineArticleSplitPlan.resolve(
              row: row, query: query, revealedPosts: revealedPosts),
            let focalChildIndex = split.focalChildIndex,
            case .post(let focalPost) = row.children[focalChildIndex].content,
            let article = focalPost.article,
            let body = article.body
          {
            let renderCache = measurements.articleRenderCache
            renderCache.prepare(for: article)
            let focalChild = row.children[focalChildIndex]
            let rowStateItem = TimelineRowStateKey.Item.focal(query, account)
            for segment in split.segments {
              let segID = segment.itemID
              guard seenIDs.insert(segID).inserted else { continue }
              result.items.append(segID)
              switch segment {
              case .header:
                let section = TimelineRowSection.articleHeader(focalChildIndex: focalChildIndex)
                result.contents[segID] = .row(
                  .init(
                    row: row, version: version, focused: focused, revealedPosts: revealedPosts,
                    loads: loads, readStartedAt: pageState?.lastRefresh?.startedAt,
                    canReadEarlier: canReadEarlier, windowLoading: windowLoading,
                    showsWindowGaps: true, section: section))
                result.signatures[segID] = .row(
                  version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
                  canReadEarlier: canReadEarlier, windowLoading: windowLoading,
                  showsWindowGaps: true, isPreheated: false, mediaGrid: false, section: section)
                result.rowVersions[segID] = version
              case .block(_, let blockIndex, _):
                let block = body.blocks[blockIndex]
                let rendered = renderCache.renderedText(for: block, articleID: article.id)
                result.contents[segID] = .articleBlock(
                  .init(
                    post: focalPost, block: block, rendered: rendered, focused: focused,
                    entry: row.id, child: focalChild.id, rowStateItem: rowStateItem))
                result.signatures[segID] = .articleBlock(
                  postID: focalPost.id, revision: focalPost.revision, block: block,
                  focused: focused, isPreheated: false)
                result.rowVersions[segID] = version
              case .tail:
                let section = TimelineRowSection.articleTail(focalChildIndex: focalChildIndex)
                result.contents[segID] = .row(
                  .init(
                    row: row, version: version, focused: focused, revealedPosts: revealedPosts,
                    loads: loads, readStartedAt: pageState?.lastRefresh?.startedAt,
                    canReadEarlier: canReadEarlier, windowLoading: windowLoading,
                    showsWindowGaps: true, section: section))
                result.signatures[segID] = .row(
                  version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
                  canReadEarlier: canReadEarlier, windowLoading: windowLoading,
                  showsWindowGaps: true, isPreheated: false, mediaGrid: false, section: section)
                result.rowVersions[segID] = version
              }
            }
          } else {
            guard seenIDs.insert(itemID).inserted else { continue }
            result.items.append(itemID)
            if rowIsGridTile {
              result.itemModes[itemID] = .gridTile
            }
            result.contents[itemID] = .row(
              .init(
                row: row, version: version, focused: focused, revealedPosts: revealedPosts,
                loads: loads, readStartedAt: pageState?.lastRefresh?.startedAt,
                canReadEarlier: canReadEarlier, windowLoading: windowLoading,
                showsWindowGaps: !isLocalSearch, mediaGrid: rowIsGridTile, section: .full))
            result.signatures[itemID] = .row(
              version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
              canReadEarlier: canReadEarlier, windowLoading: windowLoading,
              showsWindowGaps: !isLocalSearch, isPreheated: false, mediaGrid: rowIsGridTile,
              section: .full)
            result.rowVersions[itemID] = version

            if headerMatch.isCommunity, showsLoadedSearch, model.loadedLocalPostCount > 0,
              seenIDs.insert(.communityLocalSearchControls).inserted
            {
              result.items.append(.communityLocalSearchControls)
              result.contents[.communityLocalSearchControls] = .communityLocalSearchControls(
                .init(placeholder: localSearchPlaceholder, scope: localSearchScope))
              result.signatures[.communityLocalSearchControls] = .communityLocalSearchControls
            }
          }

          if query.timeline == .post, let reply = publishedReply,
            row.children.contains(where: {
              if case .post(let post) = $0.content { return post.id?.postID == query.owner }
              return false
            })
          {
            let noticeID = TimelineListItemID.publishedReplyNotice(reply)
            if seenIDs.insert(noticeID).inserted {
              result.items.append(noticeID)
              result.contents[noticeID] = .publishedReplyNotice(reply)
              result.signatures[noticeID] = .publishedReplyNotice(reply)
            }
          }
        }
      }

      // Footer items participating in the same layout.
      if !isLocalSearch, let list = listHeader, let state = pageState {
        let responsePosts = state.entries.contains { !$0.occurrences.isEmpty }
        let otherContent = state.entries.contains { entry in
          switch entry.content {
          case .item(.list(let header)): header.id != list.id
          case .item(.cursor): false
          default: true
          }
        }
        if let empty = ListTimelineEmptyState.resolve(
          list: list, owner: account, fresh: state.lastRefresh?.issues.isEmpty == true,
          loading: model.hasActiveLoad, failed: refreshFailure != nil || pagePhase == .failed,
          incomplete: TimelineContinuation.hasMore(in: state) || state.earlierWindow != nil
            || state.laterWindow != nil,
          visiblePosts: model.containsPost, responsePosts: responsePosts,
          otherContent: otherContent,
          canManage: listManagement?.canManage(list, owner: account) == true
        ) {
          result.items.append(.listEmptyPosts)
          result.contents[.listEmptyPosts] = .listEmptyPosts(
            .init(listID: list.id, empty: empty))
          result.signatures[.listEmptyPosts] = .listEmptyPosts(listID: list.id, empty: empty)
        }
      }

      if query.timeline == .post, !rows.isEmpty, model.cacheState == .entityOnly {
        if pageState?.loads[.refresh].isLoading == true || model.awaitingRefresh {
          result.items.append(.inlineLoading)
          result.contents[.inlineLoading] = .inlineLoading
          result.signatures[.inlineLoading] = .inlineLoading
        } else if let failure = refreshFailure,
          PostDetailPreheatDisplay.isRecoverableFailure(failure), Self.canRetry(failure)
        {
          let disabled = model.hasActiveLoad || model.cooldown.waiting || !networkSatisfied
          result.items.append(.inlineRetry)
          result.contents[.inlineRetry] = .inlineRetry(
            .init(failure: failure, disabled: disabled))
          result.signatures[.inlineRetry] = .inlineRetry(failure: failure, disabled: disabled)
        }
      }

      if query.timeline == .post,
        let empty = pageFacts.detailRepliesEmptyState?.resolve(
          fresh: model.cacheState == .fresh && pageState?.lastRefresh?.issues.isEmpty == true,
          loading: model.hasActiveLoad,
          failed: pageState?.loads.values.contains { if case .failed = $0 { true } else { false } }
            == true,
          incomplete: DetailRepliesEmptyState.hasMore(in: pageState),
          revealed: revealed, hiddenReplies: model.hasFilteredReplies
        )
      {
        result.items.append(.detailEmptyReplies)
        result.contents[.detailEmptyReplies] = .detailEmptyReplies(empty)
        result.signatures[.detailEmptyReplies] = .detailEmptyReplies(empty)
      }

      if !isLocalSearch, [TimelineKind.user, .userName].contains(query.timeline), !rows.isEmpty,
        refreshFailure == nil, pageState?.loads[.refresh].isLoading != true,
        model.containsAvailableProfileOwner, !model.containsPost
      {
        let image = query.child == "media" ? "photo.on.rectangle" : "text.bubble"
        let titleKey = emptySectionTitleSignatureKey
        result.items.append(.profileEmptySection)
        result.contents[.profileEmptySection] = .profileEmptySection(
          .init(title: emptySectionTitle, systemImage: image))
        result.signatures[.profileEmptySection] = .profileEmptySection(
          titleKey: titleKey, systemImage: image)
      }

      if let status = loadedFilterStatus(isLocalSearch: isLocalSearch, empty: false) {
        // A filtered list reads further back in rounds of its own instead of one page at a
        // time; with no matches its status already stands in place of the list.
        if !rows.isEmpty {
          result.items.append(.loadedFilterStatus)
          result.contents[.loadedFilterStatus] = .loadedFilterStatus(status)
          result.signatures[.loadedFilterStatus] = .loadedFilterStatus(status)
        }
      } else if hasRemoteContinuation {
        let state = pageState?.loads[.append]
        let disabled = model.cooldown.waiting
        result.items.append(.appendContinuation)
        result.contents[.appendContinuation] = .appendContinuation(
          .init(state: state, title: Self.appendContinuationTitle(for: query), disabled: disabled))
        result.signatures[.appendContinuation] = .appendContinuation(
          state: state, disabled: disabled)
      } else if pageState?.laterWindow != nil {
        let disabled = model.hasActiveLoad
        result.items.append(.laterWindow)
        result.contents[.laterWindow] = .laterWindow(disabled: disabled)
        result.signatures[.laterWindow] = .laterWindow(disabled: disabled)
      }

      if query.timeline == .postInteractions {
        result.items.append(.postInteractionVisibility)
        result.contents[.postInteractionVisibility] = .postInteractionVisibility
        result.signatures[.postInteractionVisibility] = .postInteractionVisibility
      }

      return result
    }
  }
#endif

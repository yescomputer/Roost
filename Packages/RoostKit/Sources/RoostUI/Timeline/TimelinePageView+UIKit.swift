import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension TimelinePageView {
  /// Static container policy: post detail runs on the UIKit reading list container while all other
  /// timelines remain on the legacy SwiftUI `ScrollView + LazyVStack` until their migration wave.
  nonisolated static func usesUIKitCollectionContainer(for query: QueryIdentity) -> Bool {
    #if canImport(UIKit)
      query.timeline == .post
    #else
      false
    #endif
  }

  var usesUIKitContainer: Bool { Self.usesUIKitCollectionContainer(for: query) }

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

  func enqueueUIKitScrollRequest(_ kind: TimelineListScrollRequest.Kind) {
    measurements.nextUIKitScrollSequence &+= 1
    uiKitScrollRequest = TimelineListScrollRequest(
      sequence: measurements.nextUIKitScrollSequence, kind: kind)
  }
}

#if canImport(UIKit)
  extension TimelinePageView {
    func uiKitTimelineContent(renderingID: UUID) -> some View {
      let currentRows = rows
      let built = buildUIKitListSnapshot(rows: currentRows, renderingID: renderingID)
      let replyOrderToken =
        "\(query.sort)-\(readingPreferences?.disabledKeys.contains(.replySort) == true)"
      let dependencies = TimelineHostedCellDependencies(
        query: query,
        account: account,
        model: model,
        renderingID: renderingID,
        images: images,
        mediaEnvironment: environment,
        zoomScope: zoomScope,
        zoomNamespace: zoomNamespace,
        onReveal: { revealed.insert($0) },
        onOpenMedia: { post, media, source, placement, isRevealed in
          let settings = sensitiveSettings?.settings(for: account)
          guard post.mediaAccess(settings: settings, revealed: isRevealed).isAllowed else {
            return
          }
          presentGallery(
            GalleryItem(
              media: media, owner: account, source: source, collection: post.readingMedia,
              post: post.id, appearance: post.appearance,
              playbackContext: placement.map { playbackResumeScope.context($0) },
              revealed: isRevealed, access: post.mediaAccess(settings: settings)))
        },
        onOpenPreheatedMedia: { preheated, media, isRevealed in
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
              media: media, owner: account, source: nil, collection: preheated.readingMedia,
              post: preheated.id, appearance: preheated.appearance,
              playbackContext: playbackContext, revealed: isRevealed,
              access: preheated.mediaAccess(settings: settings)))
        },
        onOpenPublishedReply: { reply in
          openRoute?.open(.post(reply))
        },
        onRetryRefresh: {
          model.load(.refresh)
        },
        onLoadOlder: {
          if model.renderingID == renderingID, model.owns(query: query, account: account) {
            model.load(.append)
          }
        },
        onLoadLaterWindow: {
          model.loadWindow(later: true)
        },
        onRecordStackDepth: { label in
          recordTimelineStackDepth(label)
        }
      )

      let active = onScreen && exposureEnabled && scenePhase == .active
      let currentArticleNavigation = articleNavigationForUIKit()

      return TimelineCollectionRepresentable(
        query: query,
        account: account,
        model: model,
        renderingID: renderingID,
        rows: currentRows,
        pageState: pageState,
        cacheState: model.cacheState,
        isDetailPage: query.timeline == .post,
        isPageActive: active,
        items: built.items,
        contents: built.contents,
        signatures: built.signatures,
        rowVersions: built.rowVersions,
        dependencies: dependencies,
        rowState: model.rowState,
        playbackResumeScope: playbackResumeScope,
        articleNavigation: currentArticleNavigation,
        pageVisible: pageVisible,
        inlinePlaybackEnabled: onScreen && exposureIsActive,
        managedConversationRoot: managementRoot,
        pollPostRefresh: PollPostRefreshAction(reader: reader, owner: account),
        replyOrderToken: replyOrderToken,
        topStatusInsetHeight: topStatusBarHeight,
        scrollRequest: uiKitScrollRequest,
        articlePositions: articlePositions,
        onBindController: { controller in
          measurements.uiKitController = controller
        },
        onViewportMetricsChanged: {
          normalizedOffset, rawOffset, containerWidth, containerHeight, visibleHeight, contentHeight
          in
          guard model.owns(query: query, account: account), model.renderingID == renderingID
          else { return }
          measurements.containerWidth = containerWidth
          measurements.containerHeight = containerHeight
          measurements.scrollContentHeight = contentHeight
          measurements.scrollRange = ScrollOffsetRange(
            contentHeight: Double(contentHeight), visibleHeight: Double(visibleHeight))
          measurements.normalizedScrollOffset = normalizedOffset
          guard onScreen, exposureEnabled else { return }
          model.recordScrollOffset(
            Double(rawOffset), renderingID: renderingID,
            normalizedOffset: Double(normalizedOffset))
        },
        onViewportSizeChanged: { width, height in
          guard model.owns(query: query, account: account), model.renderingID == renderingID
          else { return }
          measurements.containerWidth = width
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
        },
        onAtTopChanged: { nextAtTop in
          if atTop != nextAtTop { atTop = nextAtTop }
        }
      )
      .ignoresSafeArea()
    }

    func articleNavigationForUIKit() -> ArticleNavigation {
      let forwarder = measurements.articleNavigationForwarder ?? ArticleNavigation.Forwarder()
      measurements.articleNavigationForwarder = forwarder
      let controller = measurements.uiKitController
      let reduceMotion = self.reduceMotion
      forwarder.scroll = { [weak controller] target in
        controller?.scrollToArticleAnchor(target, animated: !reduceMotion)
      }
      return ArticleNavigation(forwarder: forwarder)
    }

    func uiKitNavigationLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .environment(\.timelinePageVisible, pageVisible)
        .onChange(of: topRequest) {
          guard topRequest != nil, keyboardDepth == 0, onScreen, exposureEnabled,
            scenePhase == .active, model.owns(query: query, account: account)
          else { return }
          resetReadingChrome()
          enqueueUIKitScrollRequest(.top(animated: !reduceMotion))
        }
    }

    private struct BuiltUIKitListSnapshot {
      var items: [TimelineListItemID] = []
      var contents: [TimelineListItemID: TimelineListItemContent] = [:]
      var signatures: [TimelineListItemID: TimelineListItemSignature] = [:]
      var rowVersions: [TimelineListItemID: UUID] = [:]
    }

    private func buildUIKitListSnapshot(
      rows: [TimelineEntryRow], renderingID: UUID
    ) -> BuiltUIKitListSnapshot {
      var result = BuiltUIKitListSnapshot()
      let availableHeight = max(200, measurements.containerHeight)

      if model.detailDeletedByYou {
        let id = TimelineListItemID.deletedPostDetail
        result.items = [id]
        result.contents[id] = .deletedPostDetail(minHeight: availableHeight)
        result.signatures[id] = .deletedPostDetail
        return result
      }

      if rows.isEmpty {
        if let preheated = preheatedDisplay.post {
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
          let fills =
            query.timeline == .search
            || (!hasRemoteContinuation && pageState?.laterWindow == nil
              && query.timeline != .postInteractions)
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
            retryDisabled: model.cooldown.waiting, listCreationDisabled: listCreationDisabled)
        }
      } else {
        let publishedReply = postManagementUpdates?.publishedReply(
          for: query, owner: account,
          isVisible: { Self.containsAvailablePost($0, in: rows) })
        var seenIDs: Set<TimelineListItemID> = []
        result.items.reserveCapacity(rows.count + 4)

        for row in rows {
          let renderID = row.renderingIdentity
          let itemID = TimelineListItemID.row(renderID)
          guard !seenIDs.contains(itemID) else { continue }
          let version = model.rowVersion(row.id) ?? UUID()
          let focused = model.focus.entry == row.id
          let hasWindowGap = !row.windowGaps.isEmpty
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

          if let split = TimelineArticleSplitPlan.resolve(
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
                    canReadEarlier: canReadEarlier, windowLoading: windowLoading, section: section))
                result.signatures[segID] = .row(
                  version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
                  canReadEarlier: canReadEarlier, windowLoading: windowLoading, isPreheated: false,
                  section: section)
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
                    canReadEarlier: canReadEarlier, windowLoading: windowLoading, section: section))
                result.signatures[segID] = .row(
                  version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
                  canReadEarlier: canReadEarlier, windowLoading: windowLoading, isPreheated: false,
                  section: section)
                result.rowVersions[segID] = version
              }
            }
          } else {
            guard seenIDs.insert(itemID).inserted else { continue }
            result.items.append(itemID)
            result.contents[itemID] = .row(
              .init(
                row: row, version: version, focused: focused, revealedPosts: revealedPosts,
                loads: loads, readStartedAt: pageState?.lastRefresh?.startedAt,
                canReadEarlier: canReadEarlier, windowLoading: windowLoading, section: .full))
            result.signatures[itemID] = .row(
              version: version, focused: focused, revealedPosts: revealedPosts, loads: loads,
              canReadEarlier: canReadEarlier, windowLoading: windowLoading, isPreheated: false,
              section: .full)
            result.rowVersions[itemID] = version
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

      if hasRemoteContinuation {
        let state = pageState?.loads[.append]
        let disabled = model.cooldown.waiting
        result.items.append(.appendContinuation)
        result.contents[.appendContinuation] = .appendContinuation(
          .init(state: state, title: "Load older posts", disabled: disabled))
        result.signatures[.appendContinuation] = .appendContinuation(
          state: state, disabled: disabled)
      } else if pageState?.laterWindow != nil {
        let disabled = model.hasActiveLoad
        result.items.append(.laterWindow)
        result.contents[.laterWindow] = .laterWindow(disabled: disabled)
        result.signatures[.laterWindow] = .laterWindow(disabled: disabled)
      }

      return result
    }
  }
#endif

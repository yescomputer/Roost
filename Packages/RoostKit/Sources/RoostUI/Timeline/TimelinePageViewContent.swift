import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension TimelinePageView {
  func timelineRow(_ row: TimelineEntryRow, renderingID: UUID, searchResults: Bool)
    -> some View
  {
    let contentSpace = contentCoordinateSpace
    let hasWindowGap = !searchResults && !row.windowGaps.isEmpty
    let directions = Set(
      row.children.compactMap { child -> LoadDirection? in
        if case .gap(let direction) = child.content { return direction }
        return nil
      })
    let loads = directions.reduce(into: [LoadDirection: DirectionLoadState]()) {
      $0[$1] = pageState?.loads[$1]
    }
    // Most pages reveal nothing; then the row's post IDs need not be collected.
    let revealedPosts =
      revealed.isEmpty
      ? []
      : revealed.intersection(
        row.children.compactMap { child -> String? in
          if case .post(let post) = child.content { return post.id?.postID }
          return nil
        })
    let communityHeader = row.children.contains { child in
      if case .community(let community) = child.content {
        return query.timeline == .community && community.id == query.owner
      }
      return false
    }
    return TimelineRowView(
      row: row,
      version: model.rowVersion(row.id, original: supportsLocalSearch && !searchResults) ?? UUID(),
      focused: model.focus.entry == row.id, query: query, account: account,
      model: model, renderingID: renderingID, images: images, environment: environment,
      scope: searchResults ? localResultZoomScope : zoomScope, zoomNamespace: zoomNamespace,
      revealedPosts: revealedPosts, loads: loads,
      readStartedAt: pageState?.lastRefresh?.startedAt,
      canReadEarlier: hasWindowGap && pageState?.earlierWindow != nil,
      windowLoading: hasWindowGap && model.hasActiveLoad,
      showsWindowGaps: !searchResults,
      sectionControls: placedSectionControls,
      localSearchControls: showsLoadedSearch && communityHeader && model.loadedLocalPostCount > 0
        ? AnyView(localSearchControls) : nil,
      mediaGrid: mediaGrid
        && ProfileMediaGridSection.canTileContents(
          row, settings: sensitiveSettings?.settings(for: account)),
      reveal: { revealed.insert($0) },
      openMedia: { post, media, source, placement, revealed in
        let settings = sensitiveSettings?.settings(for: account)
        guard post.mediaAccess(settings: settings, revealed: revealed).isAllowed else { return }
        presentGallery(
          GalleryItem(
            media: media, owner: account, source: source, collection: post.readingMedia,
            post: post.id, appearance: post.appearance,
            playbackContext: placement.map {
              (searchResults ? localPlaybackResumeScope : playbackResumeScope).context($0)
            },
            revealed: revealed, access: post.mediaAccess(settings: settings)
          ))
      }
    )
    .equatable()
    .environment(
      \.mediaPlaybackResumeScope, searchResults ? localPlaybackResumeScope : playbackResumeScope
    )
    .id(row.renderingIdentity)
    .onGeometryChange(
      for: CGFloat.self, of: { $0.frame(in: .named(contentSpace)).minY },
      action: { y in
        guard !searchResults else { return }
        model.recordContentPosition(row.id, y: y, renderingID: renderingID)
        if row.id == model.focalEntry { updateDetailTrailingSpace() }
        if let target = correction, target.entryID == row.id.entryID {
          correctionContentY = y
          applyCorrectionIfMeasured()
        }
      })
  }
  func timelineContent(renderingID: UUID, searchResults: Bool = false) -> some View {
    let rows = searchResults ? model.rows : rows
    return ScrollView {
      LazyVStack(alignment: .leading, spacing: 0) {
        let _ = recordTimelineStackDepth("TimelinePageView.LazyVStack")
        if model.detailDeletedByYou {
          DeletedPostDetail()
        } else {
          if let feedback, query.timeline == .home, query.sort == "ranked" {
            TimelineRetainedFeedback(
              feedback: feedback, model: model, query: query, account: account)
          }
          if searchResults
            || (!model.containsOwnerHeader
              && (ownerHeaderContent != nil || sectionControlsContent != nil))
          {
            TimelineStage { timelineHeader(rows: rows, searchResults: searchResults) }
          }
          if rows.isEmpty {
            TimelineStage { emptyOrPreheatedContent(searchResults: searchResults) }
          }
          if !searchResults, offersWindowNavigationFallback {
            TimelineWindowGapView(
              canReadEarlier: pageState?.earlierWindow != nil,
              isLoading: model.hasActiveLoad, load: { model.loadWindow() }
            ).readingColumn()
          }
          if mediaGrid {
            ForEach(
              model.mediaSections(rows, settings: sensitiveSettings?.settings(for: account))
            ) { section in
              if section.tiled {
                LazyVGrid(
                  columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4
                ) {
                  ForEach(section.rows, id: \.renderingIdentity) { row in
                    timelineRow(row, renderingID: renderingID, searchResults: searchResults)
                  }
                }.scrollTargetLayout().frame(maxWidth: ReadingStyle.readingWidth)
                  .frame(maxWidth: .infinity)
              } else {
                ForEach(section.rows, id: \.renderingIdentity) { row in
                  timelineRow(row, renderingID: renderingID, searchResults: searchResults)
                }
              }
            }
          } else {
            let displayedRows =
              !searchResults && profilePostSort == .popular
              ? pageFacts.popularRows ?? rows : rows
            // One VStack per row keeps the lazy ForEach on SwiftUI's fast path.
            ForEach(displayedRows, id: \.renderingIdentity) { row in
              VStack(alignment: .leading, spacing: 0) {
                timelineRow(row, renderingID: renderingID, searchResults: searchResults)
                if query.timeline == .post,
                  row.children.contains(where: {
                    if case .post(let post) = $0.content { return post.id?.postID == query.owner }
                    return false
                  })
                {
                  TimelineStage { publishedReplyNotice }
                }
              }
            }
          }
          if listHeader != nil || query.timeline == .post
            || [TimelineKind.user, .userName].contains(query.timeline)
            || hasRemoteContinuation || pageState?.laterWindow != nil
            || query.timeline == .postInteractions
          {
            let contentSpace = contentCoordinateSpace
            TimelineStage { timelineFooter(rows: rows) }
              .onGeometryChange(
                for: CGFloat.self, of: { $0.frame(in: .named(contentSpace)).maxY }
              ) { end in
                guard !searchResults, query.timeline == .post else { return }
                measurements.detailThreadEnd = end
                updateDetailTrailingSpace()
              }
          }
          if !searchResults, query.timeline == .post, detailTrailingSpace > 0 {
            Color.clear.frame(height: detailTrailingSpace).accessibilityHidden(true)
          }
        }

      }
      .coordinateSpace(.named(contentCoordinateSpace))
      .scrollTargetLayout()
      .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
        guard !searchResults, model.owns(query: query, account: account),
          model.renderingID == renderingID
        else { return }
        measurements.scrollContentHeight = height
        applyCorrectionIfMeasured()
        applyArticleRestoreIfNeeded()
      }
    }
    .modifier(TimelineContainerWidthModifier())
    .transformEnvironment(\.postContext) {
      $0.rowState = searchResults ? model.localSearchRowState : model.rowState
    }
  }

  @ViewBuilder func timelineHeader(rows: [TimelineEntryRow], searchResults: Bool)
    -> some View
  {
    if searchResults, query.timeline == .community {
      if let community = Self.firstCommunity(in: model.localSearchRows) {
        CommunityHeaderView(
          community: community, owner: account, readStartedAt: pageState?.lastRefresh?.startedAt
        ).padding(.top, ReadingStyle.rowTop).readingColumn()
      }
      // As in the header's row, the search bar sits inside the page inset.
      localSearchControls.padding(.top, 12).readingColumn()
    }
    if searchResults {
      Group {
        if query.timeline == .bookmarks {
          Text(
            "\(model.matchingLocalPostCount) of \(model.loadedLocalPostCount) loaded bookmarks")
        } else {
          Text(
            "\(model.matchingLocalPostCount) of \(model.loadedLocalPostCount) loaded community posts"
          )
        }
      }
      .font(.caption).foregroundStyle(.secondary).padding(.vertical).readingColumn()
    }
    if !searchResults, !model.containsOwnerHeader {
      ownerHeaderContent?.padding(.top, ReadingStyle.rowTop).readingColumn()
      placedSectionControls?.padding(.vertical).readingColumn()
    }

  }

  @ViewBuilder var publishedReplyNotice: some View {
    if let reply = postManagementUpdates?.publishedReply(
      for: query, owner: account,
      isVisible: { Self.containsAvailablePost($0, in: rows) })
    {
      Button {
        openRoute?.open(.post(reply))
      } label: {
        HStack {
          Text("Your reply was published")
          Spacer(minLength: 0)
          Text("View post")
        }.minimumTapTarget()
      }.readingColumn().accessibilityIdentifier("published-reply-link")
    }
  }

  nonisolated static func firstCommunity(in rows: [TimelineEntryRow]) -> CommunitySummary? {
    for row in rows {
      for child in row.children {
        if case .community(let community) = child.content {
          return community
        }
      }
    }
    return nil
  }

  nonisolated static func containsAvailablePost(
    _ id: PostIdentity, in rows: [TimelineEntryRow]
  ) -> Bool {
    rows.contains { row in
      row.children.contains { child in
        if case .post(let post) = child.content {
          return post.available && post.id == id
        }
        return false
      }
    }
  }

  @ViewBuilder var readingStatus: some View {
    let saved = model.cacheState == .stale || model.cacheState == .entityOnly
    let offline = !networkSatisfied || refreshFailure == .offline
    let hasPreheatedOffline: Bool = {
      if case .recoverableFailure(_, .offline) = preheatedDisplay { true } else { false }
    }()
    let statusFailure = showsInlineDetailRecovery ? nil : refreshFailure
    if !rows.isEmpty || model.isSearchingLoadedPosts || hasPreheatedOffline {
      if let recovery = sessionRecovery, !offline {
        TimelineAuthRecoveryBar(recovery: recovery)
      } else if offline || saved || statusFailure != nil {
        HStack(alignment: .center, spacing: ReadingStyle.columnSpacing) {
          // At regular sizes the statuses share one line in a compact capsule; at
          // accessibility sizes each takes its own lines.
          let statusLayout =
            dynamicType.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 10))
          statusLayout {
            if offline {
              // Offline is the one status that changes what can be done, so it reads at
              // primary contrast instead of as a caption.
              Label {
                Text("Offline")
              } icon: {
                Image(systemName: "wifi.slash").accessibilityHidden(true)
              }
              .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
              .accessibilityIdentifier("timeline-offline")
            } else if let failure = statusFailure {
              Label(message(failure), systemImage: "exclamationmark.circle")
                .accessibilityIdentifier("timeline-failure")
            }
            if saved {
              Label {
                Text("Showing cached content")
              } icon: {
                Image(systemName: "clock").accessibilityHidden(true)
              }
              .accessibilityIdentifier("timeline-saved-content")
            }
          }
          .labelStyle(.titleAndIcon)
          .lineLimit(dynamicType.isAccessibilitySize ? nil : 1)
          .padding(.horizontal, dynamicType.isAccessibilitySize ? 0 : 10)
          .padding(.vertical, dynamicType.isAccessibilitySize ? 0 : 5)
          .background {
            if !dynamicType.isAccessibilitySize {
              Capsule().fill(.quaternary.opacity(0.6))
            }
          }
          Spacer(minLength: 0)
          if let failure = statusFailure, Self.canRetry(failure) {
            Button {
              model.load(.refresh)
            } label: {
              Text("Retry").minimumTapTarget()
            }
            .disabled(
              model.hasActiveLoad || model.cooldown.waiting || !networkSatisfied
            )
            .accessibilityIdentifier("timeline-status-retry")
          }
        }
        .font(.caption).foregroundStyle(.secondary).padding(.horizontal, ReadingStyle.pageInset)
        .padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
        .accessibilityElement(children: .contain).accessibilityIdentifier("timeline-reading-status")
      }
    }
  }
  var readingStatusInputs: TimelineReadingStatusInputs {
    let hasPreheatedOffline: Bool = {
      if case .recoverableFailure(_, .offline) = preheatedDisplay { true } else { false }
    }()
    let statusFailure = showsInlineDetailRecovery ? nil : refreshFailure
    return TimelineReadingStatusInputs(
      hasContent: !rows.isEmpty || model.isSearchingLoadedPosts || hasPreheatedOffline,
      offline: !networkSatisfied || refreshFailure == .offline,
      saved: model.cacheState == .stale || model.cacheState == .entityOnly,
      failed: sessionRecovery != nil || (statusFailure != nil && statusFailure != .offline))
  }
  /// One subtitle modifier for every status. Separate branches gave the page a new identity
  /// whenever "Showing cached content" came or went, such as when a launch refresh finished or the title
  /// hid while scrolling: SwiftUI rebuilt the scroll view, which started at the top without
  /// insets, so the reading position was lost and position corrections read its geometry.
  func readingStatusNavigation<Content: View>(_ content: Content) -> some View {
    content.modifier(
      TimelineReadingStatusNavigation(
        ownsNavigationChrome: ownsNavigationChrome, exposureEnabled: exposureEnabled,
        surface: measurements.surface, inputs: readingStatusInputs,
        supportsChrome: ReadingChromeState.supports(query),
        exposureIsActive: exposureIsActive, reduceMotion: reduceMotion))
  }

  @ViewBuilder func timelineFooter(rows: [TimelineEntryRow]) -> some View {
    if let list = listHeader, let state = pageState {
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
        visiblePosts: model.containsPost, responsePosts: responsePosts, otherContent: otherContent,
        canManage: listManagement?.canManage(list, owner: account) == true
      ) {
        ContentUnavailableView {
          Label("No posts to show", systemImage: "text.bubble")
        } description: {
          switch empty {
          case .addMembers: Text("Add members to see their posts here.")
          case .noPosts: Text("No posts are available in this list.")
          case .filtered: Text("Your filters hide the loaded posts.")
          }
        } actions: {
          if empty == .addMembers {
            NavigationLink(value: AppRoute.listAddMembers(list.id)) {
              Label("Add members", systemImage: "person.crop.circle.badge.plus")
                .frame(minHeight: 44)
            }.buttonStyle(.borderedProminent).accessibilityIdentifier("list-empty-add-members")
          }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("list-empty-posts")
      }
    }
    if query.timeline == .post, !rows.isEmpty, model.cacheState == .entityOnly {
      if pageState?.loads[.refresh].isLoading == true || model.awaitingRefresh {
        DelayedLoadingIndicator()
      } else if let failure = refreshFailure,
        PostDetailPreheatDisplay.isRecoverableFailure(failure), Self.canRetry(failure)
      {
        detailInlineRecovery(failure)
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
      // The replies section under the focused post, so a compact form of the app's empty state.
      InlineEmptyState(
        title: empty == .noReplies ? "No replies yet" : "No replies to show",
        systemImage: empty == .filtered
          ? "line.3.horizontal.decrease.circle" : "bubble.left.and.bubble.right",
        titleIdentifier: "detail-empty-replies"
      ) {
        Group {
          switch empty {
          case .noReplies: EmptyView()
          case .filtered: Text("Your filters hide the loaded replies.")
          case .notReturned: Text("Some replies may be hidden or unavailable to you.")
          case .partial:
            Text("No visible replies in the loaded portion. More results may be available.")
          }
        }.accessibilityIdentifier("detail-replies-range")
      }.readingColumn()
    }
    if [TimelineKind.user, .userName].contains(query.timeline), !rows.isEmpty,
      refreshFailure == nil, pageState?.loads[.refresh].isLoading != true,
      model.containsAvailableProfileOwner, !model.containsPost
    {
      ContentUnavailableView(
        emptySectionTitle,
        systemImage: query.child == "media" ? "photo.on.rectangle" : "text.bubble"
      )
      .accessibilityIdentifier("profile-empty-section")
    }
    if hasRemoteContinuation {
      if query.timeline == .notifications {
        directionControl(.append, title: "Load older notifications").padding(.vertical)
          .readingColumn()
      } else if query.timeline == .bookmarks {
        directionControl(.append, title: "Load more bookmarks").padding(.vertical).readingColumn()
      } else if query.timeline == .userDirectory || query.timeline == .listFollowers
        || query.timeline == .listMembers || (query.timeline == .search && query.child == "user")
        || query.timeline == .communityMembers
        || (query.timeline == .postInteractions && query.child == "reposts")
      {
        directionControl(.append, title: "Load more people").padding(.vertical).readingColumn()
      } else if query.timeline == .userLists || query.timeline == .lists
        || query.timeline == .listDiscovery
      {
        directionControl(.append, title: "Load more lists").padding(.vertical).readingColumn()
      } else if query.timeline == .communities || query.timeline == .communityDiscovery {
        directionControl(.append, title: "Load more communities").padding(.vertical).readingColumn()
      } else {
        directionControl(.append, title: "Load older posts").padding(.vertical).readingColumn()
      }
    } else if pageState?.laterWindow != nil {
      Button("Load later results") { model.loadWindow(later: true) }
        .buttonStyle(.bordered).frame(maxWidth: .infinity).padding(.vertical).readingColumn()
        .disabled(model.hasActiveLoad)
        .accessibilityIdentifier("timeline-later-window")
    }
    if query.timeline == .postInteractions {
      Text(
        "X returns visible results. Private, restricted or unindexed results may be omitted."
      )
      .font(.footnote).foregroundStyle(.secondary).padding(.vertical).readingColumn()
      .accessibilityIdentifier("post-interaction-visibility")
    }
  }

  var offersWindowNavigationFallback: Bool {
    Self.offersWindowNavigationFallback(
      windowWasTrimmed: pageState?.windowWasTrimmed == true, facts: pageFacts)
  }

  nonisolated static func offersWindowNavigationFallback(
    windowWasTrimmed: Bool, facts: TimelinePageFacts
  ) -> Bool {
    windowWasTrimmed && !facts.hasVisibleWindowGap
  }

  var hasRemoteContinuation: Bool {
    pagePhase != .opening && pageState?.loads[.refresh].isLoading != true
      && TimelineContinuation.hasMore(in: pageState)
  }

  var localSearchControls: some View {
    LoadedPostSearchBar(
      model: model, bookmarks: query.timeline == .bookmarks, placeholder: localSearchPlaceholder,
      scope: localSearchScope, focus: $localSearchFocused)
  }

  var emptySectionTitle: LocalizedStringKey {
    if query.child == ProfileSection.media.rawValue { return "No media yet" }
    if query.child == ProfileSection.replies.rawValue { return "No replies yet" }
    if query.child == ProfileSection.reposts.rawValue { return "No reposts yet" }
    if query.child == ProfileSection.articles.rawValue { return "No articles yet" }
    // The header counts posts X did not return here, so the title does not say none exist.
    if (ownerPostCount ?? 0) > 0 { return "No posts to show" }
    return "No posts yet"
  }
  var ownerPostCount: Int? { model.facts.ownerPostCount }

  var keyboardPageActive: Bool {
    model.owns(query: query, account: account) && onScreen && scenePhase == .active
      && exposureEnabled && mediaItem == nil && filters.settled
  }
  func updateKeyboardClaim() {
    guard let tab = keyboardTab else { return }
    keyboard?.update(
      ReadingKeyboardClaim(
        page: zoomScope.id, owner: account, query: query, tab: tab, depth: keyboardDepth,
        enabled: keyboardPageActive, filterRevision: filters.revision, revealed: revealed,
        selectionID: keyboardSelection?.id, selection: keyboardSelection,
        model: model, scope: zoomScope))
  }
  /// Lifecycle belongs to this page's current model, whereas geometry and row events keep
  /// their captured rendering IDs to reject events from old content.
  func synchronizeActivity() {
    guard model.owns(query: query, account: account) else { return }
    let current = model.renderingID
    model.sceneActivity(readIsActive, renderingID: current)
    model.exposureActive(exposureIsActive, renderingID: current)
    updateKeyboardClaim()
  }
  var readIsActive: Bool {
    onScreen && scenePhase == .active && pageVisible
  }
  var exposureIsActive: Bool {
    onScreen && scenePhase == .active && exposureEnabled && mediaItem == nil
  }
  var refreshFailure: TimelineFailure? {
    for direction in [LoadDirection.refresh, .prepend] {
      if case .failed(let error) = pageState?.loads[direction] { return error }
    }
    return nil
  }
  func directionControl(_ direction: LoadDirection, title: LocalizedStringKey) -> some View {
    let generation = model.renderingID
    return TimelineDirectionControl(
      state: pageState?.loads[direction], title: title,
      load: {
        if model.renderingID == generation, model.owns(query: query, account: account) {
          model.load(direction)
        }
      }
    ).disabled(model.cooldown.waiting)
  }
  func presentMediaIfNeeded() {
    guard !handledMedia, let initialMedia else { return }
    let index: Int
    switch initialMedia {
    case .photo(let value), .video(let value): index = value
    }
    guard let focalPostID = Self.routeFocalPostID(query),
      let selection = Self.mediaDeepLinkSelection(
        focalPostID: focalPostID, index: index, rows: rows,
        settings: sensitiveSettings?.settings(for: account))
    else { return }
    presentGallery(
      GalleryItem(
        media: selection.media, owner: account, collection: selection.collection,
        post: selection.post, appearance: selection.appearance,
        playbackContext: selection.playbackPlacement.map { playbackResumeScope.context($0) },
        access: selection.access ?? MediaAccess(warning: nil, isRevealed: false)))
    handledMedia = true
  }

  /// The route names one post; `/photo/N` opens only that post's media.
  nonisolated static func routeFocalPostID(_ query: QueryIdentity) -> PostIdentity? {
    guard query.timeline == .post, let owner = query.owner, !owner.isEmpty else { return nil }
    return PostIdentity(postID: owner)
  }

  /// Select the focal child before any duplicate occurrence, and never fall back to another
  /// post when the focal post's media is missing or masked.
  nonisolated static func mediaDeepLinkSelection(
    focalPostID: PostIdentity?, index: Int, rows: [TimelineEntryRow],
    settings: SensitiveMediaSettings? = nil
  ) -> MediaDeepLinkSelection? {
    guard let focalPostID, index >= 0 else { return nil }
    let children = rows.flatMap { row in row.children.map { (row.id, row.focalChildID, $0) } }
    func post(in child: TimelineChildRow) -> PostRowModel? {
      guard case .post(let post) = child.content,
        post.appearance?.post == focalPostID || (post.appearance == nil && post.id == focalPostID)
      else { return nil }
      return post
    }
    let focalChild = children.first { _, focalID, child in
      focalID == child.id && post(in: child) != nil
    }
    let selected = focalChild ?? children.first { _, _, child in post(in: child) != nil }
    guard let selected, let post = post(in: selected.2),
      post.media.indices.contains(index),
      post.mediaAccess(settings: settings, revealed: false).isAllowed
    else { return nil }
    return MediaDeepLinkSelection(
      post: post.id ?? focalPostID, media: post.media[index], collection: post.media,
      appearance: post.appearance,
      playbackPlacement: MediaPlaybackPlacement(
        entry: selected.0, child: selected.2.id, post: post.id ?? focalPostID),
      access: post.mediaAccess(settings: settings))
  }
  /// Only the page's opening restores the saved position; after that the view moves only
  /// through the effects of new content.
  func restoreIfNeeded() {
    guard !restored, model.cacheState == .fresh || model.cacheState == .stale, !rows.isEmpty
    else { return }
    restored = true
    guard let saved = pageState?.viewport, let anchor = model.projectedAnchor(saved)
    else { return }
    recordTimelineScrollEvent([
      "event": "restore", "anchorOffset": String(anchor.offset),
      "rowVisible": String(model.isVisible(anchor.entryID)),
    ])
    // A page left at its top opens at its top. Lining up the first row instead would scroll past
    // a notice shown above it, such as "Showing cached content", and the row would end up partly hidden
    // once the notice goes.
    if anchor.entryID == rows.first?.id.entryID, anchor.offset <= 0 {
      clearCorrection()
      position.scrollTo(edge: .top)
      return
    }
    if correction == anchor {
      applyCorrectionIfMeasured()
      return
    }
    scroll(to: anchor, onScreen: model.isVisible(anchor.entryID))
  }
  func applyEffect() {
    guard !model.isViewportRetained else { return }
    guard let state = pageState, state.revision != handledEffect else { return }
    handledEffect = state.revision
    guard !model.isSearchingLoadedPosts else { return }
    switch state.effect {
    case .preserve(let anchor):
      let targetAnchor: ViewportAnchor
      if query.timeline == .post, anchor.entryID == model.focalEntry?.entryID,
        anchor.offset == 0, let savedOffset = preheatedFocalOffset, savedOffset > 0
      {
        targetAnchor = ViewportAnchor(entryID: anchor.entryID, offset: Double(savedOffset))
      } else {
        targetAnchor = anchor
      }
      preheatedFocalOffset = nil
      preheatedFocalContentY = nil
      // Loading layout can report transient frames before a saved target settles. Keep the
      // requested anchor through those changes instead of replacing it with an intermediate one.
      if correction != nil {
        applyCorrectionIfMeasured()
      } else {
        scroll(to: targetAnchor, onScreen: model.isVisible(targetAnchor.entryID))
      }
    case .fallback(let anchor):
      preheatedFocalOffset = nil
      preheatedFocalContentY = nil
      if let anchor {
        scroll(to: anchor, onScreen: model.isVisible(anchor.entryID))
      } else {
        clearCorrection()
        position.scrollTo(edge: .top)
      }
    case .none: break
    }
  }
  /// Brings the anchor's row back to where it was on screen. A row already on screen when
  /// content changes above it moves by itself and is corrected from its new frame; asking for
  /// it by identity as well would land after that correction and drop the part of the row
  /// above the screen.
  func scroll(to anchor: ViewportAnchor, onScreen: Bool = false) {
    guard let anchor = model.projectedAnchor(anchor) else { return }
    correction = anchor
    model.setPendingViewportCorrection(anchor, renderingID: model.renderingID)
    measurements.correctionMoves.reset()
    correctionContentY =
      onScreen ? model.visibleContentPosition(anchor.entryID).map { CGFloat($0) } : nil
    if onScreen {
      applyCorrectionIfMeasured()
      return
    }
    position.scrollTo(
      id: model.renderingIdentity(for: EntryIdentity(query: query, entryID: anchor.entryID)),
      anchor: .top)
  }
  func clearCorrection() {
    correction = nil
    model.setPendingViewportCorrection(nil, renderingID: model.renderingID)
  }
  func resetReadingChrome() {
    measurements.readingChrome.reset()
    if measurements.surface.chromeHidden {
      measurements.surface.chromeHidden = false
      syncReadingChrome(animated: false)
    }
  }
  func applyCorrectionIfMeasured() {
    guard onScreen, !model.isViewportRetained, articleTracker.pendingRestore == nil,
      let target = correction, let y = correctionContentY,
      let range = measurements.scrollRange,
      let height = measurements.scrollContentHeight,
      let offset = range.restoring(
        anchorOffset: target.offset, contentY: y, measuredContentHeight: height)
    else { return }
    switch measurements.correctionMoves.step(
      toward: offset, from: measurements.normalizedScrollOffset)
    {
    case .reached:
      model.setPendingViewportCorrection(nil, renderingID: model.renderingID)
      let reachedOffset = Double(measurements.normalizedScrollOffset)
      model.settleViewport(
        ViewportAnchor(entryID: target.entryID, offset: reachedOffset - Double(y)),
        scrollOffset: reachedOffset, renderingID: model.renderingID)
      releaseCorrectionPoint()
    case .requested:
      break
    case .stop:
      recordTimelineScrollEvent([
        "event": "correction-stopped", "scrollToY": String(offset),
        "normalizedOffset": String(describing: measurements.normalizedScrollOffset),
      ])
      clearCorrection()
      releaseCorrectionPoint()
    case .move:
      recordTimelineScrollEvent([
        "event": "correction", "anchorOffset": String(target.offset),
        "contentY": String(describing: y), "visibleHeight": String(range.visibleHeight),
        "lower": String(range.lower), "upper": String(range.upper),
        "contentHeight": String(range.contentHeight),
        "measuredContentHeight": String(describing: height),
        "scrollToY": String(offset),
      ])
      position.scrollTo(y: offset)
    }
    // SwiftUI may apply new insets and lazy height estimates after this point is reached.
    // Retain the target until the person scrolls, another explicit navigation replaces it or
    // its moves run out.
  }
  /// Replaces the point SwiftUI keeps after a move, once the row is in place. Kept, it was
  /// applied again by later layout passes without the top insets, moving the row by the bars'
  /// height. A later change above the row is corrected from the row's new frame instead.
  func releaseCorrectionPoint() {
    guard measurements.correctionMoves.keepsPoint else { return }
    measurements.correctionMoves.released()
    position = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
  }
  /// A page left empty by a failed read can be read again by hand. Unavailable live updates
  /// stay unavailable, and without a network path the page reads again by itself.
  static func canRetry(_ failure: TimelineFailure) -> Bool {
    switch failure {
    case .transport, .decoding, .cancelled, .superseded, .verification, .localThrottle,
      .rateLimited:
      true
    case .unavailable, .offline, .accountAccess: false
    }
  }
  func message(_ failure: TimelineFailure) -> LocalizedStringKey {
    TimelineFailureLabel.key(failure)
  }
}

/// Feedback whose post left the page. Every restore changes the feedback states; reading them
/// here keeps those changes from rebuilding the whole page body.
private struct TimelineRetainedFeedback: View {
  let feedback: TimelineFeedbackModel
  let model: TimelinePageModel
  let query: QueryIdentity
  let account: AccountRef
  var body: some View {
    let state = model.owns(query: query, account: account) ? model.state : nil
    ForEach(
      feedback.orphaned(
        query: query, generation: state?.generation, entries: state?.entries ?? []),
      id: \.position
    ) { state in
      TimelineFeedbackControls(position: state.position, model: feedback)
        .padding().accessibilityIdentifier("feedback-retained-undo")
    }
  }
}

/// Publishes the scroll container's width only when it changes by more than 0.5 pt so rows
/// start with their final column width without invalidating `TimelinePageView`.
private struct TimelineContainerWidthModifier: ViewModifier {
  @State private var containerWidth: CGFloat?
  func body(content: Content) -> some View {
    content
      .transformEnvironment(\.postContext) { $0.timelineContainerWidth = containerWidth }
      .onGeometryChange(
        for: CGFloat.self, of: { $0.size.width },
        action: { measured in
          guard measured.isFinite, measured > 0 else { return }
          if let current = containerWidth, abs(current - measured) <= 0.5 { return }
          containerWidth = measured
        })
  }
}

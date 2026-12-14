import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension TimelinePageView {
  func navigationLifecycle<Content: View>(_ content: Content, renderingID: UUID)
    -> some View
  {
    content
      .accessibilityIdentifier("timeline-page")
      .opacity(model.isSearchingLoadedPosts ? 0 : 1)
      .allowsHitTesting(!model.isSearchingLoadedPosts)
      .accessibilityHidden(model.isSearchingLoadedPosts)
      .environment(\.timelinePageVisible, pageVisible && !model.isSearchingLoadedPosts)
      .coordinateSpace(.named(coordinateSpace))
      .scrollPosition($position)
      .onChange(of: topRequest) {
        // Only the tab's root page, while it is the one on screen.
        guard topRequest != nil, keyboardDepth == 0, onScreen, exposureEnabled,
          scenePhase == .active, model.owns(query: query, account: account)
        else { return }
        resetReadingChrome()
        guard homeRoot else {
          clearCorrection()
          articleTracker.cancelRestore()
          withAnimation(reduceMotion ? nil : .default) {
            if model.isSearchingLoadedPosts {
              localResultPosition.scrollTo(edge: .top)
            } else {
              position.scrollTo(edge: .top)
            }
          }
          return
        }
        switch homeReselection.select(
          mode: readingPreferences?.homeReselection ?? .topThenRefresh,
          atTop: atTop, animating: scrollPhase == .animating, anchor: model.currentViewport)
        {
        case .none: break
        case .top(let refresh):
          clearCorrection()
          articleTracker.cancelRestore()
          model.clearNewPostNotice()
          withAnimation(reduceMotion ? nil : .default) { position.scrollTo(edge: .top) }
          if refresh { model.load(.refresh, showLatest: true) }
        case .restore(let anchor): scroll(to: anchor)
        }
      }
  }

  func searchPresentation<Content: View>(_ content: Content, renderingID: UUID) -> some View {
    readingStatusNavigation(content)
      .overlay(alignment: .top) {
        // Only the overlay's own leaf view observes pinning and bar hiding; the page under it
        // keeps one identity and does not re-evaluate when scrolling toggles them.
        TimelineTopOverlay(
          surface: measurements.surface, model: model, query: query, onScreen: onScreen,
          exposureEnabled: exposureEnabled, exposureIsActive: exposureIsActive,
          keyboardDepth: keyboardDepth, reduceMotion: reduceMotion,
          sectionControlsContent: sectionControlsContent
        ) {
          guard model.consumeNewPosts(renderingID: renderingID) else { return }
          clearCorrection()
          articleTracker.cancelRestore()
          withAnimation(reduceMotion ? nil : .default) { position.scrollTo(edge: .top) }
        }
      }
      .overlay {
        if model.isSearchingLoadedPosts {
          TimelineStage {
            timelineContent(renderingID: renderingID, searchResults: true)
              .scrollPosition($localResultPosition)
              .scrollDismissesKeyboard(.interactively)
              .accessibilityIdentifier(
                query.timeline == .bookmarks
                  ? "bookmark-search-results" : "community-search-results"
              )
              .background(.background)
              .onScrollTargetVisibilityChange(
                idType: TimelineRowRenderingIdentity.self, threshold: 0.01
              ) {
                guard onScreen, exposureEnabled, model.renderingID == renderingID else { return }
                model.visibleEntries(
                  $0.compactMap { model.entryIdentity(for: $0) }, renderingID: renderingID)
              }
          }
        }
      }
      .safeAreaInset(edge: .top, spacing: 0) {
        VStack(spacing: 0) {
          LocalRequestCooldownNotice(cooldown: model.cooldown).readingColumn()
          TimelineReadingStatusBar(
            surface: measurements.surface, inputs: readingStatusInputs,
            supportsChrome: ReadingChromeState.supports(query),
            exposureIsActive: exposureIsActive, reduceMotion: reduceMotion
          ) {
            TimelineStage { readingStatus }
          }
          if query.timeline == .bookmarks, showsLoadedSearch, model.loadedLocalPostCount > 0 {
            TimelineStage { localSearchControls }
          }
          if model.historyWriteFailed || model.cacheWriteFailed {
            VStack(alignment: .leading, spacing: ReadingStyle.componentSpacing) {
              if model.historyWriteFailed { Text("Reading history could not be saved.") }
              if model.cacheWriteFailed {
                if model.cacheSaveResult == .oversized {
                  Text(
                    "This timeline is too large to update its offline copy. You can keep reading online; the previous copy is retained."
                  )
                } else {
                  Text("The offline copy could not be updated.")
                }
              }
            }.font(.footnote).foregroundStyle(.secondary)
              .padding(.horizontal, ReadingStyle.pageInset).padding(.vertical, 12)
              .frame(maxWidth: .infinity, alignment: .leading).background(.bar)
              .accessibilityIdentifier("timeline-save-warning")
          }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
          guard usesUIKitContainer else { return }
          let next = height.isFinite && height > 0.5 ? height : 0
          if abs(topStatusBarHeight - next) > 0.5 {
            topStatusBarHeight = next
          }
        }
      }
      .refreshable {
        let previous = pageState?.lastRefresh?.startedAt
        await model.refresh(showLatest: atTop)
        if refreshFailure == nil, pagePhase == .ready,
          let refreshed = pageState?.lastRefresh?.startedAt, refreshed != previous
        {
          refreshFeedback &+= 1
        }
      }
      .sensoryFeedback(.success, trigger: refreshFeedback)
  }

  func scrollLifecycle<Content: View>(_ content: Content, renderingID: UUID) -> some View {
    content
      .onScrollTargetVisibilityChange(idType: TimelineRowRenderingIdentity.self, threshold: 0.01) {
        observeVisibleEntries(
          $0.compactMap { model.entryIdentity(for: $0) }, renderingID: renderingID)
      }
      .onScrollGeometryChange(
        for: ScrollMetrics.self,
        of: {
          ScrollMetrics(
            offset: $0.contentOffset.y,
            normalizedOffset: $0.contentOffset.y + $0.contentInsets.top,
            nearBottom: Self.isNearBottom($0),
            range: ScrollOffsetRange(
              contentHeight: $0.contentSize.height, visibleHeight: $0.containerSize.height),
            containerWidth: $0.containerSize.width,
            containerHeight: $0.containerSize.height,
            visibleRectHeight: $0.visibleRect.height, bottomInset: $0.contentInsets.bottom
          )
        }
      ) { old, new in
        observeScrollMetrics(old, new, renderingID: renderingID)
      }
      .onScrollGeometryChange(for: Bool.self) {
        Self.namesEntity(query)
          && $0.contentOffset.y + $0.contentInsets.top > Self.entityHeaderHeight
      } action: { _, scrolledOut in
        if measurements.surface.headerScrolledOut != scrolledOut {
          measurements.surface.headerScrolledOut = scrolledOut
        }
      }
      .onScrollPhaseChange { previousPhase, phase, context in
        guard model.owns(query: query, account: account), model.renderingID == renderingID
        else { return }
        scrollPhase = phase
        measurements.readingChrome.scrollPhaseChanged(
          coasting: phase == .decelerating, velocity: context.velocity.map { Double($0.dy) })
        // A fast flick can first arrive as deceleration. Both user-driven phases replace
        // any pending position correction; programmatic animation keeps its anchor.
        if phase == .interacting || phase == .decelerating {
          clearCorrection()
          articleTracker.cancelRestore()
        }
        if onScreen, exposureEnabled, scenePhase == .active,
          measurements.pagination.phaseChanged(
            from: previousPhase, to: phase,
            nearBottom: Self.isNearBottom(context.geometry)),
          model.loadOlderIfAvailable()
        {
          measurements.pagination.didRequest()
        }
        if phase == .idle {
          model.recordScrollOffset(
            context.geometry.contentOffset.y, renderingID: renderingID,
            normalizedOffset: context.geometry.contentOffset.y + context.geometry.contentInsets.top)
          if restored || pageState?.viewport == nil
            || ![TimelineCacheState.fresh, .stale].contains(model.cacheState)
          {
            model.saveViewport()
          }
        }
      }
  }

  func pageLifecycle<Content: View>(_ content: Content, renderingID: UUID) -> some View {
    let base =
      content
      .onChange(of: pageState?.revision) {
        reconcilePreheatedFocalPost()
        applyEffect()
      }
      .onChange(of: model.rowsRevision) {
        reconcilePreheatedFocalPost()
        restoreIfNeeded()
        presentMediaIfNeeded()
      }
      .onChange(of: model.cacheState) {
        reconcilePreheatedFocalPost()
        restoreIfNeeded()
      }
      .onChange(of: model.detailDeletedByYou) { reconcilePreheatedFocalPost() }
      .onChange(of: pagePhase) { reconcilePreheatedFocalPost() }
    let started =
      base
      .task(
        id: Input(
          query: query, account: account, reader: ObjectIdentifier(reader),
          filtersSettled: filters.settled, initialMedia: initialMedia)
      ) {
        startPage()
      }
      .modifier(TimelineNetworkPathSync(model: model, renderingID: renderingID))
      .onChange(of: exposureIsActive) { synchronizeActivity() }
      .onChange(of: readIsActive) { synchronizeActivity() }
      .onChange(of: sessionRecovery == nil) {
        if sessionRecovery == nil, refreshFailure == .accountAccess {
          model.load(.refresh)
        }
      }
    return
      started
      .onAppear {
        appearances += 1
        if exposureEnabled {
          playbackResumeScope.activate()
          localPlaybackResumeScope.activate()
        }
        synchronizeActivity()
        applyCorrectionIfMeasured()
        if articleTracker.prepareForAppear(
          store: articlePositions, owner: account, query: query,
          currentLayout: currentArticleLayoutSignature,
          scrollContentHeight: measurements.scrollContentHeight)
        {
          applyArticleRestoreIfNeeded()
        }
      }
      .environment(\.inlinePlaybackEnabled, onScreen && exposureIsActive)
      .onChange(of: pageVisible) {
        // Leaving the tab or section ends resume points; a transient overlay keeps them.
        if !pageVisible { invalidatePlaybackResume() }
      }
      .onChange(of: exposureEnabled) {
        // The page's own gallery changes exposureIsActive, not this parent-owned gate.
        if exposureEnabled, onScreen {
          playbackResumeScope.activate()
          localPlaybackResumeScope.activate()
        }
      }
      .onDisappear {
        appearances = max(0, appearances - 1)
        // A gallery owns a handoff from this same page. A navigation departure does not.
        if mediaItem == nil {
          articleTracker.prepareForDisappear(
            store: articlePositions, owner: account, query: query)
          invalidatePlaybackResume()
        }
        resetReadingChrome()
        keyboard?.retire(zoomScope.id)
        model.saveViewport()
        synchronizeActivity()
      }
      #if os(iOS)
        .fullScreenCover(item: $mediaItem, onDismiss: restoreGalleryViewport, content: gallery)
      #else
        .sheet(item: $mediaItem, onDismiss: restoreGalleryViewport, content: gallery)
      #endif
  }

  func invalidatePlaybackResume() {
    invalidatePagePlaybackScopes()
  }

  func presentGallery(_ item: GalleryItem) {
    if !model.isSearchingLoadedPosts {
      mediaRenderingID = model.renderingID
      model.retainViewport(renderingID: model.renderingID)
    }
    mediaItem = item
  }
  func restoreGalleryViewport() {
    defer { mediaRenderingID = nil }
    guard let generation = mediaRenderingID,
      model.owns(query: query, account: account),
      let anchor = model.releaseViewport(renderingID: generation)
    else { return }
    handledEffect = pageState?.revision ?? handledEffect
    if usesUIKitContainer {
      enqueueUIKitScrollRequest(.anchor(anchor))
      return
    }
    // A visible row may keep the same content coordinates and emit no geometry change.
    // Reuse its measurement; only ask for the identity when the lazy row is off screen.
    scroll(to: anchor, onScreen: model.isVisible(anchor.entryID))
  }

  func gallery(_ item: GalleryItem) -> some View {
    MediaGalleryView(item: item, images: images, environment: environment)
      .modifier(ReadingZoomDestinationModifier(source: item.source, owner: account))
      .accessibilityIdentifier("gallery-container")
  }

  func observeVisibleEntries(_ entries: [EntryIdentity], renderingID: UUID) {
    guard onScreen, exposureEnabled, model.owns(query: query, account: account),
      model.renderingID == renderingID
    else { return }
    if supportsLocalSearch { localOriginalVisible = entries }
    if !restored, [TimelineCacheState.fresh, .stale].contains(model.cacheState),
      let saved = pageState?.viewport,
      saved.entryID != rows.first?.id.entryID || saved.offset > 0
    {
      model.setPendingViewportCorrection(model.projectedAnchor(saved), renderingID: renderingID)
    }
    if !model.isSearchingLoadedPosts { model.visibleEntries(entries, renderingID: renderingID) }
    if let target = correction, let y = model.visibleContentPosition(target.entryID) {
      correctionContentY = y
      applyCorrectionIfMeasured()
    } else if let target = correction, !entries.isEmpty, !model.isSearchingLoadedPosts,
      measurements.correctionMoves.recover()
    {
      // The correction settled where its row is not on screen. Bring the row back by identity
      // and correct again from the frame it reports once it is laid out.
      correctionContentY = nil
      position.scrollTo(
        id: model.renderingIdentity(for: EntryIdentity(query: query, entryID: target.entryID)),
        anchor: .top)
    }
    if query.timeline == .notifications {
      let nextVisible = entries.map(\.entryID)
      if visibleNotifications != nextVisible {
        visibleNotifications = nextVisible
        recordViewedNotifications()
      }
    }
  }

  /// The section controls in the content, reporting where they sit. While the pinned copy
  /// shows, this one is under it and leaves the controls to that copy.
  var placedSectionControls: AnyView? {
    guard let sectionControlsContent else { return nil }
    let space = contentCoordinateSpace
    let measurements = measurements
    return AnyView(
      TimelinePlacedSectionControls(
        content: sectionControlsContent, surface: measurements.surface, coordinateSpace: space
      ) { top in
        measurements.sectionControlsTop = top
        updateSectionControlsPin()
      })
  }
  func updateSectionControlsPin() {
    let pinned =
      sectionControlsContent != nil
      && measurements.sectionControlsTop.map { measurements.normalizedScrollOffset > $0 } == true
    if measurements.surface.sectionControlsPinned != pinned {
      measurements.surface.sectionControlsPinned = pinned
    }
  }
  func observeScrollMetrics(_ old: ScrollMetrics, _ new: ScrollMetrics, renderingID: UUID) {
    guard model.owns(query: query, account: account), model.renderingID == renderingID else {
      return
    }
    measurements.containerWidth = new.containerWidth
    measurements.containerHeight = new.containerHeight
    measurements.scrollRange = new.range
    guard onScreen, exposureEnabled else { return }
    let nextAtTop = new.normalizedOffset <= 2
    if atTop != nextAtTop { atTop = nextAtTop }
    measurements.readingChrome.observe(
      offset: new.normalizedOffset,
      userScrolling: scrollPhase == .interacting || scrollPhase == .decelerating,
      mode: chromeMode,
      enabled: ReadingChromeState.supports(query) && exposureIsActive && !reduceMotion
        && !model.isSearchingLoadedPosts,
      scrollableDistance: new.range?.upper ?? 0,
      layoutChanged: old.containerHeight != new.containerHeight
        || old.bottomInset != new.bottomInset
        || abs((old.normalizedOffset - old.offset) - (new.normalizedOffset - new.offset)) > 0.5,
      coasting: scrollPhase == .decelerating)
    if measurements.surface.chromeHidden != measurements.readingChrome.hidden {
      measurements.surface.chromeHidden = measurements.readingChrome.hidden
      syncReadingChrome(animated: !reduceMotion)
    }
    model.recordScrollOffset(
      new.offset, renderingID: renderingID, normalizedOffset: new.normalizedOffset)
    measurements.normalizedScrollOffset = new.normalizedOffset
    measurements.correctionMoves.reported()
    updateSectionControlsPin()
    articleTracker.configure(owner: account)
    observeArticleLayoutIfNeeded()
    articleTracker.observeScroll(
      normalizedScrollOffset: new.normalizedOffset, visibleHeight: new.containerHeight)
    applyArticleRestoreIfNeeded()
    recordTimelineScrollEvent(
      [
        "event": "geometry", "offset": String(describing: new.offset),
        "normalizedOffset": String(describing: new.normalizedOffset),
        "topInset": String(describing: new.normalizedOffset - new.offset),
        "lower": String(describing: new.range?.lower),
        "upper": String(describing: new.range?.upper),
        "contentHeight": String(describing: new.range?.contentHeight),
        "visibleHeight": String(describing: new.range?.visibleHeight),
        "containerHeight": String(describing: new.containerHeight),
        "visibleRectHeight": String(describing: new.visibleRectHeight),
        "bottomInset": String(describing: new.bottomInset),
        "measuredContentHeight": String(describing: measurements.scrollContentHeight),
        "pendingAnchorOffset": String(describing: correction?.offset),
      ], syncModel: true)
    applyCorrectionIfMeasured()
    if onScreen, exposureEnabled, scenePhase == .active,
      measurements.pagination.shouldLoadOlder(nearBottom: new.nearBottom, phase: scrollPhase),
      model.loadOlderIfAvailable()
    {
      measurements.pagination.didRequest()
    }
  }

  func startPage() {
    let input = Input(
      query: query, account: account, reader: ObjectIdentifier(reader),
      filtersSettled: filters.settled, initialMedia: initialMedia)
    // A covered page keeps its rows and ScrollPosition: they are also the return zoom
    // sources. Its model is released when SwiftUI removes this page's state entirely.
    if mediaInput == input, model.owns(query: query, account: account), filters.settled {
      synchronizeActivity()
      return
    }
    // Reappearing after another destination must not reopen a dismissed deep-link gallery.
    // A different account or page still drops the previous presentation immediately.
    replacePageInput(input)
    capturePreheatedFocalPost()
    restored = false
    handledEffect = 0
    clearCorrection()
    revealed = []
    homeReselection.reset()
    resetReadingChrome()
    // The page opens once the account's rules are known, so muted posts never flash.
    guard filters.settled else {
      model.stop()
      return
    }
    model.start(
      query: query, account: account, reader: reader, seen: seen,
      exposureActive: exposureIsActive,
      sceneActive: readIsActive,
      filters: filters,
      path: model.path.generation > 0
        ? model.path : NetworkPathState(generation: 0, isSatisfied: networkSatisfied),
      automaticRefresh: automaticRefresh, projection: readingProjection)
    model.useLoadedContentOnly(loadedContentOnly)
    // start replaces the model rendering ID; visibility may have arrived before or after
    // this task. Always synchronize lifecycle activity against the current model instance.
    synchronizeActivity()
    // Cached list and community headers act directly; a bookmark search always reads.
    if query.timeline == .bookmarks && query.child == "search" { model.reload() }
  }

  func replacePageInput(_ input: Input) {
    if mediaInput != input {
      if let old = mediaInput,
        old.account != account || old.query != query || old.reader != input.reader
      {
        resetPageScopes()
        measurements.surface.sectionControlsPinned = false
        measurements.surface.headerScrolledOut = false
        // The new query may restore its own saved anchor once its page arrives. Until
        // then it starts at the top, without carrying the previous query's scroll target.
        var initialPosition = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
        initialPosition.scrollTo(edge: .top)
        position = initialPosition
        measurements.scrollRange = nil
        measurements.scrollContentHeight = nil
        measurements.containerWidth = 0
        measurements.containerHeight = 0
        measurements.normalizedScrollOffset = 0
        articleTracker.reset()
        articleTracker.configure(owner: account)
        pendingArticleIDScroll = nil
        uiKitScrollRequest = nil
        topStatusBarHeight = 0
        correctionContentY = nil
        retainedPreheatedPost = nil
        localOriginalVisible = []
        localResultPosition = ScrollPosition(idType: TimelineRowRenderingIdentity.self)
        scrollPhase = .idle
        atTop = true
      }
      let samePost =
        mediaInput.map {
          $0.account == input.account && $0.query.timeline == .post
            && input.query.timeline == .post
            && $0.query.owner == input.query.owner && $0.initialMedia == input.initialMedia
        } == true
      mediaRenderingID = nil
      mediaItem = nil
      if !samePost { handledMedia = false }
      mediaInput = input
    }
  }

  func capturePreheatedFocalPost() {
    guard query.timeline == .post, let focalID = query.owner,
      let coordinator = postDetailPreheat,
      let snapshot = coordinator.snapshot(for: PostIdentity(postID: focalID), owner: account)
    else { return }
    retainedPreheatedPost = (snapshot, coordinator.invalidationRevision)
  }

  func reconcilePreheatedFocalPost() {
    guard query.timeline == .post else {
      retainedPreheatedPost = nil
      return
    }
    if model.detailDeletedByYou
      || PostDetailPreheatDisplay.isAuthoritativeDetailFailure(refreshFailure)
    {
      retainedPreheatedPost = nil
      if let focalID = query.owner {
        postDetailPreheat?.invalidate(post: PostIdentity(postID: focalID), owner: account)
      }
      return
    }
    if !rows.isEmpty {
      retainedPreheatedPost = nil
      return
    }
    let isRefreshing = pageState?.loads[.refresh].isLoading == true || model.awaitingRefresh
    if pagePhase == .failed
      || (pageState?.lastRefresh != nil && refreshFailure == nil && !isRefreshing)
    {
      retainedPreheatedPost = nil
      return
    }
    if retainedPreheatedPost == nil { capturePreheatedFocalPost() }
  }

}

private struct TimelinePlacedSectionControls: View {
  let content: AnyView
  let surface: TimelineScrollSurfaceState
  let coordinateSpace: Namespace.ID
  let onTopChange: (CGFloat) -> Void
  var body: some View {
    content
      .accessibilityHidden(surface.sectionControlsPinned)
      .onGeometryChange(
        for: CGFloat.self, of: { $0.frame(in: .named(coordinateSpace)).minY },
        action: onTopChange)
  }
}

/// Hosts the pinned section controls and floating new-posts notice in their own observation scope,
/// so toggling `sectionControlsPinned` or `chromeHidden` never re-evaluates `TimelinePageView`.
private struct TimelineTopOverlay: View {
  let surface: TimelineScrollSurfaceState
  let model: TimelinePageModel
  let query: QueryIdentity
  let onScreen: Bool
  let exposureEnabled: Bool
  let exposureIsActive: Bool
  let keyboardDepth: Int
  let reduceMotion: Bool
  let sectionControlsContent: AnyView?
  let jumpToNewPosts: () -> Void

  private var showsNewPostsNotice: Bool {
    guard model.hasNewPosts, onScreen, exposureEnabled, keyboardDepth == 0,
      query.timeline != .post, !model.isSearchingLoadedPosts
    else { return false }
    let titleHidden =
      ReadingChromeState.supports(query) && surface.chromeHidden
      && exposureIsActive && !reduceMotion
    return !titleHidden
  }

  var body: some View {
    VStack(spacing: 0) {
      if let sectionControlsContent, !model.isSearchingLoadedPosts, surface.sectionControlsPinned {
        sectionControlsContent.padding(.vertical, 8).readingColumn()
          .background(.bar)
          .overlay(alignment: .bottom) { Divider() }
      }
      if showsNewPostsNotice {
        Button(action: jumpToNewPosts) {
          Label {
            if model.newPostCount == 1 {
              Text("1 new post")
            } else {
              Text("\(model.newPostCount) new posts")
            }
          } icon: {
            Image(systemName: "arrow.up")
          }
          .font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
          .padding(.horizontal, 14).padding(.vertical, 8)
          // It lies over a post's text, so it is solid in the reader's accent rather than
          // glass: the text under it must not show through its label.
          .background(.tint, in: Capsule())
          .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
          .minimumTapTarget()
        }
        .buttonStyle(.plain).foregroundStyle(.white)
        .accessibilityIdentifier("timeline-new-posts")
        .padding(.horizontal, ReadingStyle.pageInset).padding(.top, 4)
        // SwiftUI exempts `AnyTransition.opacity` from isolation checking; it is immutable.
        .transition(unsafe reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
      }
    }
    .animation(reduceMotion ? nil : .default, value: showsNewPostsNotice)
  }
}

/// Forwards full `NetworkPathState` (including `generation`) to `TimelinePageModel` from its own
/// modifier body so `TimelinePageView.body` only depends on `networkPath.isSatisfied`.
struct TimelineNetworkPathSync: ViewModifier {
  let model: TimelinePageModel
  let renderingID: UUID
  @Environment(\.networkPath) private var networkPath

  func body(content: Content) -> some View {
    content
      .onChange(of: networkPath, initial: true) {
        model.networkPath(networkPath, renderingID: renderingID)
      }
      .onChange(of: renderingID) {
        model.networkPath(networkPath, renderingID: renderingID)
      }
  }
}

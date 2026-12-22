import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

extension TimelinePageView {
  func searchPresentation<Content: View>(_ content: Content, renderingID: UUID) -> some View {
    readingStatusNavigation(content)
      .safeAreaInset(edge: .bottom, spacing: 0) {
        // Only the bar's own leaf view observes bar hiding; the page under it keeps one identity
        // and does not re-evaluate when scrolling toggles it. Measuring its height into
        // `bottomNewPostsBarHeight` reserves real bottom safe-area inset in the collection view.
        TimelineNewPostsOverlay(
          surface: measurements.surface, model: model, query: query, onScreen: onScreen,
          exposureEnabled: exposureEnabled, exposureIsActive: exposureIsActive,
          keyboardDepth: keyboardDepth, reduceMotion: reduceMotion
        ) {
          // Reading far down drops the page's beginning; the list then starts at a window gap,
          // and its top is not the newest post.
          let missesBeginning =
            offersWindowNavigationFallback || model.rows.first?.windowGaps.isEmpty == false
          guard model.consumeNewPosts(renderingID: renderingID) else { return }
          if missesBeginning { model.load(.refresh, showLatest: true) }
          resetReadingChrome()
          enqueueScrollRequest(.top(animated: !reduceMotion))
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
          let next = height.isFinite && height > 0.5 ? height : 0
          if abs(bottomNewPostsBarHeight - next) > 0.5 {
            bottomNewPostsBarHeight = next
          }
        }
      }
      .pageStatusBars(edge: .top) {
        VStack(spacing: 0) {
          LocalRequestCooldownNotice(cooldown: model.cooldown, bar: true)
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
            VStack(spacing: 0) {
              if model.historyWriteFailed {
                PageStatusBar(tone: .failure, Text("Reading history could not be saved."))
              }
              if model.cacheWriteFailed {
                if model.cacheSaveResult == .oversized {
                  PageStatusBar(
                    tone: .failure,
                    Text(
                      "This timeline is too large to update its offline copy. You can keep reading online; the previous copy is retained."
                    ))
                } else {
                  PageStatusBar(tone: .failure, Text("The offline copy could not be updated."))
                }
              }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("timeline-save-warning")
          }
        }
        .animation(
          ReadingStyle.motion(reduced: reduceMotion),
          value: [
            model.cooldown.until != nil, model.historyWriteFailed, model.cacheWriteFailed,
          ]
        )
      }
      // A refresh is silent (D34 ④): the new posts, or the notice of a failure, say how it went.
      .refreshable { await model.refresh(showLatest: manualRefreshShowsLatest) }
  }

  func pageLifecycle<Content: View>(_ content: Content, renderingID: UUID) -> some View {
    let base =
      content
      .onChange(of: pageState?.revision) { reconcilePreheatedFocalPost() }
      .onChange(of: model.rowsRevision) {
        reconcilePreheatedFocalPost()
        presentMediaIfNeeded()
      }
      .onChange(of: model.cacheState) { reconcilePreheatedFocalPost() }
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
          model.retryRefresh()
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
          #if canImport(UIKit)
            measurements.collectionController?.persistCurrentArticleAnchor()
          #endif
          invalidatePlaybackResume()
        }
        resetReadingChrome()
        keyboard?.retire(zoomScope.id)
        model.saveViewport()
        synchronizeActivity()
      }
      #if !os(iOS)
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

  func handleGalleryDismissed(_ dismissedID: UUID) {
    guard mediaItem?.id == dismissedID else { return }
    mediaItem = nil
    restoreGalleryViewport()
  }

  func restoreGalleryViewport() {
    defer { mediaRenderingID = nil }
    guard let generation = mediaRenderingID,
      model.owns(query: query, account: account),
      let anchor = model.releaseViewport(renderingID: generation)
    else { return }
    enqueueScrollRequest(.anchor(anchor))
  }

  #if !os(iOS)
    func gallery(_ item: GalleryItem) -> some View {
      MediaGalleryView(item: item, images: images, environment: environment)
        .accessibilityIdentifier("gallery-container")
    }
  #endif

  func startPage() {
    let input = Input(
      query: query, account: account, reader: ObjectIdentifier(reader),
      filtersSettled: filters.settled, initialMedia: initialMedia)
    // A covered page keeps its rows and collection controller: they are also the return zoom
    // sources. Its model is released when SwiftUI removes this page's state entirely.
    if mediaInput == input, model.owns(query: query, account: account), filters.settled {
      synchronizeActivity()
      return
    }
    // Reappearing after another destination must not reopen a dismissed deep-link gallery.
    // A different account or page still drops the previous presentation immediately.
    replacePageInput(input)
    capturePreheatedFocalPost()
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
    // Cached list and community headers act directly; a bookmark search always reads, and so
    // does a page opened by choosing it (Following's popular order).
    if query.timeline == .bookmarks && query.child == "search" || readsOnOpen { model.reload() }
  }

  func replacePageInput(_ input: Input) {
    if mediaInput != input {
      if let old = mediaInput,
        old.account != account || old.query != query || old.reader != input.reader
      {
        resetPageScopes()
        measurements.surface.sectionControlsPinned = false
        measurements.surface.headerScrolledOut = false
        measurements.containerHeight = 0
        #if canImport(UIKit)
          measurements.cachedListSnapshot = nil
        #endif
        scrollRequest = nil
        bottomNewPostsBarHeight = 0
        retainedPreheatedPost = nil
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

  func resetReadingChrome() {
    measurements.nextChromeResetSequence &+= 1
    #if canImport(UIKit)
      measurements.collectionController?.resetReadingChromeFromPage()
    #endif
    if measurements.surface.chromeHidden {
      measurements.surface.chromeHidden = false
      syncReadingChrome(animated: false)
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
              Label {
                Text(message(failure))
              } icon: {
                Image(systemName: NoticeTone.failure.symbol)
                  .foregroundStyle(NoticeTone.failure.color)
              }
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
          .modifier(ReadingStatusCapsule(enabled: !dynamicType.isAccessibilitySize))
          Spacer(minLength: 0)
          if let failure = statusFailure, Self.canRetry(failure) {
            PageStatusBarButton("Retry", identifier: "timeline-status-retry") {
              model.retryRefresh()
            }
            .disabled(
              model.hasActiveLoad || model.cooldown.waiting || !networkSatisfied
            )
          }
        }
        .font(.footnote).foregroundStyle(.secondary)
        .pageStatusBarLayout()
        .transition(.opacity)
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
      failed: sessionRecovery != nil || (statusFailure != nil && statusFailure != .offline),
      titleShown: navigationTitleShown)
  }

  /// One subtitle modifier for every status so toggling "Showing cached content" never changes the
  /// view identity of the reading page or tears down its collection controller.
  func readingStatusNavigation<Content: View>(_ content: Content) -> some View {
    content.modifier(
      TimelineReadingStatusNavigation(
        ownsNavigationChrome: ownsNavigationChrome, exposureEnabled: exposureEnabled,
        surface: measurements.surface, inputs: readingStatusInputs,
        supportsChrome: ReadingChromeState.supports(query),
        exposureIsActive: exposureIsActive, reduceMotion: reduceMotion))
  }

  var localSearchControls: some View {
    LoadedPostSearchBar(
      model: model, bookmarks: query.timeline == .bookmarks, placeholder: localSearchPlaceholder,
      scope: localSearchScope, focus: $localSearchFocused)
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

  static func appendContinuationTitle(for query: QueryIdentity) -> LocalizedStringKey {
    if query.timeline == .notifications {
      return "Load older notifications"
    }
    if query.timeline == .bookmarks {
      return "Load more bookmarks"
    }
    if Self.isPeopleContinuation(query) {
      return "Load more people"
    }
    if Self.isListContinuation(query) {
      return "Load more lists"
    }
    if query.timeline == .communities || query.timeline == .communityDiscovery {
      return "Load more communities"
    }
    if query.child == ProfileSection.articles.rawValue,
      [.user, .userName].contains(query.timeline)
    {
      return "Load more articles"
    }
    // Explore's sections list trends, stories and posts by X's own order, not by age.
    if query.timeline == .explore || query.timeline == .exploreSegment {
      return "Load more"
    }
    return "Load older posts"
  }

  private nonisolated static func isListContinuation(_ query: QueryIdentity) -> Bool {
    query.timeline == .userLists || query.timeline == .lists || query.timeline == .listDiscovery
      || (query.timeline == .search && query.child == "list")
  }

  private nonisolated static func isPeopleContinuation(_ query: QueryIdentity) -> Bool {
    query.timeline == .userDirectory || query.timeline == .listFollowers
      || query.timeline == .listMembers || (query.timeline == .search && query.child == "user")
      || query.timeline == .communityMembers
      || (query.timeline == .postInteractions && query.child == "reposts")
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

  var emptySectionTitle: LocalizedStringKey {
    // X may answer with an empty page and a next one: nothing is known to be missing yet.
    if hasRemoteContinuation { return "Nothing found so far" }
    if query.child == ProfileSection.media.rawValue { return "No media yet" }
    if query.child == ProfileSection.replies.rawValue { return "No replies yet" }
    if query.child == ProfileSection.reposts.rawValue { return "No reposts yet" }
    if query.child == ProfileSection.articles.rawValue { return "No articles yet" }
    // The header counts posts X did not return here, so the title does not say none exist.
    if (ownerPostCount ?? 0) > 0 { return "No posts to show" }
    return "No posts yet"
  }

  var emptySectionSymbol: String {
    switch query.child.flatMap(ProfileSection.init(rawValue:)) {
    case .media: "photo.on.rectangle"
    case .articles: "doc.richtext"
    default: "text.bubble"
    }
  }

  var emptySectionTitleSignatureKey: String {
    if hasRemoteContinuation { return "more" }
    if query.child == ProfileSection.media.rawValue { return "media" }
    if query.child == ProfileSection.replies.rawValue { return "replies" }
    if query.child == ProfileSection.reposts.rawValue { return "reposts" }
    if query.child == ProfileSection.articles.rawValue { return "articles" }
    return (ownerPostCount ?? 0) > 0 ? "posts-filtered" : "posts-empty"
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
    chromeIsActive && mediaItem == nil
  }
  /// The page's hidden bars stay hidden under the gallery: opening media must not bring them
  /// back and move the list under the zoom that starts from it.
  var chromeIsActive: Bool {
    onScreen && scenePhase == .active && exposureEnabled
  }

  var refreshFailure: TimelineFailure? {
    for direction in [LoadDirection.refresh, .prepend] {
      if case .failed(let error) = pageState?.loads[direction] { return error }
    }
    return nil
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

struct TimelineNewPostsFrameKey: SwiftUI.PreferenceKey {
  nonisolated static let defaultValue: CGRect? = nil
  nonisolated static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
    value = nextValue() ?? value
  }
}

/// Hosts the docked new-posts notice at the bottom edge in its own observation scope, so toggling
/// bar hiding never re-evaluates `TimelinePageView`. Placed in `.safeAreaInset(edge: .bottom)` and
/// forwarded into `additionalSafeAreaInsets.bottom`, it sits strictly above the tab bar, home
/// indicator, keyboard, and bottom `SceneNoticeHost` / topic banners without floating over or
/// intersecting post text, and without shifting the top scroll anchor when it appears.
private struct TimelineNewPostsOverlay: View {
  let surface: TimelineScrollSurfaceState
  let model: TimelinePageModel
  let query: QueryIdentity
  let onScreen: Bool
  let exposureEnabled: Bool
  let exposureIsActive: Bool
  let keyboardDepth: Int
  let reduceMotion: Bool
  let jumpToNewPosts: () -> Void
  @Environment(\.readingServices.preferences) private var preferences
  @Environment(\.postContext.bottomBarClearance) private var clearance

  private var showsNewPostsNotice: Bool {
    guard clearance?.showsNotice != true, model.hasNewPosts, onScreen, exposureEnabled,
      keyboardDepth == 0,
      query.timeline != .post, !model.isSearchingLoadedPosts
    else { return false }
    let titleHidden =
      ReadingChromeState.supports(query) && surface.chromeHidden
      && exposureIsActive && !reduceMotion
    return !titleHidden
  }

  var body: some View {
    VStack(spacing: 0) {
      if showsNewPostsNotice {
        Button {
          // A light tap as the list jumps; played here, since the capsule goes as it is pressed.
          ReadingHaptic.press.play(preferences)
          jumpToNewPosts()
        } label: {
          Label {
            // One text, so a count that grows while the capsule shows rolls to the new number.
            Text("\(model.newPostCount) new posts").rollingCount(model.newPostCount)
          } icon: {
            Image(systemName: "arrow.up")
          }
          .font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
        }
        // A tinted glass capsule floating over the posts, as other fixed controls are; the
        // posts scroll on behind it with no bar of its own.
        .buttonStyle(.glassProminent).controlSize(.large)
        .accessibilityIdentifier("timeline-new-posts")
        .background {
          GeometryReader { proxy in
            Color.clear.preference(
              key: TimelineNewPostsFrameKey.self, value: proxy.frame(in: .global))
          }
        }
        .padding(.horizontal, ReadingStyle.pageInset)
        .padding(.vertical, ReadingStyle.columnSpacing)
        .frame(maxWidth: .infinity)
        // The capsule's glass materializes as it slides in (`glassArrival`), with no fade.
        .transition(ReadingStyle.glassArrival(from: .bottom, reduced: reduceMotion))
      }
    }
    .animation(ReadingStyle.motion(reduced: reduceMotion), value: showsNewPostsNotice)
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

/// At regular sizes the reading statuses share one glass capsule: a fixed label over the
/// content, as `FloatingGlass` describes. At accessibility sizes each takes its own lines.
private struct ReadingStatusCapsule: ViewModifier {
  let enabled: Bool
  func body(content: Content) -> some View {
    if enabled {
      content.padding(.horizontal, ReadingStyle.cardInset).padding(
        .vertical, ReadingStyle.inlineGap
      )
      .floatingTextGlass(in: Capsule())
    } else {
      content
    }
  }
}

import Foundation
import RoostApplication
import RoostDomain
import RoostIdentity
import RoostMedia
import SwiftUI

struct TimelineStage<Content: View>: View {
  @ViewBuilder let content: () -> Content
  var body: some View { content() }
}
struct TimelineEmptyStateView: View {
  @Environment(\.readingAccount.sessionRecovery) private var sessionRecovery
  @Environment(\.openRoute) private var openRoute
  let query: QueryIdentity
  let pagePhase: TimelinePagePhase
  var postDeleted = false
  let refreshing: Bool
  let searching: Bool
  let refreshFailure: TimelineFailure?
  let listDeleted: Bool
  let entriesRemain: Bool
  let followingCount: Int?
  let hasFilteredReplies: Bool
  let retry: () -> Void
  let retryDisabled: Bool
  let createList: (() -> Void)?
  let listCreationDisabled: Bool
  var verticalPadding = true
  var body: some View {
    if verticalPadding {
      content.padding(.vertical, 24)
    } else {
      content
    }
  }
  private var content: some View {
    Group {
      if postDeleted {
        DeletedPostDetail()
      } else if query.timeline == .list,
        listDeleted
      {
        PageState(
          empty: Text("List deleted"), systemImage: "list.bullet",
          description: Text("This list was deleted from X.")
        )
        .accessibilityIdentifier("list-deleted")
      } else if pagePhase == .opening || refreshing {
        if TimelineSkeleton.shows(query.timeline) {
          TimelineSkeleton()
        } else {
          PageState(loading: Text("Loading…"))
        }
      } else if searching {
        if query.timeline == .bookmarks {
          PageState(
            empty: Text("No matching loaded bookmarks"), systemImage: "magnifyingglass",
            description: Text(
              "Try another search or load more bookmarks. This does not search all bookmarks on X."
            ))
        } else {
          PageState(
            empty: Text("No matching loaded community posts"), systemImage: "magnifyingglass",
            description: Text("Try another search or load more posts from this community."))
        }
      } else if let recovery = sessionRecovery,
        refreshFailure != .offline,
        !entriesRemain || refreshFailure == .accountAccess
      {
        TimelineAuthRecoveryView(recovery: recovery)
      } else if refreshFailure == .offline {
        PageState(
          empty: Text("No network connection"), systemImage: "wifi.slash",
          description: Text("This page loads by itself when the network is back.")
        )
        .accessibilityIdentifier("timeline-offline")
      } else if let likesState = PostLikesEmptyState.classify(
        query: query, refreshFailure: refreshFailure, pagePhase: pagePhase,
        entriesRemain: entriesRemain)
      {
        PostLikesEmptyStateView(state: likesState, retry: retry, retryDisabled: retryDisabled)
      } else if pagePhase == .failed || refreshFailure != nil {
        failureContent
      } else if query.timeline == .notifications {
        NotificationsEmptyState(tab: NotificationTab(query: query) ?? .all)
      } else {
        emptyContent
      }
    }
    .frame(maxWidth: .infinity)
    .pageStateFade(
      StateKey(
        postDeleted: postDeleted, listDeleted: listDeleted, opening: pagePhase == .opening,
        failed: pagePhase == .failed,
        refreshing: refreshing, searching: searching, recovers: sessionRecovery != nil,
        failure: refreshFailure, entriesRemain: entriesRemain))
  }
  /// Everything the state above is chosen from.
  nonisolated private struct StateKey: Equatable {
    let postDeleted: Bool
    let listDeleted: Bool
    let opening: Bool
    let failed: Bool
    let refreshing: Bool
    let searching: Bool
    let recovers: Bool
    let failure: TimelineFailure?
    let entriesRemain: Bool
  }
  private var failureContent: some View {
    PageState(
      failure: failureTitle,
      description: refreshFailure.map { Text(message($0)) }
        ?? Text("Try again when this content is available."),
      retry: refreshFailure.flatMap { failure in
        TimelinePageView.canRetry(failure)
          ? RetryAction(disabled: retryDisabled, identifier: "timeline-retry", perform: retry)
          : nil
      })
  }
  private var failureTitle: Text {
    switch query.timeline {
    case .bookmarks: Text("Bookmarks unavailable")
    case .search: Text("Search results unavailable")
    case .user, .userName: Text("Profile unavailable")
    default: Text("Content unavailable")
    }
  }
  @ViewBuilder private var emptyContent: some View {
    if query.timeline == .lists {
      ContentUnavailableView {
        Label("No lists yet", systemImage: "list.bullet")
      } description: {
        Text("Lists you create or follow appear here.")
      } actions: {
        // Following a suggested list is the way forward here; the bar's + also creates one.
        if let openRoute {
          Button("Discover lists") { openRoute.open(.listDiscovery) }
            .emptyStateAction()
            .accessibilityIdentifier("empty-list-discover")
        }
        if let createList {
          Button("Create list", action: createList)
            .quietCapsuleAction().controlSize(.large)
            .disabled(listCreationDisabled).accessibilityIdentifier("empty-list-create")
        }
      }
    } else if query.timeline == .postInteractions {
      PageState(
        empty: Text(
          query.child == "quotes"
            ? String(localized: "No visible quote posts")
            : query.child == "likes"
              ? String(localized: "No visible likes") : String(localized: "No visible reposts")),
        systemImage: query.child == "quotes" ? "quote.bubble" : "person.2",
        description: Text("Only interactions you can view appear here."))
    } else if query.timeline == .search && query.child == "user" {
      PageState(
        empty: Text("No people found"), systemImage: "person.2",
        description: Text("Try a different word or another search filter."))
    } else if query.timeline == .userDirectory || query.timeline == .listFollowers
      || query.timeline == .listMembers
    {
      PageState(empty: Text("No people to show"), systemImage: "person.2")
    } else if query.timeline == .communityMembers {
      PageState(
        empty: Text(
          query.child == "moderators"
            ? String(localized: "No moderators to show") : String(localized: "No people to show")),
        systemImage: "person.2")
    } else if query.timeline == .communityDiscovery {
      PageState(
        empty: Text("No suggested communities"), systemImage: "person.3",
        description: Text("X hasn’t suggested any communities right now."))
    } else if query.timeline == .communitiesFeed || query.timeline == .communitiesExplore {
      PageState(
        empty: Text("No community posts to show"), systemImage: "person.3",
        description: Text(
          query.sort == "trending"
            ? String(localized: "X has no trending posts from your communities right now.")
            : String(localized: "Posts from communities you join appear here.")))
    } else if query.timeline == .communitySearch {
      PageState(
        empty: Text("No results"), systemImage: "magnifyingglass",
        description: Text("X found no posts in this community for that search."))
    } else if query.timeline == .listDiscovery {
      PageState(
        empty: Text("No suggested lists"), systemImage: "list.bullet",
        description: Text("X hasn’t suggested any lists right now."))
    } else if query.timeline == .userLists {
      PageState(
        empty: Text(
          query.child == "memberships"
            ? String(localized: "Not on any lists") : String(localized: "No lists to show")),
        systemImage: "list.bullet",
        description: Text(
          query.child == "memberships"
            ? String(localized: "Lists that include this account appear here.")
            : String(localized: "Lists this account made or follows appear here.")))
    } else if query.timeline == .hiddenReplies {
      PageState(
        empty: Text("No hidden replies to show"), systemImage: "bubble.left",
        description: Text(
          hasFilteredReplies
            ? String(localized: "Your filters hide the loaded replies.")
            : String(localized: "Replies you hide from this post will appear here.")))
    } else if query.timeline == .explore || query.timeline == .exploreSegment {
      PageState(
        empty: Text("Nothing to show"), systemImage: "binoculars",
        description: Text("Try another section or check again later.")
      )
      .accessibilityIdentifier("explore-empty-section")
    } else if entriesRemain {
      PageState(
        empty: Text("Nothing to show"), systemImage: "line.3.horizontal.decrease",
        description: Text("Try refreshing or adjusting your filters."))
    } else if query.timeline == .home, query.sort == "latest" || query.isFollowingPopular,
      followingCount == 0
    {
      PageState(
        empty: Text("Follow people to start reading"), systemImage: "person.badge.plus",
        description: Text("Posts from accounts you follow will appear here. Find people in Search.")
      )
    } else if query.timeline == .bookmarks {
      if query.child == "search" {
        PageState(
          empty: Text("No matching bookmarks"), systemImage: "magnifyingglass",
          description: Text(
            "No matches from X or loaded bookmarks on this device. Change or clear your search to see other bookmarks."
          ))
      } else {
        PageState(
          empty: Text("No bookmarks yet"), systemImage: "bookmark",
          description: Text("Tap the bookmark under a post to keep it here for later."))
      }
    } else if query.timeline == .likes {
      PageState(
        empty: Text("No liked posts yet"), systemImage: "heart",
        description: Text("Posts you like on X appear here."))
    } else if query.timeline == .search {
      PageState(
        empty: Text("No results"), systemImage: "magnifyingglass",
        description: Text("Try a different word or another search filter."))
    } else {
      PageState(
        empty: Text("No posts yet"), systemImage: "text.alignleft",
        description: Text("New posts will appear here. Pull down to refresh."))
    }
  }
  private func message(_ failure: TimelineFailure) -> LocalizedStringKey {
    TimelineFailureLabel.key(failure)
  }
}

/// Each notifications tab names what it collects: Mentions holds only posts that mention you.
private struct NotificationsEmptyState: View {
  let tab: NotificationTab
  var body: some View {
    switch tab {
    case .all:
      PageState(
        empty: Text("No notifications yet"), systemImage: "bell",
        description: Text("Replies, mentions and other activity will appear here."))
    case .mentions:
      PageState(
        empty: Text("No mentions yet"), systemImage: "at",
        description: Text("Posts that mention you will appear here."))
    }
  }
}

private struct TimelineAuthRecoveryView: View {
  let recovery: SessionRecoveryPrompt
  var body: some View {
    ContentUnavailableView {
      Label(
        recovery.title,
        systemImage: recovery.isKeychainLocked
          ? "lock.fill" : "person.crop.circle.badge.exclamationmark")
    } description: {
      VStack(spacing: 4) {
        Text(recovery.reason)
        if !recovery.isKeychainLocked {
          Text("Drafts, history and settings on this device are kept.")
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("timeline-auth-recovery-reason")
    } actions: {
      if recovery.isKeychainLocked {
        Button("Retry", action: recovery.retryUnlock)
          .failureRetryStyle()
          .disabled(recovery.isBusy)
          .accessibilityIdentifier("timeline-recovery-retry")
      } else if recovery.canSignIn {
        Button("Sign in again", action: recovery.signInAgain)
          .buttonStyle(.borderedProminent).controlSize(.large)
          .disabled(recovery.isBusy)
          .accessibilityIdentifier("timeline-recovery-sign-in")
      }
      Button("Switch or manage accounts", action: recovery.manageAccounts)
        .disabled(recovery.isBusy)
        .accessibilityIdentifier("timeline-recovery-manage")
    }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("timeline-auth-recovery")
  }
}

struct TimelineAuthRecoveryBar: View {
  let recovery: SessionRecoveryPrompt
  @Environment(\.dynamicTypeSize) private var dynamicType
  var body: some View {
    let layout =
      dynamicType.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
      : AnyLayout(HStackLayout(alignment: .center, spacing: ReadingStyle.columnSpacing))
    layout {
      Label {
        Text(recovery.reason)
          .font(.footnote)
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      } icon: {
        Image(
          systemName: recovery.isKeychainLocked
            ? "lock.fill" : "person.crop.circle.badge.exclamationmark"
        )
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
      }
      .accessibilityIdentifier("timeline-auth-recovery-reason")
      if !dynamicType.isAccessibilitySize { Spacer(minLength: 0) }
      if recovery.isKeychainLocked {
        Button {
          recovery.retryUnlock()
        } label: {
          Text("Retry")
        }
        .buttonStyle(.borderedProminent)
        .disabled(recovery.isBusy)
        .accessibilityIdentifier("timeline-status-retry")
      } else if recovery.canSignIn {
        Button {
          recovery.signInAgain()
        } label: {
          Text("Sign in again")
        }
        .buttonStyle(.borderedProminent)
        .disabled(recovery.isBusy)
        .accessibilityIdentifier("timeline-status-sign-in")
      }
    }
    // A prominent action in a bar keeps the bar's height: the small size, not a 44 pt capsule.
    .controlSize(.small)
    .pageStatusBarLayout()
    .transition(.opacity)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("timeline-reading-status")
  }
}

extension EnvironmentValues {
  @Entry var timelineFilters: TimelineFilters = .none
}
extension View {
  /// A plain-styled link row answers taps across its whole width, not only on its text.
  func fullWidthTapTarget() -> some View {
    frame(maxWidth: .infinity, minHeight: ReadingStyle.minimumTap, alignment: .leading)
      .contentShape(Rectangle())
  }
}
extension Optional where Wrapped == DirectionLoadState {
  var isLoading: Bool { if case .loading = self { true } else { false } }
}

@MainActor final class TimelineScrollMeasurements {
  /// Scroll-driven UI surface flags read only by leaf overlays/modifiers, never `TimelinePageView.body`.
  let surface = TimelineScrollSurfaceState()
  var containerHeight: CGFloat = 0
  // Scroll bookkeeping that nothing draws. Kept here instead of in view state so updates
  // never redraw the page.
  var atTop = true
  var visibleNotifications: [String] = []
  var nextScrollRequestSequence: UInt64 = 0
  var nextChromeResetSequence: UInt64 = 0
  #if canImport(UIKit)
    weak var collectionController: TimelineCollectionViewController?
    var cachedListSnapshot: TimelineCachedListSnapshot?
    var nextListSnapshotVersion: UInt64 = 0
  #endif
  /// Weak handle to the forwarder owned by the page's `articleNavigation` environment value so
  /// closures capturing the page do not retain `TimelineScrollMeasurements` in a cycle.
  weak var articleNavigationForwarder: ArticleNavigation.Forwarder?
  /// Caches rendered `AttributedString` and CJK detection per Article block across snapshot rebuilds.
  let articleRenderCache = ArticleBlockRenderCache()
}

extension TimelinePageView {
  var atTop: Bool {
    get { measurements.atTop }
    nonmutating set { measurements.atTop = newValue }
  }
  var visibleNotifications: [String] {
    get { measurements.visibleNotifications }
    nonmutating set { measurements.visibleNotifications = newValue }
  }
}

struct TimelineNavigationSubtitleKey: SwiftUI.PreferenceKey {
  nonisolated static let defaultValue = false
  nonisolated static func reduce(value: inout Bool, nextValue: () -> Bool) {
    value = value || nextValue()
  }
}

/// The name of the profile or list a page shows once its header has scrolled away.
struct EntityNavigationTitleKey: SwiftUI.PreferenceKey {
  nonisolated static let defaultValue: String? = nil
  nonisolated static func reduce(value: inout String?, nextValue: () -> String?) {
    value = value ?? nextValue()
  }
}

/// A page's kind as its title, or the profile's or list's name once its header is out of view.
/// The title changes in place, so the page keeps its identity and scroll position.
struct EntityNavigationTitle: ViewModifier {
  let fallback: LocalizedStringKey
  @State private var name: String?
  func body(content: Content) -> some View {
    content
      .onPreferenceChange(EntityNavigationTitleKey.self) { name = $0 }
      .navigationTitle(name.map { Text(verbatim: $0) } ?? Text(fallback))
  }
}

extension View {
  func entityNavigationTitle(_ fallback: LocalizedStringKey) -> some View {
    modifier(EntityNavigationTitle(fallback: fallback))
  }
}

struct TimelineTypeFilterMenuContent: View {
  let query: QueryIdentity
  let account: AccountRef
  @Environment(\.readingServices.preferences) private var readingPreferences
  private var hiddenPostTypes: Set<TimelinePostType> {
    readingPreferences?.hiddenPostTypes(for: query, owner: account) ?? []
  }
  private var canSetPostTypes: Bool {
    readingPreferences?.canWrite(.timelineContentFilters, owner: account) == true
  }
  private func postTypeBinding(_ type: TimelinePostType) -> Binding<Bool> {
    Binding(
      get: { hiddenPostTypes.contains(type) },
      set: { hidden in
        var types = hiddenPostTypes
        if hidden { types.insert(type) } else { types.remove(type) }
        readingPreferences?.setHiddenPostTypes(types, for: query, owner: account)
      })
  }
  var body: some View {
    // Every item of the menu has a symbol, as its last action does; a hidden type shows the
    // system's check beside it.
    Section("Hide in this timeline") {
      Toggle("Reposts", systemImage: "arrow.2.squarepath", isOn: postTypeBinding(.reposts))
      Toggle("Replies", systemImage: "bubble.left", isOn: postTypeBinding(.replies))
      Toggle("Quotes", systemImage: "quote.bubble", isOn: postTypeBinding(.quotes))
      if TimelineContentFilters.availableTypes(in: query).contains(.media) {
        Toggle("Posts with media", systemImage: "photo", isOn: postTypeBinding(.media))
      }
    }.disabled(!canSetPostTypes)
    Button("Show all post types", systemImage: "eye") {
      readingPreferences?.setHiddenPostTypes([], for: query, owner: account)
    }.disabled(!canSetPostTypes || hiddenPostTypes.isEmpty)
  }
}

struct StackedTimelineNavigationModifier: ViewModifier {
  let query: QueryIdentity?
  let account: AccountRef
  var titleMenuAction: TimelineTitleMenuAction? = nil
  @State private var showsSavedSubtitle = false
  func body(content: Content) -> some View {
    let withSubtitle =
      content
      .onPreferenceChange(TimelineNavigationSubtitleKey.self) { showsSavedSubtitle = $0 }
      .navigationSubtitle(showsSavedSubtitle ? Text("Showing cached content") : Text(verbatim: ""))
    if let query, TimelineContentFilters.supports(query) {
      withSubtitle.toolbarTitleMenu {
        Group {
          TimelineTypeFilterMenuContent(query: query, account: account)
          if let titleMenuAction {
            Divider()
            Button(
              titleMenuAction.title, systemImage: titleMenuAction.systemImage,
              action: titleMenuAction.perform)
          }
        }.menuItemColors()
      }
    } else {
      withSubtitle
    }
  }
}

extension View {
  func stackedTimelineNavigation(
    query: QueryIdentity?, account: AccountRef, titleMenuAction: TimelineTitleMenuAction? = nil
  ) -> some View {
    modifier(
      StackedTimelineNavigationModifier(
        query: query, account: account, titleMenuAction: titleMenuAction))
  }
}

/// A first load with nothing to show yet: after `ReadingStyle.loadingDelay`, a few still rows
/// shaped like posts fade in for the timeline, so a fast load never flashes them.
struct TimelineSkeleton: View {
  /// Timelines whose rows are posts; directories keep the plain loading indicator.
  nonisolated static func shows(_ timeline: TimelineKind) -> Bool {
    switch timeline {
    case .home, .post, .user, .userPosts, .bookmarks, .list, .community, .topic, .search, .likes,
      .pinned:
      true
    default: false
    }
  }
  private static let lines = [3, 1, 2, 2, 1]
  @Environment(\.readingDisplay.density) private var density
  @Environment(\.readingDisplay.typography) private var typography
  var body: some View {
    VStack(spacing: 0) {
      ForEach(Self.lines.enumerated(), id: \.offset) { _, lines in
        row(lines: lines)
        Divider()
      }
    }
    .loadingReveal()
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text("Loading…"))
    .accessibilityIdentifier("timeline-skeleton")
    // A first read on a slow network says that it is still going on, over the still rows.
    .overlay(alignment: .top) {
      Text("Still loading. The first read can take longer.")
        .font(.footnote).foregroundStyle(.primary)
        .padding(.horizontal, ReadingStyle.cardInset).padding(.vertical, ReadingStyle.inlineGap)
        .floatingTextGlass(in: Capsule())
        .padding(.top, ReadingStyle.columnSpacing)
        .loadingReveal(after: ReadingStyle.slowLoadingDelay)
        .accessibilityIdentifier("timeline-slow-loading")
    }
  }
  /// Laid out as a post row is (D26): the author's line at the name size, the text at the
  /// reader's post size and line spacing, then the actions' height, so the rows that replace
  /// it land where it stood.
  private func row(lines: Int) -> some View {
    let layout = ReadingLayout(density)
    // Redacted shapes only; the words are never shown.
    let text = (0..<lines).map { String(repeating: "word ", count: $0 == lines - 1 ? 4 : 7) }
    return HStack(alignment: .top, spacing: layout.columnSpacing) {
      Circle().fill(.quaternary).frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
      VStack(alignment: .leading, spacing: layout.componentSpacing) {
        Text(verbatim: "Placeholder name @placeholder").font(typography.name).lineLimit(1)
        Text(verbatim: text.joined(separator: "\n")).font(typography.body)
          .readingLineSpacing(cjk: false).lineLimit(lines)
        Color.clear.frame(height: PostRowMetrics.actionBarDefaultHeight)
      }
      .redacted(reason: .placeholder)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.top, layout.rowTop).padding(.bottom, layout.rowBottom)
    .readingColumn()
  }
}

/// A loading spinner below an already-readable focal post; it fades in after
/// `ReadingStyle.loadingDelay`, so fast loads never flash it.
struct DelayedLoadingIndicator: View {
  var identifier: String = "detail-preheat-loading"
  var body: some View {
    InlineState(loading: Text("Loading…"))
      .padding(.vertical, ReadingStyle.rowTop)
      .accessibilityIdentifier(identifier)
      .loadingReveal()
  }
}

/// An empty section on a page that still shows other content, such as the replies under a
/// focused post: the full-page empty state's symbol, title and description, centred, at a
/// section's height, so the page above it stays in view and does not read as empty.
struct InlineEmptyState<Description: View>: View {
  let title: LocalizedStringKey
  let systemImage: String
  let titleIdentifier: String
  @ViewBuilder let description: Description
  var body: some View {
    VStack(spacing: ReadingStyle.componentSpacing) {
      Image(systemName: systemImage).font(.title2).foregroundStyle(.secondary)
        .padding(.bottom, 4).accessibilityHidden(true)
      Text(title).font(.headline).accessibilityIdentifier(titleIdentifier)
      description.font(.footnote).foregroundStyle(.secondary)
    }
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
    .padding(.vertical, 24)
  }
}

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
  var fillsAvailableHeight = true
  var body: some View {
    if fillsAvailableHeight {
      content.containerRelativeFrame(.vertical)
    } else {
      content.padding(.vertical, 24)
    }
  }
  private var content: some View {
    Group {
      if postDeleted {
        DeletedPostDetail()
      } else if query.timeline == .list,
        listDeleted
      {
        ContentUnavailableView(
          "List deleted", systemImage: "list.bullet",
          description: Text("This list was deleted from X.")
        )
        .accessibilityIdentifier("list-deleted")
      } else if pagePhase == .opening || refreshing {
        if TimelineSkeleton.shows(query.timeline) {
          TimelineSkeleton()
        } else {
          ProgressView("Loading…").frame(maxWidth: .infinity).padding(40)
        }
      } else if searching {
        if query.timeline == .bookmarks {
          ContentUnavailableView(
            "No matching loaded bookmarks", systemImage: "magnifyingglass",
            description: Text(
              "Try another search or load more bookmarks. This does not search all bookmarks on X."
            ))
        } else {
          ContentUnavailableView(
            "No matching loaded community posts", systemImage: "magnifyingglass",
            description: Text("Try another search or load more posts from this community."))
        }
      } else if let recovery = sessionRecovery,
        refreshFailure != .offline,
        !entriesRemain || refreshFailure == .accountAccess
      {
        TimelineAuthRecoveryView(recovery: recovery)
      } else if refreshFailure == .offline {
        ContentUnavailableView(
          "No network connection", systemImage: "wifi.slash",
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
        ContentUnavailableView(
          "No notifications yet", systemImage: "bell",
          description: Text("Replies, mentions and other activity will appear here."))
      } else {
        emptyContent
      }
    }.frame(maxWidth: .infinity)
  }
  private var failureContent: some View {
    ContentUnavailableView {
      Label {
        failureTitle
      } icon: {
        Image(systemName: query.timeline == .bookmarks ? "bookmark" : "doc.text")
      }
    } description: {
      if let refreshFailure {
        Text(message(refreshFailure))
      } else {
        Text("Try again when this content is available.")
      }
    } actions: {
      if let refreshFailure, TimelinePageView.canRetry(refreshFailure) {
        Button {
          retry()
        } label: {
          Text("Retry")
        }.failureRetryStyle().disabled(retryDisabled)
          .accessibilityIdentifier("timeline-retry")
      }
    }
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
        if let createList {
          Button("Create list", action: createList)
            .disabled(listCreationDisabled).accessibilityIdentifier("empty-list-create")
        }
      }
    } else if query.timeline == .postInteractions {
      ContentUnavailableView(
        query.child == "quotes"
          ? String(localized: "No visible quote posts")
          : query.child == "likes"
            ? String(localized: "No visible likes") : String(localized: "No visible reposts"),
        systemImage: query.child == "quotes" ? "quote.bubble" : "person.2",
        description: Text("Only interactions you can view appear here."))
    } else if query.timeline == .search && query.child == "user" {
      ContentUnavailableView(
        "No people found", systemImage: "person.2",
        description: Text("Try a different word or another search filter."))
    } else if query.timeline == .userDirectory || query.timeline == .listFollowers
      || query.timeline == .listMembers
    {
      ContentUnavailableView("No people to show", systemImage: "person.2")
    } else if query.timeline == .communityMembers {
      ContentUnavailableView(
        query.child == "moderators"
          ? String(localized: "No moderators to show") : String(localized: "No people to show"),
        systemImage: "person.2")
    } else if query.timeline == .communityDiscovery {
      ContentUnavailableView(
        "No suggested communities", systemImage: "person.3",
        description: Text("X hasn’t suggested any communities right now."))
    } else if query.timeline == .communitiesFeed || query.timeline == .communitiesExplore {
      ContentUnavailableView(
        "No community posts to show", systemImage: "person.3",
        description: Text(
          query.sort == "trending"
            ? String(localized: "X has no trending posts from your communities right now.")
            : String(localized: "Posts from communities you join appear here.")))
    } else if query.timeline == .communitySearch {
      ContentUnavailableView(
        "No results", systemImage: "magnifyingglass",
        description: Text("X found no posts in this community for that search."))
    } else if query.timeline == .listDiscovery {
      ContentUnavailableView(
        "No suggested lists", systemImage: "list.bullet",
        description: Text("X hasn’t suggested any lists right now."))
    } else if query.timeline == .userLists {
      ContentUnavailableView(
        query.child == "memberships"
          ? String(localized: "Not on any lists") : String(localized: "No lists to show"),
        systemImage: "list.bullet",
        description: Text(
          query.child == "memberships"
            ? String(localized: "Lists that include this account appear here.")
            : String(localized: "Lists this account made or follows appear here.")))
    } else if query.timeline == .relationshipDirectory {
      ContentUnavailableView(
        query.child == "blocked"
          ? String(localized: "No blocked accounts to show")
          : String(localized: "No muted accounts to show"),
        systemImage: query.child == "blocked" ? "hand.raised" : "speaker.slash",
        description: Text(
          query.child == "blocked"
            ? String(localized: "Accounts you block on X appear here.")
            : String(localized: "Accounts you mute on X appear here.")))
    } else if query.timeline == .hiddenReplies {
      ContentUnavailableView(
        "No hidden replies to show", systemImage: "bubble.left",
        description: Text(
          hasFilteredReplies
            ? String(localized: "Your filters hide the loaded replies.")
            : String(localized: "Replies you hide from this post will appear here.")))
    } else if query.timeline == .explore || query.timeline == .exploreSegment {
      ContentUnavailableView(
        "Nothing to show", systemImage: "binoculars",
        description: Text("Try another section or check again later.")
      )
      .accessibilityIdentifier("explore-empty-section")
    } else if entriesRemain {
      ContentUnavailableView(
        "Nothing to show", systemImage: "line.3.horizontal.decrease",
        description: Text("Try refreshing or adjusting your filters."))
    } else if query.timeline == .home, query.sort == "latest", followingCount == 0 {
      ContentUnavailableView(
        "Follow people to start reading", systemImage: "person.badge.plus",
        description: Text("Posts from accounts you follow will appear here. Find people in Search.")
      )
    } else if query.timeline == .bookmarks {
      if query.child == "search" {
        ContentUnavailableView(
          "No matching bookmarks", systemImage: "magnifyingglass",
          description: Text("Change or clear your search to see other bookmarks."))
      } else {
        ContentUnavailableView(
          "No bookmarks yet", systemImage: "bookmark",
          description: Text("Tap the bookmark under a post to keep it here for later."))
      }
    } else if query.timeline == .likes {
      ContentUnavailableView(
        "No liked posts yet", systemImage: "heart",
        description: Text("Posts you like on X appear here."))
    } else if query.timeline == .search {
      ContentUnavailableView(
        "No results", systemImage: "magnifyingglass",
        description: Text("Try a different word or another search filter."))
    } else {
      ContentUnavailableView(
        "No posts yet", systemImage: "text.alignleft",
        description: Text("New posts will appear here. Pull down to refresh."))
    }
  }
  private func message(_ failure: TimelineFailure) -> LocalizedStringKey {
    TimelineFailureLabel.key(failure)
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
          .buttonStyle(.borderedProminent)
          .disabled(recovery.isBusy)
          .accessibilityIdentifier("timeline-recovery-retry")
      } else if recovery.canSignIn {
        Button("Sign in again", action: recovery.signInAgain)
          .buttonStyle(.borderedProminent)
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
          Text("Retry").minimumTapTarget()
        }
        .buttonStyle(.borderedProminent).controlSize(.small)
        .disabled(recovery.isBusy)
        .accessibilityIdentifier("timeline-status-retry")
      } else if recovery.canSignIn {
        Button {
          recovery.signInAgain()
        } label: {
          Text("Sign in again").minimumTapTarget()
        }
        .buttonStyle(.borderedProminent).controlSize(.small)
        .disabled(recovery.isBusy)
        .accessibilityIdentifier("timeline-status-sign-in")
      }
    }
    .padding(.horizontal, ReadingStyle.pageInset)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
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
    frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
  }
}
extension Optional where Wrapped == DirectionLoadState {
  var isLoading: Bool { if case .loading = self { true } else { false } }
}

@MainActor final class TimelineScrollMeasurements {
  var pagination = TimelinePaginationTrigger()
  var readingChrome = ReadingChromeState()
  /// Scroll-driven UI surface flags read only by leaf overlays/modifiers, never `TimelinePageView.body`.
  let surface = TimelineScrollSurfaceState()
  var scrollRange: ScrollOffsetRange?
  var scrollContentHeight: CGFloat?
  var containerWidth: CGFloat = 0
  var containerHeight: CGFloat = 0
  var normalizedScrollOffset: CGFloat = 0
  /// Where the section controls sit in the content, once they have been laid out.
  var sectionControlsTop: CGFloat?
  var correctionMoves = ScrollCorrectionMoves()
  /// Where a detail page's thread ends in the content, without the room kept below it.
  var detailThreadEnd: CGFloat?
  // Scroll and restore bookkeeping that nothing draws. Kept here instead of in view state, a
  // change of phase or of the visible rows does not redraw the page.
  var atTop = true
  var scrollPhase = ScrollPhase.idle
  var preheatedFocalContentY: CGFloat?
  var preheatedFocalOffset: CGFloat?
  var visibleNotifications: [String] = []
  var localOriginalVisible: [EntryIdentity] = []
  var correction: ViewportAnchor?
  var correctionContentY: CGFloat?
  var restored = false
  var handledEffect: UInt64 = 0
  /// Weak handle to the forwarder owned by the page's `articleNavigation` environment value so
  /// closures capturing the page do not retain `TimelineScrollMeasurements` in a cycle.
  weak var articleNavigationForwarder: ArticleNavigation.Forwarder?
}

extension TimelinePageView {
  var atTop: Bool {
    get { measurements.atTop }
    nonmutating set { measurements.atTop = newValue }
  }
  var scrollPhase: ScrollPhase {
    get { measurements.scrollPhase }
    nonmutating set { measurements.scrollPhase = newValue }
  }
  var preheatedFocalContentY: CGFloat? {
    get { measurements.preheatedFocalContentY }
    nonmutating set { measurements.preheatedFocalContentY = newValue }
  }
  var preheatedFocalOffset: CGFloat? {
    get { measurements.preheatedFocalOffset }
    nonmutating set { measurements.preheatedFocalOffset = newValue }
  }
  var visibleNotifications: [String] {
    get { measurements.visibleNotifications }
    nonmutating set { measurements.visibleNotifications = newValue }
  }
  var localOriginalVisible: [EntryIdentity] {
    get { measurements.localOriginalVisible }
    nonmutating set { measurements.localOriginalVisible = newValue }
  }
  var correction: ViewportAnchor? {
    get { measurements.correction }
    nonmutating set { measurements.correction = newValue }
  }
  var correctionContentY: CGFloat? {
    get { measurements.correctionContentY }
    nonmutating set { measurements.correctionContentY = newValue }
  }
  var restored: Bool {
    get { measurements.restored }
    nonmutating set { measurements.restored = newValue }
  }
  var handledEffect: UInt64 {
    get { measurements.handledEffect }
    nonmutating set { measurements.handledEffect = newValue }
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
    Section("Hide in this timeline") {
      Toggle("Reposts", isOn: postTypeBinding(.reposts))
      Toggle("Replies", isOn: postTypeBinding(.replies))
      Toggle("Quotes", isOn: postTypeBinding(.quotes))
      if TimelineContentFilters.availableTypes(in: query).contains(.media) {
        Toggle("Posts with media", isOn: postTypeBinding(.media))
      }
    }.disabled(!canSetPostTypes)
    Button("Show all post types") {
      readingPreferences?.setHiddenPostTypes([], for: query, owner: account)
    }.disabled(!canSetPostTypes || hiddenPostTypes.isEmpty)
  }
}

struct StackedTimelineNavigationModifier: ViewModifier {
  let query: QueryIdentity?
  let account: AccountRef
  @State private var showsSavedSubtitle = false
  func body(content: Content) -> some View {
    let base = content.onPreferenceChange(TimelineNavigationSubtitleKey.self) {
      showsSavedSubtitle = $0
    }
    let withSubtitle = applySubtitle(base)
    if let query, TimelineContentFilters.supports(query) {
      withSubtitle.toolbarTitleMenu {
        TimelineTypeFilterMenuContent(query: query, account: account)
      }
    } else {
      withSubtitle
    }
  }
  @ViewBuilder private func applySubtitle<V: View>(_ view: V) -> some View {
    if #available(iOS 26, *) {
      view.navigationSubtitle(
        showsSavedSubtitle ? Text("Showing cached content") : Text(verbatim: ""))
    } else {
      view
    }
  }
}

extension View {
  func stackedTimelineNavigation(query: QueryIdentity?, account: AccountRef) -> some View {
    modifier(StackedTimelineNavigationModifier(query: query, account: account))
  }
}

/// A first load with nothing to show yet: after a short wait, a few still rows shaped like
/// posts stand in for the timeline, so a fast load never flashes them.
struct TimelineSkeleton: View {
  static let delay: Duration = .milliseconds(200)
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
  @State private var shown = false
  @Environment(\.readingDisplay.density) private var density
  var body: some View {
    VStack(spacing: 0) {
      if shown {
        ForEach(Array(Self.lines.enumerated()), id: \.offset) { _, lines in
          row(lines: lines)
          Divider()
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .task {
      do { try await Task.sleep(for: Self.delay) } catch { return }
      shown = true
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Text("Loading…"))
    .accessibilityIdentifier("timeline-skeleton")
  }
  private func row(lines: Int) -> some View {
    let layout = ReadingLayout(density)
    return HStack(alignment: .top, spacing: layout.columnSpacing) {
      Circle().fill(.quaternary).frame(width: ReadingStyle.avatar, height: ReadingStyle.avatar)
      VStack(alignment: .leading, spacing: layout.componentSpacing) {
        Text(verbatim: "Placeholder name").font(ReadingStyle.name)
        Text(verbatim: "@placeholder").font(ReadingStyle.metadata)
        ForEach(0..<lines, id: \.self) { line in
          // Redacted shapes only; the words are never shown.
          Text(verbatim: String(repeating: "word ", count: line == lines - 1 ? 5 : 12))
            .lineLimit(1)
        }
      }
      .redacted(reason: .placeholder)
      .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.top, layout.rowTop).padding(.bottom, layout.rowBottom + 12)
    .readingColumn()
  }
}

/// A loading spinner below an already-readable focal post; delayed so fast loads never flash.
struct DelayedLoadingIndicator: View {
  var delay: Duration = TimelineSkeleton.delay
  var identifier: String = "detail-preheat-loading"
  @State private var shown = false
  var body: some View {
    Group {
      if shown {
        ProgressView()
          .padding(.vertical, 16)
          .frame(maxWidth: .infinity)
          .accessibilityIdentifier(identifier)
      }
    }
    .task {
      do { try await Task.sleep(for: delay) } catch { return }
      shown = true
    }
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

#if canImport(UIKit)
  import RoostApplication
  import Foundation
  import RoostDomain
  import RoostIdentity
  import RoostPlatform
  import SwiftUI

  struct OwnAvatar: Equatable {
    let url: URL?
    let owner: AccountRef
    let scale: CGFloat
  }
  /// Owns the tab selection, so choosing a tab updates this view instead of the whole shell.
  /// Rebuilding the shell recreates the actions every post reads from the environment and
  /// redraws each post in every tab before the new tab can appear.
  struct ReadingTabView<Tabs: TabContent<AppTab>>: View {
    let navigation: SceneNavigation
    /// "Hide bars while reading" with tabs: the bar shrinks to the selected tab while scrolling
    /// down and returns on scrolling up (iPhone only).
    let minimizesTabBar: Bool
    /// Built by the shell; a new selection reuses these tabs as they are.
    let tabs: Tabs
    init(
      navigation: SceneNavigation, minimizesTabBar: Bool,
      @TabContentBuilder<AppTab> tabs: () -> Tabs
    ) {
      self.navigation = navigation
      self.minimizesTabBar = minimizesTabBar
      self.tabs = tabs()
    }
    var body: some View {
      let selected = navigation.selectedTab
      // Choosing the tab already shown is a reselection, which leads back to the top.
      TabView(selection: Binding(get: { selected }, set: { navigation.reselect($0) })) {
        tabs
      }
      .tabViewStyle(.sidebarAdaptable)
      .tabBarMinimizeBehavior(minimizesTabBar ? .onScrollDown : .never)
    }
  }
  /// The parts of a tab that follow the selection, read here for the same reason.
  struct TabSelectionScope: ViewModifier {
    let navigation: SceneNavigation
    let tab: AppTab
    let uncovered: Bool
    func body(content: Content) -> some View {
      let shown = navigation.selectedTab == tab
      // The drawer, a sheet, an alert or the browser pauses exposure and playback while the
      // same tab stays active for reads, so closing one never refreshes the page.
      let covered = shown && (!uncovered || navigation.drawerCoversTabs)
      content
        .environment(\.timelinePageVisible, shown)
        .environment(\.timelineOverlayPresented, covered)
        .environment(
          \.readingTopRequest, navigation.topRequest?.tab == tab ? navigation.topRequest : nil)
    }
  }
  /// Evaluates its content in its own body, so the selection read there updates only this view.
  struct Isolated<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
  }
  struct OwnAccountIdentity: Equatable {
    let owner: AccountRef
    let displayName: String?
    let username: String?
  }

  /// Keeps the account picture on the account's own profile picture. The profile is read once
  /// when nothing saved knows the account, and again while the account drawer shows counts
  /// older than a page's usual refresh age, as the profile page would be on opening.
  struct OwnProfileSync: ViewModifier {
    let profile: TimelinePageModel
    let avatar: AccountAvatarModel
    let source: OwnAvatar
    let identity: OwnAccountIdentity?
    let service: AccountService
    let navigation: SceneNavigation
    let uncovered: Bool
    let reading: ReadingServices
    @Environment(\.scenePhase) private var scenePhase
    /// The account drawer is open over the tabs.
    private var shown: Bool {
      scenePhase == .active && uncovered && navigation.drawerPresented
    }
    func body(content: Content) -> some View {
      content
        .task(id: identity) {
          guard let identity else { return }
          await service.updateAccountIdentity(
            for: identity.owner, displayName: identity.displayName, username: identity.username)
        }
        .onChange(of: profile.phase, initial: true) {
          // Nothing saved knows the account yet: read its profile once.
          if profile.phase == .ready,
            [.missing, .failed].contains(profile.cacheState)
              || (profile.cacheState == .entityOnly && source.url == nil)
          {
            profile.load(.refresh)
          }
          refreshIfShown()
        }
        .onChange(of: shown) {
          refreshIfShown()
          if shown { avatar.retryIfMissing() }
        }
        .onChange(of: profile.state?.lastRefresh) { avatar.retryIfMissing() }
        .onChange(of: scenePhase) {
          profile.sceneActivity(scenePhase == .active, renderingID: profile.renderingID)
          refreshIfShown()
          if scenePhase == .active { avatar.retryIfMissing() }
        }
        .onChange(of: source, initial: true) {
          avatar.show(
            source.url, owner: source.owner, loader: reading.images,
            environment: reading.network.environment, scale: source.scale)
        }
        .onChange(of: reading.network.path) {
          profile.networkPath(reading.network.path, renderingID: profile.renderingID)
          avatar.networkPath(reading.network.path)
        }
    }
    private func refreshIfShown() {
      if shown { profile.refreshIfOlder(than: TimelineRefreshGate()) }
    }
  }
  /// Forwards network path updates to the pinned timelines model without invalidating the shell.
  struct PinnedNetworkPathSync: ViewModifier {
    let network: NetworkStatus
    let pinned: TimelinePageModel
    func body(content: Content) -> some View {
      content.onChange(of: network.path) {
        pinned.networkPath(network.path, renderingID: pinned.renderingID)
      }
    }
  }
  /// Keeps the scene and the pinning model on the pinned set Home read, and reads it again after
  /// a confirmed pin or unpin, so the strip shows what X holds.
  struct PinnedSnapshot: Equatable {
    let items: [PinnedTimelineItem]
    let owner: AccountRef
    let receipt: TimelineReadReceipt?
    let failure: TimelineFailure?
    let cooldownUntil: Date?
  }
  struct PinnedSync: ViewModifier {
    let snapshot: PinnedSnapshot
    let customItems: [PinnedTimelineItem]
    let pinned: TimelinePageModel
    let collections: CollectionServices
    let navigation: SceneNavigation
    private var settled: Bool {
      snapshot.failure == nil && pinned.phase == .ready && !pinned.hasActiveLoad
    }
    func body(content: Content) -> some View {
      content
        .onChange(of: snapshot, initial: true) {
          navigation.syncPinned((snapshot.items + customItems).map(\.id), settled: settled)
          if snapshot.failure == .localThrottle {
            collections.pinning.cooldown.adopt(pinned.cooldown)
          }
          collections.pinning.receive(
            snapshot.items, owner: snapshot.owner, receipt: snapshot.receipt,
            failure: snapshot.failure)
        }
        .onChange(of: customItems, initial: true) {
          navigation.syncPinned((snapshot.items + customItems).map(\.id), settled: settled)
        }
        // The pinning model already holds the confirmed set; Home's tabs read X's entries in
        // the background, after the write.
        .onChange(of: collections.pinning.revision) { pinned.reload(notBefore: .now) }
        .onChange(of: collections.pinning.freshRequests, initial: true) {
          if let barrier = collections.pinning.requestedAt { pinned.reload(notBefore: barrier) }
        }
        // X unpins a list the account stops following; an unknown unfollow needs a read.
        .onChange(of: collections.listFollows.lastChange) {
          guard let change = collections.listFollows.lastChange, !change.following else { return }
          if change.confirmed {
            collections.pinning.removeLocally(.list(change.list))
            pinned.reload(notBefore: .now)
          } else {
            collections.pinning.requestFresh()
          }
        }
        .onChange(of: collections.listManagement.pinningReadAfter) {
          if let barrier = collections.listManagement.pinningReadAfter {
            collections.pinning.requestFresh(now: barrier)
          }
        }
        .onChange(of: collections.listManagement.pinningNeedsCheck) {
          if let barrier = collections.listManagement.pinningNeedsCheck {
            collections.pinning.cooldown.adopt(collections.listManagement.cooldown)
            collections.pinning.requireExplicitCheck(now: barrier)
          }
        }

    }
  }

  /// Unified per-scene bottom notice host combining write failures (interactions, follows,
  /// lists, communities, pinning, cache writes) and shell notices (failed deletion, media save,
  /// post publication) into one single bottom safe-area inset so only one banner shows at a time.
  final class FeedbackScope { var valid = true }
  struct SceneNoticeHost<PublicationNotice: View>: ViewModifier {
    let reader: TimelineReader
    let actions: PostActionServices
    let collections: CollectionServices
    let account: AccountRef
    let service: AccountService
    /// Settings pages leave reading/write failures to the pages where they happened.
    var includeWriteFailures = true
    /// The shell's notices, read only inside the host so a new one animates in its place.
    var notices: NoticeHost? = nil
    var translationSettings: TranslationSettingsModel? = nil
    private var translationPause: XTranslationQuota.Pause? {
      guard notices?.active == nil, let pause = translationSettings?.pause,
        pause.account == account.id, pause.until > .now
      else { return nil }
      return pause
    }
    /// Explore's trend feedback: a hidden trend can be undone, and an unknown result retried,
    /// from the one bottom notice, after the page's rows have changed or scrolled away.
    var trendFeedback: TrendFeedbackModel? = nil
    /// Home shows For You without the saved topic choices (`HomeTopicFallbackNoticeKey`).
    var topicFallback = false
    /// The shell's notices, then `fallback` (Home's topic notice) when none of them shows.
    @ViewBuilder let publicationNotice: (_ fallback: HomeTopicFallbackNotice?) -> PublicationNotice
    @Environment(\.readingServices.preferences) private var preferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scope = FeedbackScope()
    /// The room a pushed page keeps over its own bottom edge, such as a post's reply bar.
    @State private var clearance = BottomBarClearance()
    @State private var retrying = false
    @State private var retryAttempt: UInt64 = 0
    @State private var retriedPost: PostInteractionTarget?
    @State private var retriedFollow: FollowTarget?
    @State private var retryReadFailed = false
    @State private var retryTask: Task<Void, Never>?
    @State private var dismissedTrendNotices: Set<UUID> = []
    /// The account whose topic notice was dismissed; another account shows its own again.
    @State private var topicNoticeDismissed: AccountRef?
    /// The notice stays while the scene is briefly inactive (Control Center, a call banner):
    /// it neither leaves nor taps again on return. Timers that only run in the foreground
    /// check the scene themselves.
    private var current: Bool {
      scope.valid && service.current?.isAccountVisible(account.id) == true
        && service.current?.accounts.contains { $0.reference == account && $0.status == .ready }
          == true
    }
    private var hasWriteFailure: Bool {
      current && includeWriteFailures
        && Self.hasWriteNotice(actions: actions, collections: collections, account: account)
    }
    func body(content: Content) -> some View {
      content
        .transformEnvironment(\.postContext) { $0.bottomBarClearance = clearance }
        .safeAreaInset(edge: .bottom, spacing: 0) {
          Isolated {
            let key = noticeKey
            // Over a page's own bottom bar the card floats just above it, taking no room under
            // it, so the bar stays where it is (`NoticeLiftLayout`).
            let lift = clearance.height
            NoticeLiftLayout(lift: lift) {
              ZStack {
                if let key {
                  // A notice arriving or leaving slides with the card; one notice replacing
                  // another (a like's failure, then a follow's; a failure turning unknown) turns
                  // into it in its place, so two cards never pass each other. The glass
                  // materializes and dissolves rather than fading (`glassArrival`).
                  ZStack {
                    notice
                      .id(key)
                      .transition(.identity)
                  }
                  .transition(ReadingStyle.glassArrival(from: .bottom, reduced: reduceMotion))
                }
              }
              // Each banner taps once by its tone as it arrives (`NoticeCardLayout`).
              .animation(
                ReadingStyle.motion(reduced: reduceMotion),
                value: NoticeState(key: key, busy: noticeBusy))
            }
            .animation(ReadingStyle.motion(reduced: reduceMotion), value: lift)
            .onChange(of: key != nil, initial: true) { clearance.showsNotice = key != nil }
          }
        }
        // A pin confirmation is a passing notice: it leaves after a few seconds.
        .task(id: collections.pinning.revision) {
          guard collections.pinning.confirmation != nil else { return }
          let revision = collections.pinning.revision
          try? await Task.sleep(for: .seconds(5))
          guard !Task.isCancelled, collections.pinning.revision == revision else { return }
          collections.pinning.confirmation = nil
        }
        .onAppear { if !scope.valid { scope = FeedbackScope() } }
        .onDisappear {
          scope.valid = false
          retryTask?.cancel()
          retryTask = nil
        }
    }
    @ViewBuilder private var notice: some View {
      if hasWriteFailure {
        writeFailureNotice
      } else if let pinned = pinConfirmation {
        // A pin or unpin X confirmed, from a list's or community's menu or Home's.
        FeedbackBanner(
          message: pinned
            ? String(localized: "Pinned to Home")
            : String(localized: "Unpinned from Home"),
          tone: .success,
          dismiss: { collections.pinning.confirmation = nil }
        )
        .accessibilityIdentifier("pin-confirmed")
      } else if let trendFeedback, let state = trendNotice {
        TrendFeedbackNotice(state: state, model: trendFeedback) {
          dismissedTrendNotices.insert(state.id)
        }
      } else if let pause = translationPause {
        FeedbackBanner(
          message: translationErrorMessageString(.cooldown(until: pause.until)), tone: .unknown,
          dismiss: { translationSettings?.dismissPause(pause) }
        )
        .task(id: pause) {
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          translationSettings?.dismissPause(pause)
        }
      } else {
        publicationNotice(topicFallbackNotice)
      }
    }
    /// Which notice shows, and about what: a new key is another notice in the card's place.
    nonisolated enum NoticeKey: Hashable {
      case postUnknown(PostInteractionTarget)
      case post(PostInteractionTarget)
      case follow(FollowTarget)
      case list, community, pinning, cacheWrite
      case pinned(Bool)
      case trend(UUID)
      case shell(Int)
      case translation(Date)
      case topic
    }
    nonisolated struct NoticeState: Equatable {
      let key: NoticeKey?
      let busy: Bool
    }
    /// Follows the choice in `notice` and `writeFailureNotice`, branch for branch.
    private var noticeKey: NoticeKey? {
      if hasWriteFailure {
        if let target = actions.interactions.failure, target.owner == account {
          if case .unknown = actions.interactions.state(target) { return .postUnknown(target) }
          return .post(target)
        }
        if let target = actions.follows.failure, target.owner == account { return .follow(target) }
        if collections.listFollows.failed { return .list }
        if collections.memberships.failed { return .community }
        if collections.pinning.failed, collections.pinning.owner == account { return .pinning }
        return .cacheWrite
      }
      if let pinned = pinConfirmation { return .pinned(pinned) }
      if trendFeedback != nil, let state = trendNotice { return .trend(state.id) }
      // The shell's own notices say themselves whether they show on this tab.
      if let notices, notices.active != nil { return .shell(notices.revision) }
      if let pause = translationPause { return .translation(pause.until) }
      if topicFallback, topicNoticeDismissed != account, preferences != nil { return .topic }
      return nil
    }
    /// A Retry or Check result under way swaps its button for a spinner in the same card.
    private var noticeBusy: Bool {
      retrying || notices?.retryingDeletion == true
        || actions.interactions.failure.map { actions.interactions.isChecking($0) } == true
        || (collections.pinning.failed && collections.pinning.cooldown.waiting)
    }
    /// Whether X confirmed a pin (true) or an unpin (false) for this account just now.
    private var pinConfirmation: Bool? {
      guard current, includeWriteFailures, collections.pinning.owner == account else { return nil }
      return collections.pinning.confirmation?.pinned
    }
    /// A hidden trend or an unknown feedback result of this account that is still open.
    private var trendNotice: TrendFeedbackState? {
      guard current, includeWriteFailures, let trendFeedback, trendFeedback.owner == account
      else { return nil }
      return trendFeedback.history.first { !dismissedTrendNotices.contains($0.id) }
    }
    private var topicFallbackNotice: HomeTopicFallbackNotice? {
      guard topicFallback, topicNoticeDismissed != account, let preferences else { return nil }
      let account = account
      return HomeTopicFallbackNotice(
        retry: { preferences.retryAccount() }, dismiss: { topicNoticeDismissed = account })
    }
    /// Whether a write-failure banner is active for the account, apart from page lifetime.
    static func hasWriteNotice(
      actions: PostActionServices, collections: CollectionServices, account: AccountRef
    ) -> Bool {
      actions.interactions.failure?.owner == account || actions.follows.failure?.owner == account
        || collections.listFollows.failed || collections.memberships.failed
        || (collections.pinning.failed && collections.pinning.owner == account)
        || actions.interactions.cacheWriteFailures.contains(account)
        || actions.deletion.cacheWriteFailures.contains(account)
    }
    @ViewBuilder private var writeFailureNotice: some View {
      if let target = actions.interactions.failure, target.owner == account,
        case .unknown = actions.interactions.state(target)
      {
        // X never answered: the only action reads X's state, and nothing is sent again.
        FeedbackBanner(
          message: retriedPost == target && retryReadFailed
            ? String(localized: "The latest status couldn't be loaded. No new change was sent.")
            : unknownMessage(target),
          busy: retrying || actions.interactions.isChecking(target),
          action: .init(title: "Check result", perform: { checkPost() }),
          tone: .unknown,
          dismiss: {
            if actions.interactions.failure == target { actions.interactions.failure = nil }
          },
          noticeID: target
        )
        .id(target).accessibilityIdentifier("interaction-unknown")
      } else if let target = actions.interactions.failure, target.owner == account {
        FeedbackBanner(
          message: retryMessage(interactionMessage(target), retried: retriedPost == target),
          busy: retrying, action: .init(title: "Retry", perform: { retryPost() }),
          dismiss: {
            if actions.interactions.failure == target { actions.interactions.failure = nil }
          },
          noticeID: target
        )
        .id(target).accessibilityIdentifier("interaction-failure")
      } else if let target = actions.follows.failure, target.owner == account {
        FeedbackBanner(
          message: retryMessage(
            String(localized: "Following couldn't be updated."),
            retried: retriedFollow == target),
          busy: retrying, action: .init(title: "Retry", perform: { retryFollow() }),
          dismiss: { if actions.follows.failure == target { actions.follows.failure = nil } },
          noticeID: target
        )
        .id(target).accessibilityIdentifier("follow-failure")
      } else if collections.listFollows.failed {
        FeedbackBanner(
          message: String(localized: "The list couldn't be updated."),
          action: .init(
            title: "Read again",
            perform: {
              if current { collections.listFollows.refreshForRetry() }
            }),
          dismiss: { if current { collections.listFollows.failed = false } }
        )
        .accessibilityIdentifier("list-failure")
      } else if collections.memberships.failed {
        FeedbackBanner(
          message: String(localized: "The community couldn't be updated."),
          action: .init(
            title: "Read again",
            perform: {
              if current { collections.memberships.refreshForRetry() }
            }),
          dismiss: { if current { collections.memberships.failed = false } }
        )
        .accessibilityIdentifier("community-failure")
      } else if collections.pinning.failed, collections.pinning.owner == account {
        FeedbackBanner(
          message: String(localized: "Pinned timelines couldn't be updated."),
          busy: collections.pinning.cooldown.waiting,
          action: .init(
            title: "Read again",
            perform: {
              if current {
                collections.pinning.failed = false
                collections.pinning.requestFresh()
              }
            }),
          dismiss: { if current { collections.pinning.failed = false } }
        )
        .accessibilityIdentifier("pin-failure")
      } else if actions.interactions.cacheWriteFailures.contains(account)
        || actions.deletion.cacheWriteFailures.contains(account)
      {
        FeedbackBanner(
          message: String(localized: "The offline copy could not be updated."),
          dismiss: {
            actions.interactions.dismissCacheFailure(for: account)
            actions.deletion.dismissCacheFailure(for: account)
          })
      }
    }

    private func interactionMessage(_ target: PostInteractionTarget) -> String {
      switch target.action {
      case .like:
        String(localized: "The like couldn't be updated.")
      case .repost:
        String(localized: "The repost couldn't be updated.")
      case .bookmark:
        String(localized: "The bookmark couldn't be updated.")
      }
    }
    private func unknownMessage(_ target: PostInteractionTarget) -> String {
      switch target.action {
      case .like:
        String(
          localized:
            "X didn't confirm the like. Its result is unknown and it won't be sent again.")
      case .repost:
        String(
          localized:
            "X didn't confirm the repost. Its result is unknown and it won't be sent again.")
      case .bookmark:
        String(
          localized:
            "X didn't confirm the bookmark. Its result is unknown and it won't be sent again.")
      }
    }
    /// Reads X's state for an unknown result; nothing is written.
    private func checkPost() {
      guard current, !retrying, let target = actions.interactions.failure else { return }
      retryAttempt &+= 1
      let captured = scope
      retrying = true
      retryReadFailed = false
      retriedPost = target
      retryTask = Task {
        let settled = await actions.interactions.checkResult(
          target, read: { try await reader.postInteractionState($0) },
          isCurrent: { captured.valid && current && !Task.isCancelled })
        if captured.valid {
          retrying = false
          retryReadFailed = !settled
        }
      }
    }
    private func retryMessage(_ message: String, retried: Bool) -> String {
      if retried && retryReadFailed {
        return String(localized: "The latest status couldn't be loaded. No new change was sent.")
      }
      // One localized sentence pair: Chinese joins the two without the English space.
      return retried && !retrying
        ? String(localized: "The change still couldn't be completed after retrying. \(message)")
        : message
    }
    private func retryPost() {
      guard current, !retrying else { return }
      retryAttempt &+= 1
      let captured = scope
      retrying = true
      retryReadFailed = false
      retriedPost = actions.interactions.failure
      retryTask = Task {
        let succeeded = await actions.interactions.retryFailure(
          isCurrent: { captured.valid && current && !Task.isCancelled })
        if captured.valid {
          retrying = false
          retryReadFailed = !succeeded
        }
      }
    }
    private func retryFollow() {
      guard current, !retrying else { return }
      retryAttempt &+= 1
      let captured = scope
      retrying = true
      retryReadFailed = false
      retriedFollow = actions.follows.failure
      retryTask = Task {
        let succeeded = await actions.follows.retryFailure(
          isCurrent: { captured.valid && current && !Task.isCancelled })
        if captured.valid {
          retrying = false
          retryReadFailed = !succeeded
        }
      }
    }
  }
/// A community's posts in the account's chosen order, or its media; switching the order
/// saves the preference, while Media is chosen only for this visit.
/// A community's page as a profile's is: its header, then its sections (Latest, Top and
/// Media), then the posts. Media's rows carry no header, so the page shows the one it read.
#endif

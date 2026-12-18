#if canImport(UIKit)
  import RoostApplication
  import Foundation
  import RoostDomain
  package import RoostIdentity
  package import RoostPlatform
  package import SwiftUI

  package struct ReadingShell: View {
    let account: AccountRef
    let service: AccountService
    let features: any ReadingFeaturesProviding
    @Bindable var navigation: SceneNavigation
    let synthetic: Bool
    @Binding var managingAccounts: Bool
    let sessionRecovery: SessionRecoveryPrompt?
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.openURL) var openURL
    @Environment(\.readingDiagnostics.appOpeningRequests) var openingRequests
    @Environment(\.displayScale) var displayScale
    @Environment(\.dynamicTypeSize) var dynamicType
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    #if DEBUG
      @Environment(\.readingDiagnostics.debugProbeSink) var debugProbeSink

      func attachPlaybackObservation() {
        inlinePlayback.debugProbeSink = debugProbeSink
      }
    #else
      func attachPlaybackObservation() {}
    #endif
    @State var router = ShellRouter()
    /// The New post buttons the post editor grows out of (`ComposeButtonZoom`).
    @Namespace var composeNamespace
    @State var notices = NoticeHost()
    @State var actionConfirmation: ActionConfirmation
    @State var keyboard: ReadingKeyboardCoordinator
    @State var chrome: ReadingChromeCoordinator
    @State var inlinePlayback = InlinePlaybackPool()
    @State var browser = ReadingBrowser()
    @State var actions = ShellActions()
    /// The account's pinned lists and communities, read like any timeline: offline from its
    /// snapshot, refreshed through the same age gate, and empty while no live profile exists.
    @State var pinned = TimelinePageModel()
    /// The account's own profile, read through its profile page's query for the account
    /// picture on tab roots and the account drawer's header and counts. It opens from the saved
    /// page or the account's saved user data and reads X only when neither exists, or once on
    /// returning to the app while no read has completed; while the drawer is open, data older
    /// than a page's usual refresh age is read again. The profile page and other reads that carry the
    /// account's user data keep it current.
    @State var ownProfile = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .ownProfileHeader)
    @State var notificationBadge = TimelinePageModel(
      refreshGate: TimelineRefreshGate(minimumAge: .greatestFiniteMagnitude),
      projectionPurpose: .stateOnly)
    @State var avatar = AccountAvatarModel()
    @State var notificationAttention: NotificationAttention
    var accountVisible: Bool { service.current?.isAccountVisible(account.id) == true }
    var notificationQuery: QueryIdentity {
      QueryIdentity(account: account.id, timeline: .notifications, sort: "latest", filter: "")
    }
    var hasUnreadNotifications: Bool {
      notificationAttention.hasNew(for: .all)
    }
    package init(
      account: AccountRef, service: AccountService, features: any ReadingFeaturesProviding,
      navigation: SceneNavigation, synthetic: Bool, managingAccounts: Binding<Bool>,
      sessionRecovery: SessionRecoveryPrompt? = nil
    ) {
      self.account = account
      self.service = service
      self.features = features
      self.navigation = navigation
      self.synthetic = synthetic
      _managingAccounts = managingAccounts
      self.sessionRecovery = sessionRecovery
      _actionConfirmation = State(initialValue: ActionConfirmation(owner: account))
      _keyboard = State(initialValue: ReadingKeyboardCoordinator(owner: account))
      _chrome = State(initialValue: ReadingChromeCoordinator(owner: account))
      _notificationAttention = State(initialValue: NotificationAttention(owner: account))
    }
    var pinnedItems: [PinnedTimelineItem] {
      pinned.owns(query: pinnedQuery, account: account)
        ? PinnedTimelineItem.items(from: pinned.rows) : []
    }
    var customPinnedItems: [PinnedTimelineItem] {
      features.collections.customTimelines.pinnedItems(owner: account)
    }
    var homePinnedItems: [PinnedTimelineItem] {
      pinnedItems + customPinnedItems
    }
    /// Until the model is bound to this account its rules are unknown, so pages wait.
    var pendingFilters: TimelineFilters {
      TimelineFilters(account: account.id, revision: 0, rules: .empty, settled: false)
    }
    var pinnedQuery: QueryIdentity {
      QueryIdentity(account: account.id, timeline: .pinned)
    }
    var ownProfileQuery: QueryIdentity {
      QueryIdentity(account: account.id, timeline: .user, owner: account.id.userID)
    }
    var ownUser: UserRowModel? {
      guard ownProfile.owns(query: ownProfileQuery, account: account) else { return nil }
      for row in ownProfile.rows {
        for child in row.children {
          if case .user(let user) = child.content, user.id.userID == account.id.userID {
            return user
          }
        }
      }
      return nil
    }
    var composerIdentity: ComposerAccount {
      let registration = service.current?.accounts.first { $0.id == account.id }?.registration
      return ComposerAccount(
        owner: account,
        name: ownUser?.name ?? registration?.displayName ?? String(localized: "Your account"),
        username: ownUser?.username ?? registration?.username, picture: avatar.picture)
    }
    var ownAvatarURL: URL? { ownUser?.avatar }
    var effectiveTabs: [AppTab] {
      features.settings.preferences.tabBarConfiguration.effectiveTabs(
        canReadOwnLikes: features.availability.canReadOwnLikes,
        canUseChat: features.availability.canUseChat)
    }
    /// The tabs, with the account drawer beside them. The drawer reads what it shows in its own
    /// scope, so the profile, the drafts or the drawer's state never rebuild the tabs.
    var readingTabs: some View {
      ReadingDrawerHost(
        navigation: navigation,
        canOpen: {
          [
            scenePhase, router, actionConfirmation, challenges = features.reading.challenges,
            browser, navigation, account
          ] in
          scenePhase == .active
            && Self.isUncovered(
              router: router, actionConfirmation: actionConfirmation,
              challenges: challenges, browser: browser, account: account)
            && navigation.account == account
            && navigation.stack(navigation.selectedTab).path.isEmpty
        },
        content: ReadingTabView(
          navigation: navigation,
          // The bars stay put with Reduce Motion, as the hidden title bar does.
          minimizesTabBar: features.settings.preferences.homeChrome == .titleAndTabs
            && !reduceMotion
        ) {
          let tabs = effectiveTabs
          let searchRole = TabBarConfiguration.searchRoleFits(tabs)
          ForEach(tabs, id: \.self) { tab in
            // Search sits apart at the bar's end, as the system's search tab.
            Tab(value: tab, role: searchRole && tab == .search ? .search : nil) {
              stack(tab)
            } label: {
              Label(title(tab), systemImage: appTabSystemImage(tab))
            }
            // Unread notifications are a dot, as on the account picture and drawer row.
            .badge(tab == .notifications && hasUnreadNotifications ? Text(verbatim: "") : nil)
          }
        },
        drawer: Isolated { accountDrawer })
    }
    package var body: some View {
      openingRequestLifecycle(
        accountPresentations(
          Isolated {
            readingServices(
              Isolated {
                composerPresentations(
                  postPresentations(
                    Isolated {
                      noticeLifecycle(readingLifecycle(Isolated { readingTabs }))
                    }))
              })
          }))
    }
    var pinnedReadFailure: TimelineFailure? {
      guard pinned.owns(query: pinnedQuery, account: account) else { return nil }
      if case .failed(let failure) = pinned.state?.loads[.refresh] { return failure }
      return nil
    }
    func openingRequestLifecycle<Content: View>(_ content: Content) -> some View {
      content
        .onChange(of: openingRequests?.pending?.id, initial: true) { acceptOpeningRequest() }
        .onChange(of: openingRequests?.owner) { acceptOpeningRequest() }
        .onChange(of: readingUncovered) { acceptOpeningRequest() }
        .onChange(of: scenePhase) { acceptOpeningRequest() }
    }
    func readingLifecycle<Content: View>(_ content: Content) -> some View {
      content
        // Each in its own scope: the drawer opening disables them without redrawing the tabs.
        .background { Isolated { tabCommands } }
        .background { Isolated { composeCommands } }
        .background { ReadingBrowserPresenter(browser: browser).frame(width: 0, height: 0) }
        .background { Isolated { readingKeyboardCommands } }
        .background {
          NotificationAttentionSync(
            owner: account, attention: notificationAttention,
            preferences: features.settings.preferences)
        }
        .onChange(of: effectiveTabs, initial: true) {
          navigation.syncConfiguredTabs(effectiveTabs)
        }
        .onChange(of: notificationBadge.state?.revision) {
          if notificationBadge.owns(query: notificationQuery, account: account) {
            notificationAttention.update(notificationBadge.state, owner: account)
          }
        }
        .task(id: account) {
          features.collections.pinning.requestFresh(coalescing: true)
          pinned.start(
            query: pinnedQuery, account: account, reader: features.reading.reader,
            sceneActive: scenePhase == .active, path: features.reading.network.path)
          pinned.reload(notBefore: features.collections.pinning.requestedAt)
          notificationBadge.start(
            query: notificationQuery, account: account, reader: features.reading.reader,
            refresh: false, exposureActive: false, sceneActive: false)
          ownProfile.start(
            query: ownProfileQuery, account: account, reader: features.reading.reader,
            refresh: false,
            sceneActive: scenePhase == .active, path: features.reading.network.path)
        }
        .modifier(
          OwnProfileSync(
            profile: ownProfile, avatar: avatar,
            source: OwnAvatar(url: ownAvatarURL, owner: account, scale: displayScale),
            identity: ownUser.map {
              OwnAccountIdentity(owner: account, displayName: $0.name, username: $0.username)
            },
            service: service, navigation: navigation, uncovered: readingUncovered,
            reading: features.reading)
        )
        .onChange(of: scenePhase) {
          pinned.sceneActivity(scenePhase == .active, renderingID: pinned.renderingID)
        }
        .modifier(PinnedNetworkPathSync(network: features.reading.network, pinned: pinned))
        // Coming back from another app's share sheet imports pending shares.
        .task(id: scenePhase == .active) { await importShares() }
        // Cache retention waits until the opening pages have read their snapshots, so it never
        // competes with them; leaving the foreground first cancels the wait.
        .task(id: scenePhase == .active) {
          guard scenePhase == .active else { return }
          try? await Task.sleep(for: .seconds(20))
          guard !Task.isCancelled else { return }
          await features.maintainCaches()
        }
        .task(id: scenePhase == .active) {
          guard scenePhase == .active,
            features.settings.preferences.checkUpdatesOnLaunch,
            !features.settings.updates.hasCheckedOnLaunch
          else { return }
          try? await Task.sleep(for: .seconds(2))
          guard !Task.isCancelled else { return }
          await features.settings.updates.checkOnLaunchIfEnabled(features.settings.preferences)
        }
        .modifier(
          PinnedSync(
            snapshot: PinnedSnapshot(
              items: pinnedItems, owner: account,
              receipt: pinned.owns(query: pinnedQuery, account: account)
                ? pinned.state?.lastRead : nil,
              failure: pinned.phase == .failed ? .transport : pinnedReadFailure,
              cooldownUntil: pinned.cooldown.until),
            customItems: customPinnedItems,
            pinned: pinned, collections: features.collections, navigation: navigation)
        )
        .onDisappear {
          if let group = router.continuingThread {
            router.continuingThread = nil
            let files = group.items.flatMap(\.allAttachments)
            let store = features.drafts.attachments
            Task { await ComposerAttachmentIO.removeFiles(files, owner: group.owner, from: store) }
          }
          keyboard.clear()
          pinned.stop()
          ownProfile.stop()
          avatar.clear()
          notificationBadge.stop()
        }
    }

    /// The bottom notices: which one shows, when a newer one replaces it, and when it fades.
  }
#endif

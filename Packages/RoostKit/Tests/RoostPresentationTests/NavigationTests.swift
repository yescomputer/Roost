import Foundation
import RoostDomain
import RoostIdentity
import RoostLive
import RoostUI
import Testing

struct NavigationTests {
  private let account = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
  @Test @MainActor func confirmedCommunityPostReturnsToItsRouteWithoutChangingTabsOrDuplicatingIt()
  {
    let scene = SceneNavigation()
    scene.bind(account)
    scene.selectedTab = .bookmarks
    scene.bookmarks.path = [.communities, .community("first"), .post(PostIdentity(postID: "old"))]
    #expect(scene.showPostedCommunity("first", owner: account))
    #expect(
      scene.selectedTab == .bookmarks
        && scene.bookmarks.path == [.communities, .community("first")])
    #expect(scene.showPostedCommunity("first", owner: account))
    #expect(scene.bookmarks.path == [.communities, .community("first")])
    #expect(scene.showPostedCommunity("second", owner: account))
    #expect(scene.bookmarks.path == [.communities, .community("first"), .community("second")])
    #expect(scene.home.path.isEmpty)
    scene.selectedTab = .home
    #expect(scene.showPostedCommunity("first", owner: account))
    #expect(scene.home.path == [.community("first")] && scene.selectedTab == .home)
  }
  @Test @MainActor func oldCommunityCompletionCannotNavigateAnotherAccountSession() {
    let scene = SceneNavigation()
    scene.bind(AccountRef(id: account.id, sessionGeneration: 2))
    #expect(!scene.showPostedCommunity("first", owner: account))
    #expect(scene.home.path.isEmpty)
    scene.bind(AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1))
    #expect(!scene.showPostedCommunity("first", owner: account))
    #expect(scene.home.path.isEmpty)
    scene.bind(account)
    #expect(!scene.showPostedCommunity("", owner: account))
    scene.bind(nil)
    #expect(!scene.showPostedCommunity("first", owner: account))
    #expect(scene.pendingLink == nil)
  }
  @Test @MainActor func aHashtagTappedInAPostSearchesOnTheSameTab() {
    let scene = SceneNavigation()
    scene.bind(account)
    let post = AppRoute.post(PostIdentity(postID: "opaque"))
    let search = AppRoute.search(query: "#roost", filter: nil)
    scene.open(.route(post))
    scene.open(.route(search), inPlace: true)
    #expect(scene.selectedTab == .home)
    #expect(scene.home.path == [post, search])
    // A deep link still goes to the Search tab.
    scene.open(.route(search))
    #expect(scene.selectedTab == .search)
  }

  @Test @MainActor func windowsKeepIndependentStacksAndAccountChangeClearsOldPaths() {
    let first = SceneNavigation()
    let second = SceneNavigation()
    first.bind(account)
    second.bind(account)
    let post = AppRoute.post(PostIdentity(postID: "opaque"))
    first.open(.route(post))
    first.open(.route(post))
    #expect(first.home.path == [post])
    #expect(second.home.path.isEmpty)
    first.open(.route(.search(query: "hello", filter: "live")))
    #expect(first.selectedTab == .search)
    #expect(first.home.path == [post])
    first.bind(AccountRef(id: account.id, sessionGeneration: 2))
    #expect(first.selectedTab == .home)
    #expect(first.home.path.isEmpty)
    #expect(first.search.path.isEmpty)
    #expect(second.account == account)
  }
  @Test @MainActor func loginDeliversOnlyTheLatestPendingLocalRoute() {
    let scene = SceneNavigation()
    scene.open(.route(.list("old")))
    scene.open(.route(.list("latest")))
    scene.bind(account)
    #expect(scene.selectedTab == .home)
    #expect(scene.home.path == [.list("latest")])
    #expect(scene.pendingLink == nil)
    scene.bind(nil)
    #expect(scene.home.path.isEmpty)
    scene.open(.unsupported)
    #expect(scene.pendingLink == nil)
  }
  @Test @MainActor func homeShowsAPinnedTimelineOnlyWhileItIsPinned() {
    let scene = SceneNavigation()
    scene.bind(account)
    // Nothing is pinned yet, so there is nothing to show in place of the home timeline.
    scene.showPinned("list-1")
    #expect(scene.homePinned == nil)
    scene.syncPinned(["list-1", "community-2"])
    scene.showPinned("list-1")
    #expect(scene.homePinned == "list-1")
    // The same pins offered again keep the choice and the Home stack.
    scene.home.path.append(.post(PostIdentity(postID: "p")))
    scene.syncPinned(["list-1", "community-2"])
    #expect(scene.homePinned == "list-1")
    #expect(scene.home.path == [.post(PostIdentity(postID: "p"))])
    // Unpinned elsewhere: Home returns to the home timeline.
    scene.syncPinned(["community-2"])
    #expect(scene.homePinned == nil)
    scene.showPinned("community-2")
    scene.open(.route(.search(query: "q", filter: nil)))
    #expect(scene.selectedTab == .search && scene.homePinned == "community-2")
    scene.showPinned(nil)
    #expect(scene.homePinned == nil)
    // A new account session starts on its own home timeline with no pins known.
    scene.syncPinned(["community-2"])
    scene.showPinned("community-2")
    scene.bind(AccountRef(id: account.id, sessionGeneration: 2))
    #expect(scene.homePinned == nil && scene.selectedTab == .home)
    scene.showPinned("community-2")
    #expect(scene.homePinned == nil)
  }
  @Test @MainActor func choosingTheShownTabGoesBackToTheRootAndThenToTheTop() {
    let scene = SceneNavigation()
    scene.bind(account)
    let post = AppRoute.post(PostIdentity(postID: "opaque"))
    scene.home.path = [post, .lists]
    // Another tab is only selected; its stack and the shown one stay as they are.
    scene.reselect(.bookmarks)
    #expect(scene.selectedTab == .bookmarks && scene.home.path == [post, .lists])
    #expect(scene.topRequest == nil)
    scene.reselect(.home)
    #expect(scene.selectedTab == .home && scene.topRequest == nil)
    // Again on the shown tab: first back to its root, then to its top, each time anew.
    scene.reselect(.home)
    #expect(scene.home.path.isEmpty && scene.topRequest == nil)
    scene.reselect(.home)
    let first = scene.topRequest
    #expect(first?.tab == .home)
    scene.reselect(.home)
    #expect(scene.topRequest?.tab == .home && scene.topRequest != first)
    scene.reselect(.search)
    scene.reselect(.search)
    #expect(scene.topRequest?.tab == .search)
  }
  @Test @MainActor func settingsOpenOnTheCurrentTabSoChoosingItAgainLeavesThem() throws {
    #expect(
      LinkResolver.resolve(try #require(URL(string: "roost://settings"))) == .route(.settings))
    #expect(AppRoute.settings.isSetting && AppRoute.setting(.about).isSetting)
    for page in SettingsRoute.allCases {
      let address = try #require(URL(string: "roost://settings/" + page.rawValue))
      #expect(LinkResolver.resolve(address) == .route(.setting(page)))
    }
    #expect(
      Set(SettingsRoute.allCases.map(\.rawValue)) == [
        "filtering", "local_filters", "hidden_topics", "muted_words", "notification_filters",
        "timelines", "appearance", "tab_bar", "post_display", "post_actions", "translation",
        "playback",
        "browsing", "posting", "storage", "backup", "diagnostics", "about",
      ])
    // Pages that were merged, renamed or removed are gone, not kept as aliases.
    for address in [
      "roost://settings/unknown", "roost://settings/appearance/more",
      "roost://settings/appearance?scope=all", "roost://settings/sensitive_media",
      "roost://settings/account_backup", "roost://settings/device_backup",
      "roost://settings/privacy", "roost://settings/display", "roost://settings/reading",
      "roost://settings/app_lock",
    ] {
      #expect(LinkResolver.resolve(try #require(URL(string: address))) == .unsupported)
    }
    // Page names match without regard to case, as the host does.
    let mixed = try #require(URL(string: "roost://Settings/Tab_Bar"))
    #expect(LinkResolver.resolve(mixed) == .route(.setting(.tabBar)))
    let scene = SceneNavigation()
    scene.bind(account)
    scene.selectedTab = .search
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://settings"))))
    #expect(scene.selectedTab == .search && scene.search.path == [.settings])
    // The same link again does not stack a second overview.
    scene.open(.route(.settings))
    #expect(scene.search.path == [.settings])
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://settings/local_filters"))))
    #expect(
      scene.selectedTab == .search && scene.search.path == [.settings, .setting(.localFilters)])
    #expect(scene.home.path.isEmpty)
    // A page opened from a settings page stays above it in the same path.
    scene.search.path.append(.relationshipDirectory(.muted))
    scene.reselect(.search)
    #expect(scene.search.path.isEmpty && scene.topRequest == nil)
  }
  @Test @MainActor func anyNavigationTheSceneReceivesClosesTheAccountDrawer() {
    let scene = SceneNavigation()
    scene.bind(account)
    scene.presentDrawer()
    #expect(scene.drawerPresented)
    // A link or shortcut goes ahead with the drawer closed.
    scene.open(.route(.settings))
    #expect(!scene.drawerPresented && scene.home.path == [.settings])
    scene.presentDrawer()
    scene.open(.tab(.notifications))
    #expect(!scene.drawerPresented && scene.selectedTab == .notifications)
    scene.presentDrawer()
    scene.reselect(.home)
    #expect(!scene.drawerPresented && scene.selectedTab == .home)
    scene.presentDrawer()
    #expect(scene.showPostedCommunity("first", owner: account))
    #expect(!scene.drawerPresented)
    scene.presentDrawer()
    scene.dismissDrawer()
    #expect(!scene.drawerPresented)
    // Another account starts with the drawer closed.
    scene.presentDrawer()
    scene.bind(AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1))
    #expect(!scene.drawerPresented)
    // Unsupported and external links change nothing.
    scene.presentDrawer()
    scene.open(.unsupported)
    #expect(scene.drawerPresented)
  }
  @Test @MainActor func theTabsAreCoveredOnlyOnceTheDrawerHasSettled() {
    let scene = SceneNavigation()
    scene.bind(account)
    scene.presentDrawer()
    // The slide starts before the page under it learns it is covered.
    #expect(scene.drawerPresented && !scene.drawerCoversTabs)
    scene.drawerSettled(open: true)
    #expect(scene.drawerCoversTabs)
    // A row's page is pushed once the drawer has finished closing, not while it slides.
    var pushed = 0
    scene.dismissDrawer { pushed += 1 }
    #expect(pushed == 0 && scene.drawerCoversTabs)
    // A late report of the opening that was overtaken changes nothing.
    scene.drawerSettled(open: true)
    #expect(pushed == 0)
    scene.drawerSettled(open: false)
    #expect(pushed == 1 && !scene.drawerCoversTabs)
    // Closed already: at once.
    scene.dismissDrawer { pushed += 1 }
    #expect(pushed == 2)
    // A link arriving meanwhile drops the row's page.
    scene.presentDrawer()
    scene.drawerSettled(open: true)
    scene.dismissDrawer { pushed += 1 }
    scene.open(.route(.settings))
    scene.drawerSettled(open: false)
    #expect(pushed == 2 && scene.home.path == [.settings])
  }
  @Test func drawerReleaseCarriesTheFingersSpeedTowardWhereItSettles() {
    // Half open, flicked open at 640 pt/s with 160 pt left: four distances a second.
    #expect(
      ReadingDrawerLayout.releaseVelocity(offset: 160, velocity: 640, width: 320, open: true) == 4)
    // Moving away from where it settles, or already there: no carried speed.
    #expect(
      ReadingDrawerLayout.releaseVelocity(offset: 200, velocity: -100, width: 320, open: true) == 0)
    #expect(
      ReadingDrawerLayout.releaseVelocity(offset: 320, velocity: 900, width: 320, open: true) == 0)
    // Closing: leftward speed over what is left to close, capped near the end.
    #expect(
      ReadingDrawerLayout.releaseVelocity(offset: 100, velocity: -500, width: 320, open: false)
        == 5)
    #expect(
      ReadingDrawerLayout.releaseVelocity(offset: 2, velocity: -900, width: 320, open: false)
        == 12)
  }
  @Test func drawerWidthIsCappedAndWiderAtAccessibilitySizes() {
    #expect(ReadingDrawerLayout.width(container: 0, accessibility: false) == 0)
    #expect(ReadingDrawerLayout.width(container: 390, accessibility: false) == 312)
    #expect(ReadingDrawerLayout.width(container: 440, accessibility: false) == 320)
    #expect(ReadingDrawerLayout.width(container: 1024, accessibility: false) == 320)
    #expect(ReadingDrawerLayout.width(container: 390, accessibility: true) == 351)
    #expect(ReadingDrawerLayout.width(container: 1024, accessibility: true) == 440)
  }
  @Test func drawerDragSettlesByDistanceUnlessFlicked() {
    let width: CGFloat = 320
    // Slow drags settle on the nearer side.
    #expect(ReadingDrawerLayout.settlesOpen(offset: 200, velocity: 0, width: width))
    #expect(ReadingDrawerLayout.settlesOpen(offset: 160, velocity: 100, width: width))
    #expect(!ReadingDrawerLayout.settlesOpen(offset: 120, velocity: 0, width: width))
    #expect(ReadingDrawerLayout.settlesOpen(offset: 280, velocity: -200, width: width))
    // A flick decides by its direction, however far the drawer moved.
    #expect(ReadingDrawerLayout.settlesOpen(offset: 30, velocity: 800, width: width))
    #expect(!ReadingDrawerLayout.settlesOpen(offset: 300, velocity: -800, width: width))
    #expect(
      ReadingDrawerLayout.settlesOpen(
        offset: 10, velocity: ReadingDrawerLayout.flickVelocity, width: width))
    // Without a width nothing stays open.
    #expect(!ReadingDrawerLayout.settlesOpen(offset: 0, velocity: 0, width: 0))
  }
  @Test @MainActor func chatAndSpaceRoutesLandOnTheCurrentTabAndKeepCoreTabsUnchanged() throws {
    #expect(TabBarConfiguration.defaultTabs == [.home, .search, .notifications, .bookmarks])
    #expect(
      AppTab.allCases == [
        .home, .search, .notifications, .bookmarks, .messages, .lists, .communities, .drafts,
        .history, .likes,
      ])
    let scene = SceneNavigation()
    let pendingInbox = LinkResolver.resolve(try #require(URL(string: "roost://messages")))
    scene.open(pendingInbox)
    #expect(scene.pendingLink == pendingInbox)
    scene.bind(account)
    #expect(
      scene.pendingLink == nil && scene.selectedTab == .home && scene.home.path == [.messages])
    scene.selectedTab = .bookmarks
    scene.open(LinkResolver.resolve(try #require(URL(string: "https://x.com/i/chat/group-opaque"))))
    #expect(
      scene.selectedTab == .bookmarks && scene.bookmarks.path == [.conversation("group-opaque")])
    scene.selectedTab = .home
    scene.home.path.removeAll()
    scene.open(LinkResolver.resolve(try #require(URL(string: "https://x.com/i/spaces/1vOGwMNP"))))
    #expect(scene.selectedTab == .home && scene.home.path == [.space("1vOGwMNP")])
    let unsupported = LinkResolver.resolve(
      try #require(URL(string: "roost://direct_messages?recipient_id=000123")))
    scene.open(unsupported)
    #expect(scene.selectedTab == .home && scene.home.path == [.space("1vOGwMNP")])
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://notifications"))))
    #expect(scene.selectedTab == .notifications)
  }
  @Test func publicAccountLinksRejectReservedOrMalformedNamesAndKeepDirectoriesExternal() throws {
    let url = try #require(CanonicalLink.user("fixture_reader"))
    #expect(LinkResolver.resolve(url) == .route(.user(.username("fixture_reader"))))
    #expect(CanonicalLink.user("home") == nil)
    #expect(CanonicalLink.user("bad/name") == nil)
    let directory = url.appendingPathComponent("followers")
    #expect(LinkResolver.resolve(directory) == .externalWeb(directory))
  }
  @Test @MainActor func likedPostsRouteCannotTargetAnotherAccountAndSwitchingClearsIt() throws {
    #expect(LinkResolver.resolve(try #require(URL(string: "roost://likes"))) == .route(.likedPosts))
    for address in ["roost://likes?userId=other", "roost://likes/other"] {
      #expect(LinkResolver.resolve(try #require(URL(string: address))) == .unsupported)
    }
    let external = try #require(URL(string: "https://x.com/another/likes"))
    #expect(LinkResolver.resolve(external) == .externalWeb(external))
    let scene = SceneNavigation()
    scene.bind(account)
    scene.open(.route(.likedPosts))
    #expect(scene.home.path == [.likedPosts])
    scene.bind(AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1))
    #expect(scene.home.path.isEmpty)
  }

  @Test func drawerListsEveryPlaceTheBarLeavesOutInItsOwnOrder() {
    // The default bar leaves the collections and Drafts to the drawer, in the drawer's order.
    #expect(
      AppTab.meEntries(excluding: TabBarConfiguration.defaultTabs)
        == [.messages, .history, .likes, .lists, .communities, .drafts])
    // A tab moved out of the bar appears in the drawer at its fixed place, whatever the bar's
    // order.
    #expect(
      AppTab.meEntries(excluding: [.lists, .search, .drafts])
        == [.home, .notifications, .bookmarks, .messages, .history, .likes, .communities])
    // Every place is in exactly one of the bar and the drawer.
    let bar: [AppTab] = [.notifications, .home]
    let entries = AppTab.meEntries(excluding: bar)
    #expect(Set(entries).isDisjoint(with: bar))
    #expect(Set(entries + bar) == Set(AppTab.allCases))
    // Messages and Likes need the account to use them, wherever they would otherwise show.
    #expect(
      AppTab.meEntries(
        excluding: TabBarConfiguration.defaultTabs, canReadOwnLikes: false, canUseChat: false)
        == [.history, .lists, .communities, .drafts])
    #expect(Set(AppTab.meEntryOrder) == Set(AppTab.allCases))
    #expect(AppTab.meEntryOrder.count == AppTab.allCases.count)
  }

  @Test func tabBarConfigurationEnforcesBoundsUniquenessAndMoves() throws {
    #expect(TabBarConfiguration([]) == nil)
    #expect(TabBarConfiguration([.home]) == nil)
    #expect(TabBarConfiguration([.home, .home]) == nil)
    #expect(
      TabBarConfiguration([.home, .search, .notifications, .bookmarks, .messages, .lists]) == nil)
    // A sixth tab would fold into More, where a search-role tab crashes on iOS 27.
    #expect(TabBarConfiguration.maximumCount <= TabBarConfiguration.compactVisibleCount)
    #expect(
      TabBarConfiguration.searchRoleFits([.home, .search, .notifications, .bookmarks, .messages]))
    #expect(
      !TabBarConfiguration.searchRoleFits([
        .home, .search, .notifications, .bookmarks, .messages, .lists,
      ]))

    var config = TabBarConfiguration.defaultValue
    #expect(config.isDefault && config.canAddMore && config.canRemove)
    #expect(!config.availableToAdd(canReadOwnLikes: false).contains(.likes))
    #expect(config.availableToAdd(canReadOwnLikes: true).contains(.likes))
    #expect(!config.availableToAdd(canUseChat: false).contains(.messages))
    #expect(config.availableToAdd(canUseChat: true).contains(.messages))

    let liveAvailability = ServiceCapabilities(mode: .live)
    #expect(!liveAvailability.canUseChat)
    #expect(!liveAvailability.canListenSpaces)

    let savedWithMessages = try #require(TabBarConfiguration([.home, .messages, .lists]))
    #expect(savedWithMessages.effectiveTabs(canUseChat: false) == [.home, .lists])
    #expect(savedWithMessages.effectiveTabs(canUseChat: true) == [.home, .messages, .lists])

    let twoTabWithMessages = try #require(TabBarConfiguration([.home, .messages]))
    #expect(
      twoTabWithMessages.normalizedConfiguration(canUseChat: false).tabs == [.home, .search])
    #expect(twoTabWithMessages.effectiveTabs(canUseChat: false) == [.home, .search])

    let twoHiddenTabs = try #require(TabBarConfiguration([.likes, .messages]))
    #expect(
      twoHiddenTabs.normalizedConfiguration(canReadOwnLikes: false, canUseChat: false).tabs
        == [.home, .search])

    #expect(config.canAddMore)
    config = try #require(config.adding(.lists))
    #expect(!config.canAddMore)
    config = try #require(config.removing(.bookmarks))
    config = try #require(config.adding(.messages))
    #expect(config.tabs == [.home, .search, .notifications, .lists, .messages])

    config = try #require(config.moving(.messages, by: -1))
    #expect(config.tabs == [.home, .search, .notifications, .messages, .lists])

    config = try #require(config.moving(fromOffsets: IndexSet(integer: 3), toOffset: 1))
    #expect(config.tabs == [.home, .messages, .search, .notifications, .lists])
    #expect(TabBarConfiguration(storedValue: config.storedValue) == config)
  }

  @Test func savedTabBarsLeaveOutTabsThisVersionDoesNotKnow() throws {
    // A bar saved with a tab Roost no longer has keeps the others in their order.
    let fourOfFive = try #require(
      TabBarConfiguration(storedValue: "home,search,notifications,bookmarks,me"))
    #expect(fourOfFive.tabs == [.home, .search, .notifications, .bookmarks])
    #expect(fourOfFive.storedValue == "home,search,notifications,bookmarks")
    #expect(
      TabBarConfiguration(storedValue: "me,lists,home,unknown")?.tabs == [.lists, .home])
    // What is left must still be a valid bar.
    #expect(TabBarConfiguration(storedValue: "home,me") == nil)
    #expect(TabBarConfiguration(storedValue: "home,unknown") == nil)
    #expect(TabBarConfiguration(storedValue: "") == nil)
    #expect(TabBarConfiguration(storedValue: "home,home,me") == nil)
    #expect(TabBarConfiguration(storedValue: "home,search,me,home") == nil)
    #expect(
      TabBarConfiguration(storedValue: "home,search,notifications,bookmarks,messages,lists,me")
        == nil)
    // Read as a preference: the value is written back in the form it reads as, and a bar
    // that does not read falls back to the default.
    let key = PreferenceKey.tabBarTabs
    #expect(
      key.normalized("home,search,notifications,bookmarks,me")
        == "home,search,notifications,bookmarks")
    #expect(key.normalized("home,me") == nil && !key.accepts("home,me"))
    #expect(key.normalized("lists,home") == "lists,home")
    #expect(key.defaultValue == "home,search,notifications,bookmarks")
  }

  @Test @MainActor
  func customTabBarRoutesToConfiguredTabsAndOpensSettingsOnTheCurrentTab() throws {
    let scene = SceneNavigation()
    scene.bind(account)
    scene.syncConfiguredTabs([.home, .messages, .lists])

    // With Messages and Lists in the bar, their routes select those tabs directly.
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://messages"))))
    #expect(scene.selectedTab == .messages && scene.stack(.messages).path.isEmpty)
    scene.open(LinkResolver.resolve(try #require(URL(string: "https://x.com/i/chat/conv-1"))))
    #expect(scene.selectedTab == .messages)
    #expect(scene.stack(.messages).path == [.conversation("conv-1")])
    scene.open(.route(.lists))
    #expect(scene.selectedTab == .lists && scene.stack(.lists).path.isEmpty)

    // Removed tabs fall back to pushing their root route on the active tab.
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://bookmarks"))))
    #expect(scene.selectedTab == .lists && scene.stack(.lists).path == [.bookmarks])

    // Removing the shown tab moves to its neighbour and clears the removed tab's path.
    scene.stack(.lists).path = [.settings, .setting(.tabBar)]
    scene.syncConfiguredTabs([.home, .messages])
    #expect(scene.selectedTab == .messages && scene.stack(.lists).path.isEmpty)
    scene.syncConfiguredTabs([.home, .messages, .lists])
    scene.selectedTab = .lists

    // Settings links open on the current tab.
    scene.stack(.lists).path.removeAll()
    scene.open(LinkResolver.resolve(try #require(URL(string: "roost://settings/backup"))))
    #expect(scene.selectedTab == .lists && scene.stack(.lists).path == [.setting(.backup)])

    // Switching accounts clears every configured and extra tab stack.
    scene.bind(AccountRef(id: AccountID(userID: "other"), sessionGeneration: 1))
    #expect(scene.selectedTab == .home)
    for tab in AppTab.allCases {
      #expect(scene.stack(tab).path.isEmpty)
    }
  }

  @Test func unavailableRouteFallbackMapsBothWebAndCustomSchemeLinksOnlyWhenDisabled() throws {
    let webSpace = try #require(URL(string: "https://x.com/i/spaces/1vOGwMNP"))
    let customSpace = try #require(URL(string: "roost://space/1vOGwMNP"))
    let customBroadcast = try #require(URL(string: "roost://broadcast/1vOGwMNP"))
    let webChat = try #require(URL(string: "https://x.com/i/chat/conv-1"))
    let customChat = try #require(URL(string: "roost://chat/conv-1"))
    let customMessages = try #require(URL(string: "roost://messages"))
    let post = try #require(URL(string: "https://x.com/i/status/123"))

    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(webSpace), originalURL: webSpace,
        canUseChat: false, canListenSpaces: false) == webSpace)
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customSpace), originalURL: customSpace,
        canUseChat: false, canListenSpaces: false) == webSpace)
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customBroadcast), originalURL: customBroadcast,
        canUseChat: false, canListenSpaces: false)
        == URL(string: "https://x.com/i/broadcasts/1vOGwMNP"))
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(webChat), originalURL: webChat,
        canUseChat: false, canListenSpaces: false) == webChat)
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customChat), originalURL: customChat,
        canUseChat: false, canListenSpaces: false) == URL(string: "https://x.com/messages/conv-1"))
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customMessages), originalURL: customMessages,
        canUseChat: false, canListenSpaces: false) == URL(string: "https://x.com/messages"))
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(post), originalURL: post,
        canUseChat: false, canListenSpaces: false) == nil)
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customSpace), originalURL: customSpace,
        canUseChat: true, canListenSpaces: true) == nil)
    #expect(
      UnavailableRouteFallback.webURL(
        for: LinkResolver.resolve(customChat), originalURL: customChat,
        canUseChat: true, canListenSpaces: true) == nil)
  }

  @Test @MainActor func aPinnedTimelineStaysWhilePinsAreBeingRead() {
    let scene = SceneNavigation()
    scene.bind(account)
    scene.syncPinned(["list-1"])
    scene.showPinned("list-1")
    scene.syncPinned([], settled: false)
    #expect(scene.homePinned == "list-1")
    scene.syncPinned([])
    #expect(scene.homePinned == nil)
  }

  @Test func searchIsListedWhereTheBarShowsIt() throws {
    let saved = try #require(TabBarConfiguration([.search, .home, .bookmarks]))
    #expect(saved.displayOrder.tabs == [.home, .bookmarks, .search])
    #expect(TabBarConfiguration.defaultValue.displayOrder.isDefault)
    #expect(TabBarConfiguration.defaultValue.isDefault && !saved.isDefault)
    let without = try #require(TabBarConfiguration([.bookmarks, .home]))
    #expect(without.displayOrder == without)
  }
}

import Foundation
import Observation
import RoostDomain
import RoostIdentity
import RoostProtocol
import Testing

@testable import RoostUI

struct HomeReadingPolicyTests {
  @Test func homeReselectionUsesActualTopAndOwnsOnlyOneReturnAnchor() {
    let anchor = ViewportAnchor(entryID: "middle", offset: 21)
    var policy = HomeReselectionState()
    #expect(
      policy.select(mode: .topThenRefresh, atTop: false, animating: false, anchor: anchor)
        == .top(refresh: false))
    #expect(
      policy.select(mode: .topThenRefresh, atTop: true, animating: false, anchor: anchor)
        == .top(refresh: true))
    #expect(
      policy.select(mode: .topAndRefresh, atTop: false, animating: true, anchor: anchor) == .none)
    #expect(
      policy.select(mode: .topAndRefresh, atTop: false, animating: false, anchor: anchor)
        == .top(refresh: true))
    #expect(
      policy.select(mode: .topThenReturn, atTop: false, animating: false, anchor: anchor)
        == .top(refresh: false))
    #expect(
      policy.select(mode: .topThenReturn, atTop: true, animating: false, anchor: nil)
        == .restore(anchor))
    #expect(
      policy.select(mode: .topThenReturn, atTop: true, animating: false, anchor: nil) == .none)
    _ = policy.select(mode: .topThenReturn, atTop: false, animating: false, anchor: anchor)
    policy.reset()
    #expect(policy.returnAnchor == nil)
  }
  @Test func chromeIgnoresProgrammaticChangesAndUsesDirectionalHysteresis() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double, user: Bool = true) {
      policy.observe(
        offset: offset, userScrolling: user, mode: .titleAndTabs, enabled: true,
        scrollableDistance: 1_000)
    }
    scroll(100, user: false)
    scroll(163)
    #expect(!policy.hidden)
    scroll(164)
    #expect(policy.hidden)
    scroll(210)  // layout change following toolbar visibility
    scroll(195)
    #expect(policy.hidden)
    scroll(185)
    #expect(!policy.hidden)
    scroll(500, user: false)
    #expect(!policy.hidden)
    scroll(565)
    #expect(policy.hidden)
    scroll(0)
    #expect(!policy.hidden)
    policy.observe(
      offset: 800, userScrolling: true, mode: .titleAndTabs, enabled: false,
      scrollableDistance: 1_000)
    #expect(!policy.hidden)
  }
  @Test func chromeCoversPostFeedsButKeepsDetailAndDirectoryNavigation() {
    let account = AccountID(userID: "fixture")
    for kind in [
      TimelineKind.home, .bookmarks, .notifications, .list, .community, .topic, .custom,
      .likes, .user, .userName, .userPosts, .search,
    ] {
      #expect(ReadingChromeState.supports(QueryIdentity(account: account, timeline: kind)))
    }
    for kind in [
      TimelineKind.post, .lists, .communities, .userDirectory, .listMembers,
      .postInteractions, .editHistory,
    ] {
      #expect(!ReadingChromeState.supports(QueryIdentity(account: account, timeline: kind)))
    }
    // Search names its categories by X's product values: people and lists are directories.
    for child in ["user", "list"] {
      #expect(
        !ReadingChromeState.supports(
          QueryIdentity(account: account, timeline: .search, child: child)))
    }
    for child in ["live", "image", "video"] {
      #expect(
        ReadingChromeState.supports(
          QueryIdentity(account: account, timeline: .search, child: child)))
    }
  }

  @Test @MainActor func aPageThatSwitchesItsQueryTakesItsOldHideWithIt() {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let chrome = ReadingChromeCoordinator(owner: owner)
    func request(_ page: UUID, hidden: Bool) -> ReadingChromeRequest {
      ReadingChromeRequest(
        page: page, owner: owner, tab: .home, depth: 0, hidden: hidden,
        hidesTabs: true, active: true)
    }
    let forYou = request(UUID(), hidden: true)
    chrome.update(forYou, replacing: forYou)
    #expect(chrome.hides(owner: owner, tab: .home, depth: 0, tabs: true))
    // Choosing Following resets the page: new identity, bars shown.
    chrome.update(request(UUID(), hidden: false), replacing: forYou)
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 0))
  }

  @Test @MainActor func barsUseCurrentDestinationAndInactiveSectionsCannotOverrideIt() {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let chrome = ReadingChromeCoordinator(owner: owner)
    let page = UUID()
    func request(_ page: UUID, active: Bool = true, tabs: Bool = true) -> ReadingChromeRequest {
      ReadingChromeRequest(
        page: page, owner: owner, tab: .home, depth: 1, hidden: true,
        hidesTabs: tabs, active: active)
    }
    chrome.update(request(page))
    chrome.update(request(UUID(), active: false))
    #expect(chrome.hides(owner: owner, tab: .home, depth: 1, tabs: true))
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 0, tabs: true))
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 2, tabs: true))
    #expect(!chrome.hides(owner: owner, tab: .bookmarks, depth: 1, tabs: true))
    chrome.update(request(page, tabs: false))
    #expect(chrome.hides(owner: owner, tab: .home, depth: 1))
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 1, tabs: true))
    chrome.update(request(page, active: false))
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 1))
    chrome.update(request(page))
    chrome.retire(page: page, owner: owner)
    #expect(!chrome.hides(owner: owner, tab: .home, depth: 1))
  }

  @Test @MainActor func chromeCoordinatorIsolatesObservationPerTabAndDepth() async {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let chrome = ReadingChromeCoordinator(owner: owner)
    let page = UUID()
    func track(_ read: () -> Void) -> (
      stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
    ) {
      let changes = AsyncStream<Void>.makeStream()
      withObservationTracking(read) { changes.continuation.yield(()) }
      return changes
    }
    func count(_ changes: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation))
      async -> Int
    {
      changes.continuation.finish()
      var total = 0
      for await _ in changes.stream { total += 1 }
      return total
    }

    let home = track { _ = chrome.hides(owner: owner, tab: .home, depth: 0) }
    let search = track { _ = chrome.hides(owner: owner, tab: .search, depth: 0) }
    let pushedHome = track { _ = chrome.hides(owner: owner, tab: .home, depth: 1) }
    chrome.update(
      ReadingChromeRequest(
        page: page, owner: owner, tab: .home, depth: 0, hidden: true, hidesTabs: true, active: true)
    )
    #expect(await count(home) == 1)
    #expect(await count(search) == 0)
    #expect(await count(pushedHome) == 0)

    // Changing only `hidesTabs` must not notify the navigation-bar (`tabs: false`) observer.
    let navBar = track { _ = chrome.hides(owner: owner, tab: .home, depth: 0, tabs: false) }
    let tabBar = track { _ = chrome.hides(owner: owner, tab: .home, depth: 0, tabs: true) }
    chrome.update(
      ReadingChromeRequest(
        page: page, owner: owner, tab: .home, depth: 0, hidden: true, hidesTabs: false, active: true
      ))
    #expect(await count(navBar) == 0)
    #expect(await count(tabBar) == 1)
  }

  @Test @MainActor func oldAccountChromeRequestsCannotAffectTheNewSession() {
    let old = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let next = AccountRef(id: old.id, sessionGeneration: 2)
    let chrome = ReadingChromeCoordinator(owner: old)
    let page = UUID()
    func request(_ owner: AccountRef) -> ReadingChromeRequest {
      ReadingChromeRequest(
        page: page, owner: owner, tab: .home, depth: 0, hidden: true,
        hidesTabs: true, active: true)
    }
    chrome.update(request(old))
    let nextChrome = ReadingChromeCoordinator(owner: next)
    #expect(!nextChrome.hides(owner: next, tab: .home, depth: 0))
    nextChrome.update(request(next))
    nextChrome.update(request(old))
    nextChrome.retire(page: page, owner: old)
    #expect(nextChrome.hides(owner: next, tab: .home, depth: 0, tabs: true))
    #expect(!nextChrome.hides(owner: old, tab: .home, depth: 0))
  }
  @Test func chromeIgnoresBottomBounceAndRepeatedBarLayoutChanges() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double, layout: Bool = false) {
      policy.observe(
        offset: offset, userScrolling: true, mode: .titleAndTabs, enabled: true,
        scrollableDistance: 1_000, layoutChanged: layout)
    }
    scroll(0)
    scroll(100)
    #expect(policy.hidden)
    scroll(80, layout: true)
    scroll(50, layout: true)
    #expect(policy.hidden)
    scroll(800)
    scroll(1_080)
    scroll(1_000)
    #expect(policy.hidden)
    scroll(975)
    #expect(!policy.hidden)
    scroll(0)
    #expect(!policy.hidden)
  }
  /// Recorded on iOS 27: while the bars resize, the scroll view reports the drag's offset and
  /// then the offset where the bars changed, within one frame.
  @Test func barResizeEchoOfTheToggleOffsetIsNotAReverseGesture() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double, layout: Bool = false) {
      policy.observe(
        offset: offset, userScrolling: true, mode: .titleAndTabs, enabled: true,
        scrollableDistance: 30_000, layoutChanged: layout)
    }
    scroll(1_784)
    scroll(1_848.3)
    #expect(policy.hidden)
    scroll(1_848.3, layout: true)
    scroll(1_884.3, layout: true)
    scroll(1_848.3)
    #expect(policy.hidden)
    scroll(1_867, layout: true)
    scroll(1_848.3)
    scroll(1_857.7)
    #expect(policy.hidden)
    scroll(1_830)
    #expect(!policy.hidden)
  }
  @Test func chromeKeepsShortFeedsVisibleAndRespectsSavedModes() {
    var policy = ReadingChromeState()
    for mode in HomeChrome.allCases {
      for offset in [0.0, 100, 200] {
        policy.observe(
          offset: offset, userScrolling: true, mode: mode, enabled: true, scrollableDistance: 60)
        #expect(!policy.hidden)
      }
    }
    for mode in HomeChrome.allCases {
      policy.reset()
      for offset in [0.0, 100, 200] {
        policy.observe(
          offset: offset, userScrolling: true, mode: mode, enabled: true, scrollableDistance: 1_000)
      }
      #expect(policy.hidden == (mode != .never))
      policy.observe(
        offset: 250, userScrolling: true, mode: mode, enabled: false, scrollableDistance: 1_000)
      #expect(!policy.hidden)
    }
  }

  @Test func lazyBottomEstimatesDoNotTurnADownwardFlickIntoAReverseGesture() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double, bottom: Double) {
      policy.observe(
        offset: offset, userScrolling: true, mode: .titleAndTabs, enabled: true,
        scrollableDistance: bottom)
    }
    scroll(0, bottom: 1278)
    scroll(1847, bottom: 1278)
    #expect(policy.hidden)
    for (offset, bottom) in [
      (1847.0, 1170.0), (612, 612), (2226, 549), (2226, 964), (964, 563), (563, 563),
    ] {
      scroll(offset, bottom: bottom)
      #expect(policy.hidden)
    }
    scroll(538, bottom: 563)
    #expect(!policy.hidden)
  }

  @Test func inertialReboundKeepsBarsHiddenUntilANewReverseGesture() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double) {
      policy.observe(
        offset: offset, userScrolling: true, mode: .titleAndTabs, enabled: true,
        scrollableDistance: 600, coasting: true)
    }
    scroll(0)
    scroll(100)
    #expect(policy.hidden)
    for offset in [200.0, 600, 650, 580, 540, 526] {
      scroll(offset)
      #expect(policy.hidden)
    }
    // The new gesture may deliver its first geometry sample already decelerating.
    policy.scrollPhaseChanged(coasting: false)
    scroll(480)
    #expect(!policy.hidden)
    policy.scrollPhaseChanged(coasting: false)
    scroll(550)
    #expect(policy.hidden)
    scroll(0)
    #expect(!policy.hidden)
  }
  @Test func flickVelocityOverridesAnOppositeLazyLayoutCorrection() {
    var policy = ReadingChromeState()
    func scroll(_ offset: Double, coasting: Bool = true) {
      policy.observe(
        offset: offset, userScrolling: coasting, mode: .titleAndTabs, enabled: true,
        scrollableDistance: 100_000, coasting: coasting)
    }
    scroll(1_000, coasting: false)
    policy.scrollPhaseChanged(coasting: true, velocity: 1_200)
    scroll(800)  // The lazy stack revises heights before the first moving frame.
    #expect(!policy.hidden)
    scroll(900)
    #expect(policy.hidden)
    scroll(700)
    #expect(policy.hidden)
    policy.scrollPhaseChanged(coasting: false)
    policy.scrollPhaseChanged(coasting: true, velocity: -600)
    scroll(900)
    #expect(policy.hidden)
    scroll(850)
    #expect(!policy.hidden)
  }

  @Test func duplicateProjectionPreservesQuotesConversationsAndRecommendationClassification() {
    let owner = AccountRef(id: AccountID(userID: "fixture"), sessionGeneration: 1)
    let query = QueryIdentity(account: owner.id, timeline: .home)
    func row(
      _ entry: String, _ post: String, context: Bool = false, purpose: TimelineModulePurpose? = nil
    ) -> TimelineEntryRow {
      let value = PostRowModel(
        id: PostIdentity(postID: post), owner: owner, revision: 1,
        author: nil, text: AttributedString(entry), createdAt: nil, counts: [:], media: [],
        quote: nil, repostedBy: nil, article: nil, available: true)
      return TimelineEntryRow(
        id: EntryIdentity(query: query, entryID: entry), pinned: false,
        children: [TimelineChildRow(id: entry, content: .post(value))], occurrences: [],
        purpose: purpose, preservesContext: context)
    }
    let input = [
      row("first", "p"), row("repost", "p"), row("quote", "q"),
      row("conversation", "p", context: true),
      row("suggested", "r", purpose: .followRecommendation),
    ]
    let all = ReadingProjection(input, options: .init(hideRecommendedFollows: false))
    #expect(all.rows == input)
    let projected = ReadingProjection(input, options: .init(deduplicate: true))
    #expect(projected.rows.map(\.id.entryID) == ["first", "quote", "conversation"])
    #expect(projected.aliases == ["repost": "first"])
    #expect(input.count == 5)
  }
}

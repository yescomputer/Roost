import Foundation
import RoostDomain
import RoostIdentity
import RoostLinks
import Testing

@testable import RoostUI

struct AppOpeningRequestsTests {
  @Test @MainActor func coldOpeningWaitsForAnAccountAndIsConsumedOnce() throws {
    let requests = AppOpeningRequests()
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    try requests.submit(.compose("Prefill 中文\nsecond line"))
    #expect(requests.take(for: owner) == nil)
    requests.bind(owner)
    #expect(requests.take(for: owner) == .compose("Prefill 中文\nsecond line"))
    #expect(requests.take(for: owner) == nil && requests.pending == nil)
  }
  @Test @MainActor func accountOrSessionChangeDiscardsABoundEditorRequest() throws {
    let requests = AppOpeningRequests()
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    requests.bind(owner)
    try requests.submit(.compose("Old account's text"))
    let next = AccountRef(id: owner.id, sessionGeneration: 2)
    #expect(requests.take(for: next) == nil)
    requests.bind(next)
    #expect(requests.pending == nil)
    try requests.submit(.tab(.bookmarks))
    requests.bind(nil)
    #expect(requests.pending == nil)
  }
  @Test @MainActor func aSecondOrOversizedRequestCannotReplacePendingText() throws {
    let requests = AppOpeningRequests()
    try requests.submit(.compose("Keep this"))
    #expect(throws: AppOpeningError.self) { try requests.submit(.compose("Replacement")) }
    #expect(requests.pending?.action == .compose("Keep this"))
    let empty = AppOpeningRequests()
    #expect(throws: AppOpeningError.self) {
      try empty.submit(.compose(String(repeating: "字", count: 30_000)))
    }
    #expect(empty.pending == nil)
  }
  @Test @MainActor func tabOpeningUsesTheExistingNavigationAndClearsOnlyItsDestinationStack() throws
  {
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    let requests = AppOpeningRequests()
    requests.bind(owner)
    let navigation = SceneNavigation()
    navigation.bind(owner)
    navigation.bookmarks.path = [.post(PostIdentity(postID: "old"))]
    navigation.home.path = [.post(PostIdentity(postID: "keep"))]
    try requests.submit(.tab(.bookmarks))
    guard case .tab(let tab) = requests.take(for: owner) else {
      Issue.record("Missing tab request")
      return
    }
    navigation.open(.tab(tab))
    #expect(navigation.selectedTab == .bookmarks && navigation.bookmarks.path.isEmpty)
    #expect(navigation.home.path.count == 1)
  }
  @Test @MainActor func onlyTheMainWindowActivatedLastTakesRequests() throws {
    let requests = AppOpeningRequests()
    let first = UUID()
    let second = UUID()
    requests.bringForward(mainWindow: first)
    requests.bringForward(mainWindow: second)
    #expect(requests.takesRequests(in: second) && !requests.takesRequests(in: first))
    // Coming back to the front moves a window to the end without duplicating it.
    requests.bringForward(mainWindow: first)
    requests.bringForward(mainWindow: first)
    #expect(requests.mainWindows == [second, first])
    #expect(requests.takesRequests(in: first) && !requests.takesRequests(in: second))
    // Closing the front window hands requests back to the one active before it.
    requests.remove(mainWindow: first)
    #expect(requests.takesRequests(in: second))
  }
  @Test @MainActor func aPostWindowInFrontOpensOrShowsExactlyOneMainWindow() throws {
    let requests = AppOpeningRequests()
    #expect(requests.claimMainWindow() == nil)
    try requests.submit(.compose("From a post window"))
    guard case .open = requests.claimMainWindow() else {
      Issue.record("No main window open: a post window opens one")
      return
    }
    #expect(requests.claimMainWindow() == nil)
    let window = UUID()
    var shown: [UUID] = []
    requests.register(mainWindow: window) { shown.append(window) }
    requests.bringForward(mainWindow: window)
    let owner = AccountRef(id: AccountID(userID: "reader"), sessionGeneration: 1)
    requests.bind(owner)
    #expect(requests.take(for: owner) == .compose("From a post window"))
    #expect(requests.claimMainWindow() == nil)
    // The main window is behind a post window when the next request arrives: show it, once.
    try requests.submit(.tab(.bookmarks))
    guard case .show(let show) = requests.claimMainWindow() else {
      Issue.record("A main window is open behind: a post window brings it forward")
      return
    }
    show()
    #expect(shown == [window])
    #expect(requests.claimMainWindow() == nil)
    // Once it closes, the next waiting request opens a new one.
    requests.remove(mainWindow: window)
    requests.bringForward(mainWindow: UUID())
    requests.remove(mainWindow: requests.mainWindows[0])
    guard case .open = requests.claimMainWindow() else {
      Issue.record("Every main window closed: a post window opens one")
      return
    }
  }
  @Test(arguments: [
    "https://x.com/reader/status/opaque?tracking=ignored",
    "https://twitter.com/reader/status/123/photo/2",
    "https://mobile.x.com/i/web/status/123/video/1",
    "https://x.com/Reader", "https://x.com/i/user/opaque-user", "https://x.com/i/lists/opaque-list",
    "https://x.com/i/communities/community", "https://x.com/i/bookmarks",
    "https://x.com/notifications", "https://x.com/search?q=caf%C3%A9&f=live",
  ])
  func safariMappingResolvesToTheSameNativeDestination(_ source: String) throws {
    let input = try #require(URL(string: source))
    let output = try #require(LinkGrammar.openingURL(for: input))
    #expect(LinkResolver.resolve(input) == LinkResolver.resolve(output))
    #expect(output.scheme == "roost")
  }
}

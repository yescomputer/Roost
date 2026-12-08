import AppIntents
import RoostDomain
import RoostIdentity
import RoostUI
import Testing

@testable import Roost

@MainActor struct RoostOpeningIntentsTests {
  @Test func postIntentQueuesExactTextForTheCurrentAccount() async throws {
    let owner = AccountRef(id: AccountID(userID: "shortcut-fixture"), sessionGeneration: 1)
    let requests = AppOpeningRequests()
    requests.bind(owner)
    let text = "A short note 中文\nwith another line"
    let intent = PostIntent(requests: requests, content: text)
    _ = try await intent.perform()
    #expect(requests.pending?.action == .compose(text))
    #expect(requests.pending?.owner == owner)
    #expect(PostIntent.openAppWhenRun)
    if #available(iOS 26.0, *) { #expect(PostIntent.supportedModes == .foreground) }
    #expect(requests.take(for: owner) == .compose(text))
    #expect(requests.take(for: owner) == nil)
  }
  @Test func tabIntentQueuesEveryOfferedTab() async throws {
    let requests = AppOpeningRequests()
    let owner = AccountRef(id: AccountID(userID: "shortcut-fixture"), sessionGeneration: 1)
    requests.bind(owner)
    #expect(
      RoostIntentTab.allCases.map(\.rawValue) == [
        "home", "search", "notifications", "bookmarks", "lists", "communities", "drafts", "history",
        "likes",
      ])
    for tab in RoostIntentTab.allCases {
      _ = try await TabIntent(requests: requests, tab: tab).perform()
      #expect(requests.take(for: owner) == .tab(tab.appTab))
    }
    #expect(TabIntent.openAppWhenRun)
    if #available(iOS 26.0, *) { #expect(TabIntent.supportedModes == .foreground) }
  }
  /// Two App Shortcuts, well under the system's limit of ten; their phrases are checked
  /// against AppShortcuts.xcstrings by check-localization.py.
  @Test func appShortcutsOfferComposingAndOpeningATab() {
    #expect(RoostShortcuts.appShortcuts.count == 2)
  }
}

import RoostIdentity
import Testing

@testable import RoostUI

struct ListDirectoryModuleTitleTests {
  private let account = AccountID(userID: "lists-owner")

  @Test func yourListsHeaderIsNotRepeatedUnderTheSameSegment() {
    let yours = QueryIdentity(account: account, timeline: .lists)
    #expect(ListDirectoryModuleTitle.shown("Your Lists", query: yours) == nil)
    #expect(ListDirectoryModuleTitle.shown(" your lists ", query: yours) == nil)
    // X's suggestions keep their own header on the same page.
    #expect(
      ListDirectoryModuleTitle.shown("Discover new Lists", query: yours) == "Discover new Lists")
    #expect(ListDirectoryModuleTitle.shown(nil, query: yours) == nil)
  }

  @Test func membershipsHeaderIsHiddenOnlyOnTheAccountsOwnSegment() {
    let mine = QueryIdentity(
      account: account, timeline: .userLists, owner: account.userID, child: "memberships")
    #expect(ListDirectoryModuleTitle.shown("Lists you're on", query: mine) == nil)
    // Another account's lists page has no segment naming it; the header stays.
    let theirs = QueryIdentity(
      account: account, timeline: .userLists, owner: "someone-else", child: "memberships")
    #expect(ListDirectoryModuleTitle.shown("Lists you're on", query: theirs) == "Lists you're on")
    let home = QueryIdentity(account: account, timeline: .home, sort: "latest")
    #expect(ListDirectoryModuleTitle.shown("Your Lists", query: home) == "Your Lists")
  }
}

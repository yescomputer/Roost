import Foundation
import RoostIdentity
import RoostUI
import Testing

@testable import RoostDomain

struct DrawerAccountShortcutTests {
  private func account(_ id: String, status: SessionStatus = .ready) -> AccountSessionSnapshot {
    AccountSessionSnapshot(
      registration: AccountRegistration(
        id: AccountID(userID: id), loginContextID: UUID(), username: "user_" + id),
      reference: AccountRef(id: AccountID(userID: id), sessionGeneration: 1),
      status: status, diagnostic: nil)
  }

  @Test func theFirstTwoOtherAccountsInThePanelsOrderAreOffered() {
    let accounts = [account("a"), account("b"), account("c"), account("d")]
    // The current account is never offered; the panel's order is kept.
    #expect(
      DrawerAccountShortcut.shortcuts(in: accounts, current: AccountID(userID: "b")).map(\.id)
        == [AccountID(userID: "a"), AccountID(userID: "c")])
    #expect(
      DrawerAccountShortcut.shortcuts(in: accounts, current: AccountID(userID: "a")).map(\.id)
        == [AccountID(userID: "b"), AccountID(userID: "c")])
    // With one account there is nothing to offer; with two, the other one.
    #expect(
      DrawerAccountShortcut.shortcuts(in: [account("a")], current: AccountID(userID: "a"))
        .isEmpty)
    #expect(
      DrawerAccountShortcut.shortcuts(
        in: [account("a"), account("b")], current: AccountID(userID: "b")
      ).map(\.id) == [AccountID(userID: "a")])
  }

  @Test func onlyReadyAccountsSwitchAtOnceAndTheOthersOpenTheAccountPanel() {
    let accounts = [
      account("current"), account("again", status: .recoverableInvalidSession),
      account("ready"), account("later"),
    ]
    let offered = DrawerAccountShortcut.shortcuts(
      in: accounts, current: AccountID(userID: "current"))
    #expect(offered.map(\.action) == [.openPanel, .switchAccount])
    for status in [SessionStatus.initializing, .recoverableInvalidSession, .signingOut] {
      let one = DrawerAccountShortcut.shortcuts(
        in: [account("current"), account("other", status: status)],
        current: AccountID(userID: "current"))
      #expect(one.map(\.action) == [.openPanel])
    }
  }

  @Test func placeholdersShowTheFirstLetterOfTheUsernameOrName() {
    #expect(DrawerAccountShortcut.initial(username: "roost_reader", name: "Someone") == "R")
    #expect(DrawerAccountShortcut.initial(username: nil, name: " écrivain") == "É")
    #expect(DrawerAccountShortcut.initial(username: "", name: "读者") == "读")
    #expect(DrawerAccountShortcut.initial(username: nil, name: nil) == "?")
  }
}

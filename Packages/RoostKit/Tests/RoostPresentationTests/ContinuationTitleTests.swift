import RoostIdentity
import SwiftUI
import Testing

@testable import RoostUI

@MainActor
struct ContinuationTitleTests {
  private let account = AccountID(userID: "continuation")

  @Test func exploreListsAskForMoreRatherThanOlderPosts() {
    for timeline in [TimelineKind.explore, .exploreSegment] {
      let query = QueryIdentity(account: account, timeline: timeline, owner: "segment")
      #expect(TimelinePageView.appendContinuationTitle(for: query) == "Load more")
    }
    let home = QueryIdentity(account: account, timeline: .home, sort: "latest")
    #expect(TimelinePageView.appendContinuationTitle(for: home) == "Load older posts")
  }
}

import RoostDomain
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

  @Test func listResultsAndArticlesNameWhatTheyLoad() {
    func title(_ timeline: TimelineKind, child: String?) -> LocalizedStringKey {
      TimelinePageView.appendContinuationTitle(
        for: QueryIdentity(account: account, timeline: timeline, child: child))
    }
    #expect(title(.search, child: "list") == "Load more lists")
    #expect(title(.search, child: "user") == "Load more people")
    #expect(title(.search, child: nil) == "Load older posts")
    let articles = ProfileSection.articles.rawValue
    #expect(title(.user, child: articles) == "Load more articles")
    #expect(title(.userName, child: articles) == "Load more articles")
    #expect(title(.user, child: ProfileSection.replies.rawValue) == "Load older posts")
  }
}

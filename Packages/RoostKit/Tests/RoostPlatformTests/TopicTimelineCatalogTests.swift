import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct TopicTimelineCatalogTests {
  @Test func tagQueriesBindIdentityAndExcludeSnoozeAndRefreshCursors() throws {
    let browser = try BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime)
    let catalog = ReviewedTimelineCatalog()
    let owner = AccountID(userID: "synthetic-a")
    let query = QueryIdentity(account: owner, timeline: .topic, owner: "0007/+opaque")
    let profile = try #require(catalog.profile(for: query, browser: browser))
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: TimelineCursor(token: "stale"))
    )
    #expect(refresh.variables["tag"] == .string("0007/+opaque"))
    #expect(refresh.variables["cursor"] == nil && refresh.variables["topicIds"] == nil)
    #expect(profile.endpoint.key.profileVersion == 3)
    let append = try profile.payload(
      TimelinePageRequest(
        query: query, direction: .append, cursor: TimelineCursor(token: "opaque-cursor")))
    #expect(append.variables["tag"] == refresh.variables["tag"])
    #expect(append.variables["cursor"] == .string("opaque-cursor"))
    let other = QueryIdentity(account: owner, timeline: .topic, owner: "other")
    #expect(throws: (any Error).self) {
      try profile.payload(TimelinePageRequest(query: other, direction: .refresh, cursor: nil))
    }
    #expect(throws: (any Error).self) {
      try profile.payload(TimelinePageRequest(query: query, direction: .prepend, cursor: nil))
    }
    #expect(
      catalog.profile(
        for: QueryIdentity(account: owner, timeline: .topic, owner: "x", excludedTopicIDs: ["x"]),
        browser: browser) == nil)
    #expect(query != other)
    #expect(query != QueryIdentity(account: owner, timeline: .home, sort: "ranked"))
    #expect(
      query
        != QueryIdentity(
          account: AccountID(userID: "synthetic-b"), timeline: .topic, owner: "0007/+opaque"))
  }
  @Test func managementDirectoryHasNoSearchOrPaginationVariables() throws {
    let browser = try BrowserProfile(userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime)
    let query = QueryIdentity(account: AccountID(userID: "synthetic-a"), timeline: .pinnable)
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    #expect(profile.shape == .pinnableTimelines && !profile.acceptsCursor && profile.transactionIDs)
    #expect(
      try profile.payload(TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
        .variables.isEmpty)
    #expect(throws: (any Error).self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append, cursor: TimelineCursor(token: "wrong")))
    }
  }
}

import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct EditHistoryCatalogTests {
  @Test func publicHistoryHasOnlyAnObservedRefreshWithNoCursorOrWrite() throws {
    let browser = try BrowserProfile(
      userAgent: "Synthetic Safari", acceptLanguage: "en", source: .fallback)
    let query = QueryIdentity(
      account: AccountID(userID: "viewer"), timeline: .editHistory, owner: "latest")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    #expect(profile.endpoint.key.contractID == "RWEB-043" && profile.shape == .editHistory)
    #expect(!profile.acceptsCursor)
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(
      payload.variables == [
        "tweetId": .string("latest"), "withQuickPromoteEligibilityTweetFields": .bool(true),
      ])
    #expect(payload.fieldToggles == nil)
    for direction in [LoadDirection.append, .prepend] {
      #expect(throws: TimelineReadError.self) {
        try profile.payload(TimelinePageRequest(query: query, direction: direction, cursor: nil))
      }
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .refresh, cursor: TimelineCursor(token: "foreign")))
    }
    #expect(
      ReviewedTimelineCatalog().profile(
        for: QueryIdentity(account: query.account, timeline: .editHistory), browser: browser)
        == nil)
    #expect(
      ReviewedTimelineCatalog().profile(
        for: QueryIdentity(
          account: query.account, timeline: .editHistory, owner: "latest", child: "paid"),
        browser: browser) == nil)
  }
}

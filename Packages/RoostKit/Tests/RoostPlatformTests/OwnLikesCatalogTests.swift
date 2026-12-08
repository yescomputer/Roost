import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct OwnLikesCatalogTests {
  private let browser: BrowserProfile

  init() throws {
    browser = try BrowserProfile(
      userAgent: "Synthetic Safari", acceptLanguage: "en", source: .fallback)
  }

  private let account = AccountID(userID: "viewer")
  @Test func requestIsBoundToTheOwnAccountAndNeverReusesRefreshCursor() throws {
    let query = QueryIdentity(account: account, timeline: .likes, owner: "viewer")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    #expect(profile.endpoint.key.contractID == "RWEB-040" && profile.shape == .ownLikes)
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: TimelineCursor(token: "old")))
    #expect(payload.variables["userId"] == .string("viewer"))
    #expect(payload.variables["count"] == .integer(20) && payload.variables["cursor"] == nil)
    #expect(payload.variables["includePromotedContent"] == .bool(false))
    #expect(profile.acceptsCursor)
    let older = try profile.payload(
      TimelinePageRequest(
        query: query, direction: .append,
        cursor: TimelineCursor(token: "observed-next", context: "own-likes:viewer")))
    #expect(older.variables["userId"] == .string("viewer"))
    #expect(older.variables["cursor"] == .string("observed-next"))
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: account, timeline: .likes, owner: "another"),
          direction: .refresh, cursor: nil))
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append,
          cursor: TimelineCursor(token: "foreign", context: "own-likes:another")))
    }
  }
  @Test func publicProfileAndUnsupportedVariantsHaveNoLikesRequest() {
    for query in [
      QueryIdentity(account: account, timeline: .likes, owner: "another"),
      QueryIdentity(account: account, timeline: .likes),
      QueryIdentity(account: account, timeline: .likes, owner: "viewer", child: "paid"),
      QueryIdentity(account: account, timeline: .likes, owner: "viewer", filter: "other"),
    ] {
      #expect(ReviewedTimelineCatalog().profile(for: query, browser: browser) == nil)
    }
  }
}

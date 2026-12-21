import Foundation
import RoostDomain
import RoostIdentity
import RoostNetworking
import Testing

@testable import RoostLive

/// The request each Following order sends (`RWEB-001.web.1` newest first, `.web.2` popular).
struct FollowingOrderRequestTests {
  private let owner = AccountID(userID: "fixture-reader")
  private var latest: QueryIdentity { QueryIdentity(account: owner, timeline: .home) }
  private var popular: QueryIdentity { TimelineQuery.followingPopular(account: owner).cacheKey }

  private func variables(
    _ query: QueryIdentity, _ direction: LoadDirection, cursor: String? = nil
  ) throws -> [String: JSONValue] {
    let browser = try BrowserProfile(
      userAgent: "SYNTHETIC-WebKit", acceptLanguage: "en", source: .runtime)
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    return try profile.payload(
      TimelinePageRequest(
        query: query, direction: direction, cursor: cursor.map { TimelineCursor(token: $0) })
    ).variables
  }

  @Test func eachOrderSendsItsOwnRankingOnFirstAndFurtherPages() throws {
    for (query, ranking) in [(latest, false), (popular, true)] {
      let first = try variables(query, .refresh)
      #expect(first["enableRanking"] == .bool(ranking))
      #expect(first["requestContext"] == .string("launch") && first["cursor"] == nil)
      let next = try variables(query, .append, cursor: "synthetic-bottom")
      #expect(next["enableRanking"] == .bool(ranking))
      #expect(next["cursor"] == .string("synthetic-bottom"))
    }
    // Latest is byte for byte the request it always was.
    let first = try variables(latest, .refresh)
    #expect(
      first == [
        "count": .integer(20), "enableRanking": .bool(false),
        "includePromotedContent": .bool(true), "requestContext": .string("launch"),
      ])
  }
}

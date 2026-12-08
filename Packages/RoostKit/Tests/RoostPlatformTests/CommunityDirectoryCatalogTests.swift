import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

/// Each community directory sends exactly its reviewed request, bound to the query.
struct CommunityDirectoryCatalogTests {
  private let browser: BrowserProfile

  init() throws {
    browser = try BrowserProfile(
      userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime)
  }

  private let account = AccountID(userID: "synthetic-account")

  private func profile(_ query: QueryIdentity) -> TimelineRequestProfile? {
    ReviewedTimelineCatalog().profile(for: query, browser: browser)
  }
  private func refresh(_ query: QueryIdentity) throws -> [String: JSONValue] {
    let profile = try #require(profile(query))
    return try profile.payload(TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
      .variables
  }
  private func append(_ query: QueryIdentity, context: String? = nil) throws -> [String: JSONValue]
  {
    let profile = try #require(profile(query))
    let cursor = TimelineCursor(
      token: "next", context: context ?? ScopedDirectoryNormalizer.cursorContext(query))
    return try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: cursor)
    )
    .variables
  }

  @Test func mediaPagesWithinItsCommunity() throws {
    let query = QueryIdentity(account: account, timeline: .communityMedia, owner: "0042")
    #expect(profile(query)?.endpoint.key.contractID == "RWEB-052")
    #expect(
      try refresh(query) == [
        "communityId": .string("0042"), "count": .integer(20), "withCommunity": .bool(true),
      ])
    #expect(try append(query)["cursor"] == .string("next"))
    #expect(throws: (any Error).self) { try append(query, context: "another") }
  }

  @Test func membersStartFromAnExplicitNullCursorAndModeratorsDoNotPage() throws {
    let members = QueryIdentity(account: account, timeline: .communityMembers, owner: "0042")
    #expect(profile(members)?.endpoint.key.contractID == "RWEB-053")
    #expect(profile(members)?.shape == .communityMemberSlice)
    #expect(try refresh(members) == ["communityId": .string("0042"), "cursor": .null])
    #expect(try append(members) == ["communityId": .string("0042"), "cursor": .string("next")])
    let moderators = QueryIdentity(
      account: account, timeline: .communityMembers, owner: "0042", child: "moderators")
    #expect(profile(moderators)?.endpoint.key.contractID == "RWEB-054")
    #expect(
      try refresh(moderators) == [
        "communityId": .string("0042"), "count": .integer(20), "cursor": .null,
      ])
    #expect(throws: (any Error).self) { try append(moderators) }
    #expect(
      profile(
        QueryIdentity(account: account, timeline: .communityMembers, owner: "0042", child: "x"))
        == nil)
  }

  @Test(arguments: [("top", "Likes"), ("latest", "Recency")])
  func searchNamesItsTextOrderAndTimeline(_ sort: String, _ mode: String) throws {
    let query = QueryIdentity(
      account: account, timeline: .communitySearch, owner: "0042", sort: sort,
      filter: "swift ui")
    let variables = try refresh(query)
    #expect(profile(query)?.endpoint.key.contractID == "RWEB-055")
    #expect(variables["communityId"] == .string("0042"))
    #expect(variables["query"] == .string("swift ui"))
    #expect(variables["timelineRankingMode"] == .string(mode))
    #expect(variables["timelineId"] == .string("communityTweetSearch-0042-swift ui-" + mode))
    #expect(variables["cursor"] == .null && variables["withCommunity"] == .bool(false))
    #expect(throws: (any Error).self) { try append(query) }
    #expect(
      profile(
        QueryIdentity(
          account: account, timeline: .communitySearch, owner: "0042", sort: sort, filter: " "))
        == nil)
  }

  @Test func communitiesPagesBelongToTheAccount() throws {
    func feed(_ sort: String) -> QueryIdentity {
      QueryIdentity(
        account: account, timeline: .communitiesFeed, owner: account.userID, sort: sort)
    }
    #expect(profile(feed("recent"))?.endpoint.key.contractID == "RWEB-056")
    #expect(profile(feed("trending"))?.endpoint.key.contractID == "RWEB-057")
    #expect(try refresh(feed("recent")) == ["count": .integer(20), "withCommunity": .bool(true)])
    #expect(try append(feed("trending"))["cursor"] == .string("next"))
    #expect(throws: (any Error).self) {
      try append(feed("trending"), context: ScopedDirectoryNormalizer.cursorContext(feed("recent")))
    }
    #expect(profile(feed("ranked")) == nil)
    #expect(
      profile(
        QueryIdentity(
          account: account, timeline: .communitiesFeed, owner: "another", sort: "recent")) == nil)
    let all = QueryIdentity(
      account: account, timeline: .communitiesExplore, owner: account.userID)
    let topic = QueryIdentity(
      account: account, timeline: .communitiesExplore, owner: account.userID, child: "301")
    #expect(profile(all)?.endpoint.key.contractID == "RWEB-058")
    #expect(try refresh(all)["topicId"] == nil)
    #expect(try refresh(topic)["topicId"] == .string("301"))
    let discovery = QueryIdentity(
      account: account, timeline: .communityDiscovery, owner: account.userID)
    #expect(profile(discovery)?.endpoint.key.contractID == "RWEB-059")
    #expect(try refresh(discovery) == ["withCommunity": .bool(true)])
    #expect(throws: (any Error).self) { try append(discovery) }
    let topics = QueryIdentity(
      account: account, timeline: .communityTopics, owner: account.userID)
    #expect(profile(topics)?.endpoint.key.contractID == "RWEB-060")
    #expect(profile(topics)?.shape == .communityTopics)
    #expect(try refresh(topics).isEmpty)
  }
}

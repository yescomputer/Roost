import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct PostInteractionCatalogTests {
  private let browser: BrowserProfile

  init() throws {
    browser = try BrowserProfile(
      userAgent: "Synthetic Safari", acceptLanguage: "en", source: .fallback)
  }

  private let account = AccountID(userID: "viewer")

  @Test func quotesUseOnlyTheObservedTopOperatorAndCannotAppendOrAcceptAnInjectedQuery() throws {
    let query = QueryIdentity(
      account: account, timeline: .postInteractions, owner: "123456789012345678901",
      child: "quotes")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(profile.endpoint.key.contractID == "XGQL-398" && profile.shape == .postInteractions)
    #expect(!profile.acceptsCursor)
    #expect(payload.variables["rawQuery"] == .string("quoted_tweet_id:123456789012345678901"))
    #expect(payload.variables["querySource"] == .string("tdqt"))
    #expect(payload.variables["product"] == .string("Top"))
    #expect(payload.variables["withQuickPromoteEligibilityTweetFields"] == .bool(false))
    #expect(payload.fieldToggles == nil)
    for direction in [LoadDirection.append, .prepend, .middle("foreign"), .module("foreign")] {
      #expect(throws: TimelineReadError.self) {
        try profile.payload(TimelinePageRequest(query: query, direction: direction, cursor: nil))
      }
    }
    for target in ["42 OR from:other", "42\nfilter:images", "", "42/quotes", "42\"", " 42"] {
      #expect(
        ReviewedTimelineCatalog().profile(
          for: QueryIdentity(
            account: account, timeline: .postInteractions, owner: target, child: "quotes"),
          browser: browser) == nil)
    }
  }

  @Test func repostCursorBelongsToThisAccountPostAndDirectoryAndRefreshDoesNotReuseIt() throws {
    let query = QueryIdentity(
      account: account, timeline: .postInteractions, owner: "opaque-post", child: "reposts")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    #expect(profile.acceptsCursor && profile.endpoint.key.contractID == "RWEB-044")
    let first = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(
      first.variables == [
        "tweetId": .string("opaque-post"), "count": .integer(20), "enableRanking": .bool(true),
        "includePromotedContent": .bool(true),
      ])
    let cursor = TimelineCursor(
      token: "opaque-next",
      context: PostInteractionNormalizer.cursorContext(
        account: account, post: "opaque-post", directory: "reposts"))
    let next = try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: cursor))
    #expect(next.variables["cursor"] == .string("opaque-next"))
    #expect(throws: TimelineReadError.self) {
      try profile.payload(TimelinePageRequest(query: query, direction: .refresh, cursor: cursor))
    }
    for (viewer, post, directory) in [
      (AccountID(userID: "another"), "opaque-post", "reposts"),
      (account, "another-post", "reposts"), (account, "opaque-post", "quotes"),
    ] {
      #expect(throws: NormalizationError.unexpectedIdentity) {
        try profile.payload(
          TimelinePageRequest(
            query: query, direction: .append,
            cursor: TimelineCursor(
              token: "opaque-next",
              context: PostInteractionNormalizer.cursorContext(
                account: viewer, post: post, directory: directory))))
      }
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(
            account: AccountID(userID: "another"), timeline: .postInteractions,
            owner: "opaque-post", child: "reposts"), direction: .refresh, cursor: nil))
    }
    #expect(
      PostInteractionNormalizer.cursorContext(account: account, post: "a:b", directory: "reposts")
        != PostInteractionNormalizer.cursorContext(
          account: AccountID(userID: "viewer:a"), post: "b", directory: "reposts"))
  }

  @Test func ownLikesUsesOnlyTheObservedFirstPageAndRejectsAllCursorVariants() throws {
    let query = QueryIdentity(
      account: account, timeline: .postInteractions, owner: "opaque-own-post", child: "likes")
    let profile = try #require(ReviewedTimelineCatalog().profile(for: query, browser: browser))
    #expect(profile.endpoint.key.contractID == "RWEB-045" && !profile.acceptsCursor)
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(
      payload.variables == [
        "tweetId": .string("opaque-own-post"), "count": .integer(20), "enableRanking": .bool(true),
        "includePromotedContent": .bool(true),
      ])
    #expect(payload.fieldToggles == nil)
    #expect(throws: TimelineReadError.self) {
      try profile.payload(TimelinePageRequest(query: query, direction: .append, cursor: nil))
    }
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .refresh,
          cursor: TimelineCursor(token: "foreign", context: "foreign")))
    }
  }
  @Test func unreviewedVariantsHaveNoRequest() {
    for query in [
      QueryIdentity(
        account: account, timeline: .postInteractions, owner: "42", child: "all-likes"),
      QueryIdentity(account: account, timeline: .postInteractions, child: "reposts"),
      QueryIdentity(
        account: account, timeline: .postInteractions, owner: "42", child: "quotes", sort: "live"),
      QueryIdentity(
        account: account, timeline: .postInteractions, owner: "42", child: "reposts",
        filter: "paid"),
    ] {
      #expect(ReviewedTimelineCatalog().profile(for: query, browser: browser) == nil)
    }
  }
}

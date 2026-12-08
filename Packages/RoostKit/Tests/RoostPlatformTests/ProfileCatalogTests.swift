import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

struct ProfileCatalogTests {
  private let browser: BrowserProfile

  init() throws {
    browser = try BrowserProfile(
      userAgent: "Synthetic Safari", acceptLanguage: "en", source: .fallback)
  }

  private let catalog = ReviewedTimelineCatalog()
  private let account = AccountID(userID: "viewer")

  @Test(arguments: [
    ("replies", "", "RWEB-022"), ("media", "photos", "RWEB-023"), ("media", "videos", "RWEB-024"),
    ("articles", "", "RWEB-041"), ("reposts", "", "RWEB-075"),
  ])
  func eachProfileSectionUsesItsOwnObservedRecord(_ choice: (String, String, String)) throws {
    let (section, filter, contract) = choice
    let query = QueryIdentity(
      account: account, timeline: .userPosts, owner: "opaque-subject", child: section,
      filter: filter)
    let profile = try #require(catalog.profile(for: query, browser: browser))
    #expect(profile.endpoint.key.contractID == contract)
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: TimelineCursor(token: "old")))
    #expect(refresh.variables["userId"] == .string("opaque-subject"))
    #expect(refresh.variables["cursor"] == nil)
    #expect(refresh.variables["count"] == .integer(20))
    #expect(throws: TimelineReadError.self) {
      try profile.payload(
        TimelinePageRequest(query: query, direction: .prepend, cursor: TimelineCursor(token: "top"))
      )
    }
  }

  @Test func articleContinuationIsBoundToTheSubjectAndSection() throws {
    let query = QueryIdentity(
      account: account, timeline: .userPosts, owner: "subject", child: "articles")
    let profile = try #require(catalog.profile(for: query, browser: browser))
    let cursor = TimelineCursor(
      token: "next",
      context: UserProfileNormalizer.cursorContext(
        UserIdentity(userID: "subject"), section: "articles"))
    let page = try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: cursor))
    #expect(page.variables["cursor"] == .string("next"))
    #expect(page.variables["includePromotedContent"] == .bool(true))
    for section in ["replies", "articles"] {
      #expect(throws: NormalizationError.self) {
        try profile.payload(
          TimelinePageRequest(
            query: query, direction: .append,
            cursor: TimelineCursor(
              token: "foreign",
              context: UserProfileNormalizer.cursorContext(
                UserIdentity(userID: "another"), section: section))))
      }
    }
  }

  @Test(arguments: ["followers", "following"])
  func directoriesUseOpaqueSubjectAndCannotAdoptAnotherDirectoryCursor(_ directory: String) throws {
    let query = QueryIdentity(
      account: account, timeline: .userDirectory, owner: "opaque-subject", child: directory)
    let profile = try #require(catalog.profile(for: query, browser: browser))
    #expect(profile.shape == .userDirectory)
    #expect(profile.endpoint.key.contractID == (directory == "followers" ? "RWEB-025" : "RWEB-026"))
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(refresh.variables["userId"] == .string("opaque-subject"))
    #expect(refresh.variables["includePromotedContent"] == .bool(false))
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append,
          cursor: TimelineCursor(
            token: "opaque",
            context: UserDirectoryNormalizer.cursorContext(user: "another", directory: directory))))
    }
  }

  @Test(arguments: [("verified", "RWEB-076"), ("known", "RWEB-077")])
  func newDirectoriesKeepTheObservedGrokFlagFixedAndCannotInventAppend(_ value: (String, String))
    throws
  {
    let query = QueryIdentity(
      account: account, timeline: .userDirectory, owner: "SYNTHETIC-000/+opaque", child: value.0)
    let profile = try #require(catalog.profile(for: query, browser: browser))
    let payload = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
    #expect(profile.endpoint.key.contractID == value.1)
    #expect(payload.variables["userId"] == .string("SYNTHETIC-000/+opaque"))
    #expect(payload.variables["withGrokTranslatedBio"] == .bool(true))
    #expect(!profile.acceptsCursor)
    #expect(throws: (any Error).self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append, cursor: TimelineCursor(token: "SYNTHETIC-cursor")))
    }
  }

  @Test func unsupportedSectionsAndFiltersRemainUnavailable() {
    for (section, filter) in [
      ("paid", ""), ("media", "all"), ("replies", "photos"), ("articles", "photos"),
    ] {
      #expect(
        catalog.profile(
          for: QueryIdentity(
            account: account, timeline: .userPosts, owner: "subject", child: section,
            filter: filter), browser: browser) == nil)
    }
  }
}

import Foundation
import RoostContracts
import RoostDomain
import RoostIdentity
import RoostNetworking
import RoostProtocol
import Testing

@testable import RoostLive
@testable import RoostPlatform

/// Each list directory sends exactly its reviewed request, bound to the query's subject.
struct ListDirectoryCatalogTests {
  private let browser: BrowserProfile

  init() throws {
    browser = try BrowserProfile(
      userAgent: "SYNTHETIC", acceptLanguage: "en", source: .runtime)
  }

  private let account = AccountID(userID: "synthetic-account")

  private func profile(_ query: QueryIdentity) -> TimelineRequestProfile? {
    ReviewedTimelineCatalog().profile(for: query, browser: browser)
  }

  @Test(arguments: [
    (TimelineKind.listFollowers, "RWEB-046"), (.listSuggestions, "RWEB-047"),
  ])
  func listPeopleBindTheListAndOnlyItsCursor(_ kind: TimelineKind, _ contract: String) throws {
    let query = QueryIdentity(account: account, timeline: kind, owner: "0042/opaque")
    let profile = try #require(profile(query))
    #expect(profile.endpoint.key.contractID == contract && profile.shape == .scopedDirectory)
    #expect(profile.acceptsCursor && profile.transactionIDs)
    let refresh = try profile.payload(
      TimelinePageRequest(query: query, direction: .refresh, cursor: TimelineCursor(token: "old")))
    #expect(refresh.variables == ["listId": .string("0042/opaque"), "count": .integer(20)])
    let scoped = TimelineCursor(
      token: "next", context: ScopedDirectoryNormalizer.cursorContext(query))
    let append = try profile.payload(
      TimelinePageRequest(query: query, direction: .append, cursor: scoped))
    #expect(append.variables["cursor"] == .string("next"))
    let foreign = TimelineCursor(
      token: "next",
      context: ScopedDirectoryNormalizer.cursorContext(
        QueryIdentity(account: account, timeline: kind, owner: "another")))
    #expect(throws: (any Error).self) {
      try profile.payload(TimelinePageRequest(query: query, direction: .append, cursor: foreign))
    }
    #expect(throws: (any Error).self) {
      try profile.payload(
        TimelinePageRequest(
          query: QueryIdentity(account: account, timeline: kind, owner: "another"),
          direction: .refresh, cursor: nil))
    }
    #expect(
      self.profile(QueryIdentity(account: account, timeline: kind, owner: "x", child: "y"))
        == nil)
  }

  @Test func suggestedListsAreTheAccountsOnlyAndHaveNoOlderPage() throws {
    let query = QueryIdentity(account: account, timeline: .listDiscovery, owner: account.userID)
    let profile = try #require(profile(query))
    #expect(profile.endpoint.key.contractID == "RWEB-048" && !profile.acceptsCursor)
    #expect(
      try profile.payload(TimelinePageRequest(query: query, direction: .refresh, cursor: nil))
        .variables == ["count": .integer(20)])
    #expect(throws: (any Error).self) {
      try profile.payload(
        TimelinePageRequest(
          query: query, direction: .append,
          cursor: TimelineCursor(
            token: "x", context: ScopedDirectoryNormalizer.cursorContext(query))))
    }
    #expect(
      self.profile(QueryIdentity(account: account, timeline: .listDiscovery, owner: "another"))
        == nil)
  }

  @Test func userListsSendTheirObservedSubjects() throws {
    func query(_ child: String, _ owner: String = "synthetic-user") -> QueryIdentity {
      QueryIdentity(account: account, timeline: .userLists, owner: owner, child: child)
    }
    let memberships = try #require(profile(query("memberships")))
    #expect(memberships.endpoint.key.contractID == "RWEB-049" && memberships.acceptsCursor)
    #expect(
      try memberships.payload(
        TimelinePageRequest(query: query("memberships"), direction: .refresh, cursor: nil)
      ).variables == ["userId": .string("synthetic-user"), "count": .integer(20)])
    let combined = try #require(profile(query("combined")))
    #expect(combined.endpoint.key.contractID == "RWEB-050" && !combined.acceptsCursor)
    #expect(
      try combined.payload(
        TimelinePageRequest(query: query("combined"), direction: .refresh, cursor: nil)
      ).variables == ["userId": .string("synthetic-user"), "count": .integer(100)])
    let ownerships = try #require(profile(query("ownerships")))
    #expect(ownerships.endpoint.key.contractID == "RWEB-051" && !ownerships.acceptsCursor)
    // The account's own lists, asked about the profile.
    #expect(
      try ownerships.payload(
        TimelinePageRequest(query: query("ownerships"), direction: .refresh, cursor: nil)
      ).variables == [
        "userId": .string(account.userID), "isListMemberTargetUserId": .string("synthetic-user"),
        "count": .integer(20),
      ])
    #expect(profile(query("ownerships", account.userID)) == nil)
    #expect(profile(query("subscriptions")) == nil)
  }
}

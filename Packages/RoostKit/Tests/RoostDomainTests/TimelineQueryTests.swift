import Foundation
import RoostDomain
import RoostIdentity
import Testing

@Suite("TimelineQuery and EntityLookup")
struct TimelineQueryTests {
  private let account = AccountID(userID: "12345")

  @Test("TimelineQuery.cacheKey preserves exact QueryIdentity, JSON SHA-256 digest, and round-trip")
  func cacheKeyParityAndRoundTrip() throws {
    let customID = try #require(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
    let pairs: [(TimelineQuery, QueryIdentity)] = [
      (
        .home(account: account, sort: .ranked, excludedTopicIDs: ["t2", "t1"]),
        QueryIdentity(
          account: account, timeline: .home, sort: "ranked", excludedTopicIDs: ["t1", "t2"])
      ),
      (
        .home(account: account, sort: .latest),
        QueryIdentity(account: account, timeline: .home, sort: "latest")
      ),
      (
        .post(account: account, id: PostIdentity(postID: "99"), sort: .relevance),
        QueryIdentity(account: account, timeline: .post, owner: "99", sort: "latest")
      ),
      (
        .post(account: account, id: PostIdentity(postID: "99"), sort: .recent),
        QueryIdentity(account: account, timeline: .post, owner: "99", sort: "recent")
      ),
      (
        .post(account: account, id: PostIdentity(postID: "99"), sort: .likes),
        QueryIdentity(account: account, timeline: .post, owner: "99", sort: "likes")
      ),
      (
        .userByID(
          account: account, user: UserIdentity(userID: "7"), section: .media, filter: "photos"),
        QueryIdentity(
          account: account, timeline: .user, owner: "7", child: "media", filter: "photos")
      ),
      (
        .userByUsername(account: account, username: "alice", section: .replies),
        QueryIdentity(account: account, timeline: .userName, owner: "alice", child: "replies")
      ),
      (
        .userPosts(account: account, owner: "7", kind: .posts),
        QueryIdentity(account: account, timeline: .userPosts, owner: "7")
      ),
      (
        .userPosts(account: account, owner: "7", kind: .media(.videos)),
        QueryIdentity(
          account: account, timeline: .userPosts, owner: "7", child: "media", filter: "videos")
      ),
      (
        .userPosts(account: account, owner: "7", kind: .articles),
        QueryIdentity(account: account, timeline: .userPosts, owner: "7", child: "articles")
      ),
      (
        .userDirectory(account: account, userID: "7", section: .verified),
        QueryIdentity(account: account, timeline: .userDirectory, owner: "7", child: "verified")
      ),
      (
        .bookmarks(account: account),
        QueryIdentity(account: account, timeline: .bookmarks)
      ),
      (
        .bookmarks(account: account, searchFilter: "swift"),
        QueryIdentity(account: account, timeline: .bookmarks, child: "search", filter: "swift")
      ),
      (
        .notifications(account: account, tab: .all),
        QueryIdentity(account: account, timeline: .notifications)
      ),
      (
        .notifications(account: account, tab: .mentions),
        QueryIdentity(account: account, timeline: .notifications, child: "mentions")
      ),
      (
        .lists(account: account),
        QueryIdentity(account: account, timeline: .lists)
      ),
      (
        .lists(account: account, owner: account.userID),
        QueryIdentity(account: account, timeline: .lists, owner: account.userID)
      ),
      (
        .list(account: account, id: "L1"),
        QueryIdentity(account: account, timeline: .list, owner: "L1")
      ),
      (
        .listMembers(account: account, id: "L1"),
        QueryIdentity(account: account, timeline: .listMembers, owner: "L1")
      ),
      (
        .listFollowers(account: account, id: "L1"),
        QueryIdentity(account: account, timeline: .listFollowers, owner: "L1")
      ),
      (
        .listSuggestions(account: account, id: "L1"),
        QueryIdentity(account: account, timeline: .listSuggestions, owner: "L1")
      ),
      (
        .listDiscovery(account: account, owner: account.userID),
        QueryIdentity(account: account, timeline: .listDiscovery, owner: account.userID)
      ),
      (
        .userLists(account: account, userID: "7", section: .ownerships),
        QueryIdentity(account: account, timeline: .userLists, owner: "7", child: "ownerships")
      ),
      (
        .community(account: account, id: "c1", sort: .top),
        QueryIdentity(account: account, timeline: .community, owner: "c1", sort: "top")
      ),
      (
        .communities(account: account, owner: account.userID),
        QueryIdentity(account: account, timeline: .communities, owner: account.userID)
      ),
      (
        .communityMedia(account: account, id: "c1"),
        QueryIdentity(account: account, timeline: .communityMedia, owner: "c1")
      ),
      (
        .communityMembers(account: account, id: "c1", moderatorsOnly: true),
        QueryIdentity(
          account: account, timeline: .communityMembers, owner: "c1", child: "moderators")
      ),
      (
        .communitySearch(account: account, id: "c1", filter: "swift", sort: .top),
        QueryIdentity(
          account: account, timeline: .communitySearch, owner: "c1", sort: "top", filter: "swift")
      ),
      (
        .communitiesFeed(account: account, owner: account.userID, sort: .trending),
        QueryIdentity(
          account: account, timeline: .communitiesFeed, owner: account.userID, sort: "trending")
      ),
      (
        .communitiesExplore(account: account, owner: account.userID, topic: "tech"),
        QueryIdentity(
          account: account, timeline: .communitiesExplore, owner: account.userID, child: "tech")
      ),
      (
        .communityDiscovery(account: account, owner: account.userID),
        QueryIdentity(account: account, timeline: .communityDiscovery, owner: account.userID)
      ),
      (
        .communityTopics(account: account, owner: account.userID),
        QueryIdentity(account: account, timeline: .communityTopics, owner: account.userID)
      ),
      (
        .pinned(account: account),
        QueryIdentity(account: account, timeline: .pinned)
      ),
      (
        .pinnable(account: account),
        QueryIdentity(account: account, timeline: .pinnable)
      ),
      (
        .topic(account: account, id: "topic-42"),
        QueryIdentity(account: account, timeline: .topic, owner: "topic-42")
      ),
      (
        .search(account: account, filter: "swift", child: nil),
        QueryIdentity(account: account, timeline: .search, filter: "swift")
      ),
      (
        .search(account: account, filter: "swift", child: .image),
        QueryIdentity(account: account, timeline: .search, child: "image", filter: "swift")
      ),
      (
        .search(account: account, filter: "swift", child: .list),
        QueryIdentity(account: account, timeline: .search, child: "list", filter: "swift")
      ),
      (
        .likes(account: account, userID: account.userID),
        QueryIdentity(account: account, timeline: .likes, owner: account.userID)
      ),
      (
        .relationshipDirectory(account: account, owner: account.userID, section: .muted),
        QueryIdentity(
          account: account, timeline: .relationshipDirectory, owner: account.userID, child: "muted")
      ),
      (
        .postInteractions(account: account, postID: "99", section: .quotes),
        QueryIdentity(account: account, timeline: .postInteractions, owner: "99", child: "quotes")
      ),
      (
        .editHistory(account: account, postID: "99"),
        QueryIdentity(account: account, timeline: .editHistory, owner: "99")
      ),
      (
        .hiddenReplies(account: account, postID: "99"),
        QueryIdentity(account: account, timeline: .hiddenReplies, owner: "99")
      ),
      (
        .explore(account: account),
        QueryIdentity(account: account, timeline: .explore)
      ),
      (
        .exploreSegment(account: account, id: "seg1", timelineID: "tl1"),
        QueryIdentity(account: account, timeline: .exploreSegment, owner: "seg1", child: "tl1")
      ),
      (
        .newsStory(account: account, trendID: "tr1", timelineID: "tl2"),
        QueryIdentity(account: account, timeline: .newsStory, owner: "tr1", child: "tl2")
      ),
      (
        .connectPeople(account: account, section: .creators),
        QueryIdentity(account: account, timeline: .connectPeople, child: "creators")
      ),
      (
        .custom(account: account, sourceID: customID),
        QueryIdentity(account: account, timeline: .custom, owner: customID.uuidString)
      ),
    ]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for (typed, raw) in pairs {
      #expect(typed.cacheKey == raw)
      let typedBytes = try encoder.encode(typed.cacheKey)
      let rawBytes = try encoder.encode(raw)
      #expect(typedBytes.sha256Hex == rawBytes.sha256Hex)
      let reparsed = try #require(TimelineQuery(raw))
      #expect(reparsed.cacheKey == raw)
    }
    // Legacy explicit "relevance" sort preserves its exact QueryIdentity & SHA-256 cache key
    // while still mapping to ReplySort.relevance for endpoint routing.
    let goldenAccount = AccountID(userID: "a")
    let rawLatest = QueryIdentity(
      account: goldenAccount, timeline: .post, owner: "99", sort: "latest")
    let rawRelevance = QueryIdentity(
      account: goldenAccount, timeline: .post, owner: "99", sort: "relevance")
    let parsedLatest = try #require(TimelineQuery(rawLatest))
    let parsedRelevance = try #require(TimelineQuery(rawRelevance))
    #expect(parsedLatest.cacheKey == rawLatest)
    #expect(parsedRelevance.cacheKey == rawRelevance)
    #expect(
      parsedRelevance
        == .post(
          account: goldenAccount, id: PostIdentity(postID: "99"), sort: .relevance,
          legacyExplicitRelevanceKey: true))
    let latestJSON = try encoder.encode(parsedLatest.cacheKey)
    let relevanceJSON = try encoder.encode(parsedRelevance.cacheKey)
    #expect(
      String(decoding: latestJSON, as: UTF8.self)
        == #"{"account":{"provider":"x","userID":"a"},"filter":"","owner":"99","sort":"latest","timeline":"post","version":1}"#
    )
    #expect(
      String(decoding: relevanceJSON, as: UTF8.self)
        == #"{"account":{"provider":"x","userID":"a"},"filter":"","owner":"99","sort":"relevance","timeline":"post","version":1}"#
    )
    #expect(latestJSON.sha256Hex.hasPrefix("e0307889ca09"))
    #expect(relevanceJSON.sha256Hex.hasPrefix("8c316c74e9a7"))

    // Non-default version, unmodeled topic, empty owner, and excludedTopicIDs on non-ranked
    // or single-entity queries are rejected rather than silently normalized.
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .home, version: 2)) == nil)
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .home, topic: "extra")) == nil)
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .lists, owner: "")) == nil)
    #expect(
      EntityLookup(
        QueryIdentity(
          account: account, timeline: .userLookupID, owner: "7", excludedTopicIDs: ["t1"])) == nil)
    #expect(
      EntityLookup(
        QueryIdentity(account: account, timeline: .listHeader, owner: "L1", version: 2)) == nil)

    // Single-entity lookups are rejected by TimelineQuery and parsed exclusively by EntityLookup.
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .userLookupID, owner: "7")) == nil)
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .listHeader, owner: "L1")) == nil)

    // R10: Custom timeline UUID owners accept uppercase, lowercase, and mixed-case valid UUIDs
    // while routing to the same UUID and preserving exact cacheKey & SHA-256 bit-for-bit.
    let lowerRaw = "11111111-2222-3333-4444-555555555555"
    let mixedRaw = "11111111-2222-3333-4444-55555555aBcD"
    let upperRaw = "11111111-2222-3333-4444-55555555ABCD"
    for rawUUID in [lowerRaw, mixedRaw, upperRaw] {
      let rawQuery = QueryIdentity(account: account, timeline: .custom, owner: rawUUID)
      let parsed = try #require(TimelineQuery(rawQuery))
      guard case .custom(let parsedAccount, let customOwner) = parsed else {
        Issue.record("Expected .custom for \(rawUUID)")
        continue
      }
      #expect(parsedAccount == account)
      #expect(customOwner.sourceID == UUID(uuidString: rawUUID))
      #expect(customOwner.rawValue == rawUUID)
      #expect(parsed.cacheKey == rawQuery)
      #expect(TimelineQuery(parsed.cacheKey) == parsed)
      #expect(try encoder.encode(parsed.cacheKey).sha256Hex == encoder.encode(rawQuery).sha256Hex)
    }
    #expect(CustomTimelineOwner(rawValue: "not-a-uuid") == nil)
    #expect(
      TimelineQuery(QueryIdentity(account: account, timeline: .custom, owner: "not-a-uuid")) == nil)
  }

  @Test("EntityLookup derives and round-trips exact QueryIdentity for all 6 single-entity reads")
  func entityLookupParityAndRoundTrip() throws {
    let pairs: [(EntityLookup, QueryIdentity)] = [
      (
        .userByID(UserIdentity(userID: "7")),
        QueryIdentity(account: account, timeline: .userLookupID, owner: "7")
      ),
      (
        .userByUsername("bob"),
        QueryIdentity(account: account, timeline: .userLookup, owner: "bob")
      ),
      (
        .listHeader("L1"),
        QueryIdentity(account: account, timeline: .listHeader, owner: "L1")
      ),
      (
        .communityHeader("C1"),
        QueryIdentity(account: account, timeline: .communityHeader, owner: "C1")
      ),
      (
        .replyCapabilities,
        QueryIdentity(account: account, timeline: .replyCapabilities)
      ),
      (
        .card(PostIdentity(postID: "99")),
        QueryIdentity(account: account, timeline: .card, owner: "99")
      ),
    ]
    for (target, raw) in pairs {
      #expect(target.queryIdentity(account: account) == raw)
      #expect(EntityLookup(raw) == target)
    }
  }
}

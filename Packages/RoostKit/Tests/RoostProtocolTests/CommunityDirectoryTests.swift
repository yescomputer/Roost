import Foundation
import RoostDomain
import RoostIdentity
import RoostProtocol
import RoostText
import Testing

/// Community directories and the account's Communities pages, from redacted official captures
/// and synthetic edges.
struct CommunityDirectoryTests {
  private let account = AccountID(userID: "synthetic-account")
  private var community: QueryIdentity {
    QueryIdentity(account: account, timeline: .communityMedia, owner: "synthetic-community")
  }

  @Test func mediaArrivesAsAGridModuleAndItsOlderPageJoinsIt() async throws {
    let path = ["communityResults", "result", "community_media_timeline", "timeline"]
    let first = try await normalize("RWEB-052", "media-first-web", community, path: path)
    let next = try await normalize(
      "RWEB-052", "media-next-web", community, path: path, direction: .append)
    #expect(posts(first).count == 30 && posts(next).count == 30)
    #expect(hasModule(first))
    #expect(Set(posts(first)).isDisjoint(with: Set(posts(next))))
    #expect(cursor(first)?.context == ScopedDirectoryNormalizer.cursorContext(community))
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-052", "media-list-item-synthetic", community, path: path)
    }
  }

  @Test func membersPageWithinTheirCommunityAndModeratorsAreOneSlice() throws {
    let members = QueryIdentity(
      account: account, timeline: .communityMembers, owner: "synthetic-community")
    let path = ["communityResults", "result", "members_slice"]
    let first = try slice("RWEB-053", "members-first-web", members, path: path)
    let next = try slice("RWEB-053", "members-next-web", members, path: path, direction: .append)
    #expect(users(first).count == 18 && users(next).count == 18)
    #expect(Set(users(first)).isDisjoint(with: Set(users(next))))
    #expect(first.patch.instructions.first == .clear && !next.patch.instructions.contains(.clear))
    #expect(cursor(first)?.context == ScopedDirectoryNormalizer.cursorContext(members))
    #expect(first.entities.users.allSatisfy { $0.id.userID.hasPrefix("synthetic-") })
    #expect(throws: NormalizationError.missingTimeline) {
      try slice("RWEB-053", "members-missing-slice-synthetic", members, path: path)
    }
    let moderators = QueryIdentity(
      account: account, timeline: .communityMembers, owner: "synthetic-community",
      child: "moderators")
    let modPath = ["communityResults", "result", "moderators_slice"]
    let web = try slice("RWEB-054", "moderators-web", moderators, path: modPath)
    #expect(users(web).count == 2 && web.patch.cursors.isEmpty)
    #expect(web.patch.instructions.contains(.terminate(.append)))
    #expect(
      users(try slice("RWEB-054", "moderators-empty-synthetic", moderators, path: modPath)).isEmpty)
    let duplicate = try slice(
      "RWEB-054", "moderators-duplicate-synthetic", moderators, path: modPath)
    #expect(users(duplicate).count == 2)
    #expect(duplicate.issues.contains { $0.reason == .aliasConflict })
    // Moderators have no reviewed older page.
    #expect(throws: NormalizationError.unexpectedIdentity) {
      try slice("RWEB-054", "moderators-web", moderators, path: modPath, direction: .append)
    }
  }

  @Test func searchIsOnePageBoundToItsTextAndOrder() async throws {
    let path = ["communityResults", "result", "community_filtered_timeline", "timeline"]
    func query(_ sort: String, _ text: String = "synthetic") -> QueryIdentity {
      QueryIdentity(
        account: account, timeline: .communitySearch, owner: "synthetic-community", sort: sort,
        filter: text)
    }
    let top = try await normalize("RWEB-055", "search-top-web", query("top"), path: path)
    let latest = try await normalize("RWEB-055", "search-latest-web", query("latest"), path: path)
    #expect(posts(top).count == 16 && posts(latest).count == 16)
    #expect(top.patch.cursors.isEmpty && latest.patch.cursors.isEmpty)
    #expect(
      ScopedDirectoryNormalizer.cursorContext(query("top"))
        != ScopedDirectoryNormalizer.cursorContext(query("latest")))
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-055", "search-user-item-synthetic", query("top"), path: path)
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-055", "search-top-web", query("top", "  "), path: path)
    }
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize("RWEB-055", "search-top-web", query("relevance"), path: path)
    }
  }

  @Test func communitiesHomeCarriesPostsOrSuggestedCommunities() async throws {
    func feed(_ sort: String) -> QueryIdentity {
      QueryIdentity(
        account: account, timeline: .communitiesFeed, owner: account.userID, sort: sort)
    }
    let recentPath = ["viewer", "communities_timeline", "timeline"]
    let first = try await normalize(
      "RWEB-056", "recent-first-web", feed("recent"), path: recentPath)
    let next = try await normalize(
      "RWEB-056", "recent-next-web", feed("recent"), path: recentPath, direction: .append)
    #expect(posts(first).count == 20 && posts(next).count == 20)
    #expect(cursor(first)?.context == ScopedDirectoryNormalizer.cursorContext(feed("recent")))
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(
        "RWEB-056", "recent-list-item-synthetic", feed("recent"), path: recentPath)
    }
    let trendingPath = ["viewer", "ranked_communities_timeline", "timeline"]
    let module = try await normalize(
      "RWEB-057", "trending-module-web", feed("trending"), path: trendingPath)
    #expect(communities(module).count == 3 && posts(module).isEmpty)
    #expect(communities(module).allSatisfy { $0.memberCount != nil })
    for name in ["trending-empty-web", "trending-next-empty-web"] {
      let empty = try await normalize("RWEB-057", name, feed("trending"), path: trendingPath)
      #expect(posts(empty).isEmpty && communities(empty).isEmpty)
    }
    // Another account's Communities Home is not this account's.
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(
        "RWEB-056", "recent-first-web",
        QueryIdentity(
          account: account, timeline: .communitiesFeed, owner: "another", sort: "recent"),
        path: recentPath)
    }
  }

  @Test func exploreAndDiscoveryFollowTheirTopicsAndPages() async throws {
    let explorePath = ["viewer", "explore_communities_timeline", "timeline"]
    let all = QueryIdentity(
      account: account, timeline: .communitiesExplore, owner: account.userID)
    let topic = QueryIdentity(
      account: account, timeline: .communitiesExplore, owner: account.userID, child: "301")
    let first = try await normalize("RWEB-058", "explore-first-web", all, path: explorePath)
    let next = try await normalize(
      "RWEB-058", "explore-next-web", all, path: explorePath, direction: .append)
    let chosen = try await normalize("RWEB-058", "explore-topic-web", topic, path: explorePath)
    #expect(posts(first).count == 20 && posts(next).count == 20 && posts(chosen).count == 20)
    #expect(
      cursor(chosen)?.context != cursor(first)?.context
        && cursor(chosen)?.context == ScopedDirectoryNormalizer.cursorContext(topic))
    let discoveryPath = ["viewer", "community_discovery_timeline", "timeline"]
    let discovery = QueryIdentity(
      account: account, timeline: .communityDiscovery, owner: account.userID)
    let suggested = try await normalize(
      "RWEB-059", "discovery-web", discovery, path: discoveryPath)
    #expect(communities(suggested).count == 22 && suggested.patch.cursors.isEmpty)
    #expect(communities(suggested).allSatisfy { $0.memberCount != nil && $0.role != nil })
    #expect(
      communities(
        try await normalize("RWEB-059", "discovery-empty-synthetic", discovery, path: discoveryPath)
      ).isEmpty)
    await #expect(throws: NormalizationError.unexpectedIdentity) {
      try await normalize(
        "RWEB-059", "discovery-user-item-synthetic", discovery, path: discoveryPath)
    }
  }

  @Test func topicsAreDistinctOpaqueIdentities() throws {
    let query = QueryIdentity(account: account, timeline: .communityTopics, owner: account.userID)
    let path = ["communityTopicResults", "community_topics"]
    let web = try topics("topics-web", query, path: path)
    #expect(web.count == 18 && Set(web.map(\.id)).count == 18)
    #expect(web.allSatisfy { $0.id.hasPrefix("synthetic-") })
    let duplicate = try CommunityTopicNormalizer.normalize(
      fixture("RWEB-060", "topics-duplicate-synthetic"), profile: profile(path),
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: "d"))
    #expect(items(duplicate).count == 2)
    #expect(duplicate.issues.contains { $0.reason == .aliasConflict })
    #expect(throws: NormalizationError.missingTimeline) {
      try topics("topics-missing-root-synthetic", query, path: path)
    }
  }

  @Test func aCommunitysOwnReadNamesItsCreationAndCreator() throws {
    let url = try #require(
      Bundle.module.url(
        forResource: "community-web", withExtension: "json", subdirectory: "Fixtures/RWEB-015"))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    let data = try #require(value.at(["payload", "data"]))
    let id = try #require(data.at(["communityResults", "result", "id_str"])?.stringValue)
    let batch = try CommunityHeaderNormalizer.normalize(
      data, profile: profile(["communityResults", "result"]),
      context: NormalizationContext(
        query: QueryIdentity(account: account, timeline: .community, owner: id),
        direction: .refresh, responseRevision: "header"))
    let header = try #require(communities(batch).first)
    #expect(header.createdAt != nil)
    #expect(header.creatorUsername == "[redacted]")
  }

  private func profile(_ path: [String]) throws -> NormalizationProfile {
    try NormalizationProfile(
      name: "community-directory", version: 1, timelinePath: path, indexUnit: .unicodeScalar)
  }

  private func normalize(
    _ contract: String, _ name: String, _ query: QueryIdentity, path: [String],
    direction: LoadDirection = .refresh
  ) async throws -> NormalizedBatch {
    try await ScopedDirectoryNormalizer.normalize(
      fixture(contract, name), profile: profile(path),
      context: NormalizationContext(query: query, direction: direction, responseRevision: name))
  }

  private func slice(
    _ contract: String, _ name: String, _ query: QueryIdentity, path: [String],
    direction: LoadDirection = .refresh
  ) throws -> NormalizedBatch {
    try CommunityMemberSliceNormalizer.normalize(
      fixture(contract, name), profile: profile(path),
      context: NormalizationContext(query: query, direction: direction, responseRevision: name))
  }

  private func topics(_ name: String, _ query: QueryIdentity, path: [String]) throws
    -> [TopicTimelineSummary]
  {
    let batch = try CommunityTopicNormalizer.normalize(
      fixture("RWEB-060", name), profile: profile(path),
      context: NormalizationContext(query: query, direction: .refresh, responseRevision: name))
    return items(batch).compactMap { if case .topic(let topic) = $0 { topic } else { nil } }
  }

  private func items(_ batch: NormalizedBatch) -> [TimelineItemContent] {
    batch.patch.instructions.flatMap { instruction -> [TimelineItemContent] in
      switch instruction {
      case .add(let entries):
        return entries.flatMap { entry -> [TimelineItemContent] in
          switch entry.content {
          case .item(let item): [item]
          case .module(let children): children.map(\.content)
          }
        }
      case .addToModule(_, let children, _): return children.map(\.content)
      case .pin(let entry), .replace(_, let entry):
        if case .item(let item) = entry.content { return [item] }
        return []
      default: return []
      }
    }
  }
  private func hasModule(_ batch: NormalizedBatch) -> Bool {
    batch.patch.instructions.contains { instruction in
      guard case .add(let entries) = instruction else { return false }
      return entries.contains { if case .module = $0.content { true } else { false } }
    }
  }
  private func posts(_ batch: NormalizedBatch) -> [PostIdentity] {
    items(batch).compactMap {
      if case .post(let reference, _) = $0 { reference.identity } else { nil }
    }
  }
  private func users(_ batch: NormalizedBatch) -> [UserIdentity] {
    items(batch).compactMap { if case .user(let id) = $0 { id } else { nil } }
  }
  private func communities(_ batch: NormalizedBatch) -> [CommunitySummary] {
    items(batch).compactMap { if case .community(let value) = $0 { value } else { nil } }
  }
  private func cursor(_ batch: NormalizedBatch) -> TimelineCursor? {
    if case .value(let cursor) = batch.patch.cursors[.bottom] { return cursor }
    return nil
  }
  private func fixture(_ contract: String, _ name: String) throws -> JSONValue {
    let url = try #require(
      Bundle.module.url(
        forResource: name, withExtension: "json", subdirectory: "Fixtures/" + contract))
    let value = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: url))
    return try #require(value.at(["payload", "data"]))
  }
}

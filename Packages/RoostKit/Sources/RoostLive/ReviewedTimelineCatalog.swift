import Foundation
import RoostContracts
import RoostDomain
public import RoostIdentity
import RoostNetworking
import RoostPlatform
import RoostProtocol
import RoostText

/// Timelines with a reviewed request description (`Contracts/reviewed.json`): the home timeline
/// in both sorts and Following in its popular order, a post's conversation thread, the lists page, a list, a community in both
/// sorts, search, profile lookup and posts, bookmarks, notifications, and the pinned set. Other
/// queries report unavailable. Whether a request may actually be sent is still decided by the
/// pipeline's gate.
public struct ReviewedTimelineCatalog: TimelineRequestCatalog {
  let registry = EndpointRegistry.bundled
  public init() {}

  public func profile(for query: QueryIdentity, browser: BrowserProfile) -> TimelineRequestProfile?
  {
    if !query.excludedTopicIDs.isEmpty {
      guard case .home(_, .ranked, let excludedTopicIDs) = TimelineQuery(query) else { return nil }
      return excludingTopicsProfile(
        excludedTopicIDs: excludedTopicIDs, query: query, browser: browser)
    }
    if let lookup = EntityLookup(query) {
      return entityLookupProfile(lookup, query: query, browser: browser)
    }
    guard let typed = TimelineQuery(query) else { return nil }
    switch typed {
    case .explore:
      return try? Self.profile(
        registry.reviewed(.rweb093Web1), browser: browser, shape: .explorePage,
        maximumRedirectHops: 0, maximumAttempts: 2
      ) { request in
        guard request.query == query else { throw TimelineReadError.unconfigured }
        if request.direction == .refresh { return ["cursor": .string("")] }
        guard request.direction == .append, let cursor = request.cursor, !cursor.token.isEmpty,
          cursor.context == ScopedDirectoryNormalizer.cursorContext(query)
        else { throw ExploreError.staleTarget }
        return ["cursor": .string(cursor.token)]
      }
    case .connectPeople(_, let section):
      return try? Self.profile(
        registry.reviewed(section == .creators ? .rweb098Web2 : .rweb098Web1),
        browser: browser, shape: .exploreTimeline,
        maximumRedirectHops: 0, maximumAttempts: 2
      ) { request in
        guard request.query == query, request.direction == .refresh else {
          throw TimelineReadError.unconfigured
        }
        return [:]
      }
    case .exploreSegment, .newsStory, .userByID, .userByUsername, .custom:
      // Composite or custom reads are prepared directly by LiveTimelineDataSource.
      return nil
    case .userPosts(_, _, let kind):
      return userPostsProfile(kind, query: query, browser: browser)
    case .userDirectory(_, let userID, let section):
      return userDirectoryProfile(userID: userID, section: section, query: query, browser: browser)
    case .likes(let account, let userID):
      return ownLikesProfile(account: account, userID: userID, query: query, browser: browser)
    case .relationshipDirectory(let account, let owner, let section):
      return relationshipDirectoryProfile(
        account: account, owner: owner, section: section, query: query, browser: browser)
    case .postInteractions(_, let postID, let section):
      return postInteractionsProfile(
        postID: postID, section: section, query: query, browser: browser)
    case .editHistory(_, let postID):
      return editHistoryProfile(postID: postID, query: query, browser: browser)
    case .hiddenReplies(_, let postID):
      return hiddenRepliesProfile(postID: postID, query: query, browser: browser)
    case .post(_, let id, let sort, _):
      return postDetailProfile(id: id, sort: sort, query: query, browser: browser)
    case .lists, .list, .listMembers, .listFollowers, .listSuggestions, .listDiscovery, .userLists:
      return listProfile(typed, query: query, browser: browser)
    case .home(_, let sort, let excludedTopicIDs):
      if !excludedTopicIDs.isEmpty {
        return excludingTopicsProfile(
          excludedTopicIDs: excludedTopicIDs, query: query, browser: browser)
      }
      return homeProfile(sort: sort, browser: browser)
    case .followingPopular:
      return profile(.rweb001Web2, browser: browser, values: Self.cursorValues)
    case .topic(_, let id):
      return topicProfile(tag: id, query: query, browser: browser)
    case .notifications(_, let tab):
      return notificationsProfile(tab: tab, query: query, browser: browser)
    case .bookmarks(_, let searchFilter):
      return bookmarksProfile(searchFilter: searchFilter, query: query, browser: browser)
    case .pinned:
      return profile(.rweb005Web1, browser: browser, shape: .pinnedTimelines) { _ in [:] }
    case .pinnable:
      return try? Self.profile(
        registry.reviewed(.rweb021Web1), browser: browser, shape: .pinnableTimelines,
        maximumRedirectHops: 0, maximumAttempts: 2
      ) { request in
        guard request.query == query, request.direction == .refresh else {
          throw TimelineReadError.unconfigured
        }
        return [:]
      }
    case .community(_, let id, let sort):
      return communityTimelineProfile(id: id, sort: sort, browser: browser)
    case .communities(let account, let owner):
      guard owner == account.userID else { return nil }
      return profile(.rweb011Web1, browser: browser, shape: .communityMemberships) { _ in [:] }
    case .communityMedia, .communityMembers, .communitySearch, .communitiesFeed,
      .communitiesExplore, .communityDiscovery, .communityTopics:
      return communityDirectoryProfile(typed, query: query, browser: browser)
    case .search(_, let filter, let child):
      return searchProfile(filter: filter, child: child, query: query, browser: browser)
    }
  }

  func entityLookupProfile(
    _ lookup: EntityLookup, query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    switch lookup {
    case .userByID(let user):
      return profile(.xgql438Web1, browser: browser, shape: .userProfile) { _ in
        ["userId": .string(user.userID)]
      }
    case .userByUsername(let username):
      return profile(.xgql439Web1, browser: browser, shape: .userProfile) { _ in
        ["screen_name": .string(username)]
      }
    case .listHeader(let id):
      return profile(.rweb012Web1, browser: browser, shape: .listHeader) { _ in
        ["listId": .string(id)]
      }
    case .communityHeader(let id):
      return profile(.rweb015Web1, browser: browser, shape: .communityHeader) { _ in
        ["communityId": .string(id)]
      }
    case .replyCapabilities, .card:
      return nil
    }
  }

  func excludingTopicsProfile(
    excludedTopicIDs: [String], query: QueryIdentity, browser: BrowserProfile
  ) -> TimelineRequestProfile? {
    guard excludedTopicIDs.count <= 128,
      excludedTopicIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 })
    else { return nil }
    return try? Self.profile(
      registry.reviewed(.xgql351Web2), browser: browser,
      maximumRedirectHops: 0, maximumAttempts: 2
    ) { request in
      guard request.query == query else { throw TimelineReadError.unconfigured }
      var values: [String: JSONValue] = [
        "topicIds": .array(excludedTopicIDs.map { .string("-" + $0) })
      ]
      switch request.direction {
      case .refresh: break
      case .append:
        guard let cursor = request.cursor else { throw TimelineReadError.unconfigured }
        values["cursor"] = .string(cursor.token)
      default: throw TimelineReadError.unconfigured
      }
      return values
    }
  }

  static func cursorValues(_ request: TimelinePageRequest) -> [String: JSONValue] {
    request.cursor.map { ["cursor": .string($0.token)] } ?? [:]
  }

  func profile(
    _ id: EndpointID, browser: BrowserProfile, shape: TimelineResponseShape = .urt,
    values: @escaping @Sendable (TimelinePageRequest) throws -> [String: JSONValue]
  ) -> TimelineRequestProfile? {
    try? Self.profile(registry.reviewed(id), browser: browser, shape: shape, values: values)
  }

  /// A read profile built only from the record: its key, digest, URL, fixed headers, reviewed
  /// variables plus the declared per-request values, features and field toggles.
  static func profile(
    _ record: ReviewedEndpoint?, browser: BrowserProfile, shape: TimelineResponseShape = .urt,
    maximumRedirectHops: Int = 2, maximumAttempts: Int = 2,
    values: @escaping @Sendable (TimelinePageRequest) throws -> [String: JSONValue]
  ) throws -> TimelineRequestProfile? {
    guard let record, record.response == .json, record.operationID != nil,
      let resultPath = record.resultPath, let url = record.baseURL
    else { return nil }
    let origins: Set<NetworkOrigin> = [try NetworkOrigin(url)]
    var extras = record.headers
    let contentType = extras.removeValue(forKey: "content-type")
    let endpoint = try PipelineEndpoint(
      key: record.key, sourceDigest: record.digest, baseURL: url, method: record.method,
      action: .read, idempotent: true, graphQL: true, requiredRoots: Set(record.requiredRoots),
      maximumBytes: 8 * 1024 * 1024,
      timeout: TimeoutProfile(name: "web-graphql-read", idleSeconds: 20, overall: .seconds(45)),
      headers: HeaderProfile.browser(browser, origins: origins, extras: extras),
      redirects: RedirectPolicy(maximumHops: maximumRedirectHops, allowedOrigins: origins),
      retry: RetryPolicy(maximumAttempts: maximumAttempts),
      challenge: .cloudflare,
      toleratedErrors: record.contractID == "RWEB-012" ? ListAppearanceServiceErrors.tolerated : [])
    // X's GraphQL entity indices count Unicode code points, like its REST entities.
    let normalization = try NormalizationProfile(
      name: record.id, version: record.profileVersion, timelinePath: resultPath,
      indexUnit: .unicodeScalar)
    let features = record.features
    let toggles = record.fieldToggles
    var extra: [String: JSONValue] = [:]
    if record.bodyFields.contains("queryId"), let operationID = record.operationID {
      extra["queryId"] = .string(operationID)
    }
    let extraFields = extra
    return TimelineRequestProfile(
      endpoint: endpoint, normalization: normalization, shape: shape,
      bearer: record.bearer == .webClient ? .webClient : .none,
      transactionIDs: record.transactionID == .required,
      requestHeaders: contentType.map { ["Content-Type": $0] } ?? [:],
      acceptsCursor: record.requestVariables.contains("cursor"),
      payload: { request in
        try GraphQLPayload(
          variables: try record.variables(adding: values(request)), features: features,
          fieldToggles: toggles, extraFields: extraFields)
      })
  }
}
